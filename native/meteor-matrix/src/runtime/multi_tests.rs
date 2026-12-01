//! Two accounts of one app, each on a server of its own: what a server sends
//! can only reach the account that server belongs to, unless something mixes
//! them up.

use super::super::testing::{
    AVATAR_URL, App, Heard, SessionEnder, fail_profile, member, new_room, own_join,
    profile_requests, room_with_timeline, serve_profile,
};
use super::super::{MatrixRuntime, Session};
use crate::accounts::AccountRuntime;
use crate::accounts::{Account, PasswordLogin, SyncPolicy};
use crate::crypto::pause::{self, Pause};
use crate::crypto::test_server::{ALICE, BOB, TestDevice, TestServer, lease_as_another_process};
use crate::ops::{TestHeartbeat, set_own_presence};
use meteor_dto::{AccountId, AccountSummaryData, AccountUnreadData, ErrorCode};
use meteor_net::testing::{HeldAnswers, LateRequests, Route};
use meteor_sync::{E2EE_CONNECTION, ROOMS_CONNECTION};
use ruma::{RoomId, serde::Raw};
use serde_json::{Value, json};
use std::path::PathBuf;
use std::pin::pin;
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};
use std::time::Duration;

static NEXT_MESSAGE: AtomicU64 = AtomicU64::new(0);

/// An app with alice on its server, and bob in front on `other`.
struct TwoAccounts {
    app: App,
    alice: Arc<Account>,
    bob: Arc<Account>,
    other: TestServer,
}

async fn two_accounts(name: &str, policy: SyncPolicy) -> TwoAccounts {
    let two = bob_just_logged_in(name, policy, |_| {}).await;
    if policy == SyncPolicy::ForegroundOnly {
        two.alice_left().await;
    }
    two
}

/// [`two_accounts`] on a phone, with a request of alice's rooms connection
/// that her server takes in only once the returned requests are released.
async fn alice_left_with_a_late_request(name: &str) -> (TwoAccounts, LateRequests) {
    let (two, caught_up, mut late) =
        alice_caught_up_with_late_requests(name, &[ROOMS_CONNECTION]).await;
    caught_up.release();
    two.alice_left().await;
    let Some(late) = late.pop() else {
        panic!("no late requests");
    };
    (two, late)
}

/// Alice on a phone, stopped where she caught up behind bob, with a request
/// of each of `connections` that her server takes in only once released.
async fn alice_caught_up_with_late_requests(
    name: &str,
    connections: &[&str],
) -> (TwoAccounts, Arc<Pause>, Vec<LateRequests>) {
    let mut caught_up = None;
    let two = bob_just_logged_in(name, SyncPolicy::ForegroundOnly, |_| {
        caught_up = Some(pause::arm(crate::accounts::BEHIND_CAUGHT_UP));
    })
    .await;
    let Some(caught_up) = caught_up else {
        panic!("alice was never behind");
    };
    caught_up.until_arrived().await;
    let mut late = Vec::new();
    for connection in connections {
        let requests = two.app.server.requests.take_in_late(&conn_id(connection));
        requests.until_arrived().await;
        late.push(requests);
    }
    (two, caught_up, late)
}

/// What the body of a request of `connection` says, which no request of
/// another connection does.
fn conn_id(connection: &str) -> String {
    format!(r#""conn_id":"{connection}""#)
}

/// `before_bob` sees the server of alice when she is alone and in front.
async fn bob_just_logged_in(
    name: &str,
    policy: SyncPolicy,
    before_bob: impl FnOnce(&TestServer),
) -> TwoAccounts {
    let app = App::start_under(name, policy).await;
    let alice = app.login("alice").await;
    app.heard.until_idle().await;
    before_bob(&app.server);
    let other = TestServer::start().await;
    other.state().sync_waits = true;
    let login = PasswordLogin {
        homeserver_url: other.url.clone(),
        username: "bob".to_owned(),
        password: "bob-pass".to_owned(),
        device_id: None,
        expected_user_id: None,
    };
    let logged_in = app.manager.password_login(&app.issued(), login).await;
    assert!(logged_in.is_ok(), "{logged_in:?}");
    let bob = app.foreground();
    TwoAccounts {
        app,
        alice,
        bob,
        other,
    }
}

fn listed(heard: &Heard, account: &AccountId, room: &str) -> bool {
    let in_account = heard.account.as_ref() == Some(account);
    in_account
        && match heard.name {
            "room_list" => heard
                .data
                .as_array()
                .is_some_and(|rooms| rooms.iter().any(|summary| summary["id"] == room)),
            "room_summary" => heard.data["id"] == room,
            _ => false,
        }
}

impl TwoAccounts {
    /// The login had alice catch up behind bob, which nothing is to mistake
    /// for what she does afterwards. That includes the requests she left
    /// unanswered, which her server may take in any time later.
    async fn alice_left(&self) {
        self.alice_stopped().await;
        self.app
            .server
            .requests
            .turn_away_earlier_connections()
            .await;
    }

    /// Alice is done catching up behind bob, with what she asked her server
    /// still on its way there.
    async fn alice_stopped(&self) {
        let alice = self.alice.dir();
        self.app.manager.background_start_finished(alice).await;
        assert!(self.app.manager.account(self.alice.id()).is_none());
    }

    async fn until_listed(&self, account: &Account, room: &str) {
        let id = account.id();
        self.app
            .heard
            .until(|heard| heard.iter().any(|heard| listed(heard, id, room)))
            .await;
    }

    fn was_listed(&self, account: &Account, room: &str) -> bool {
        let heard = self.app.heard.all();
        heard.iter().any(|heard| listed(heard, account.id(), room))
    }

    async fn switch_to(&self, account: &AccountId) {
        let switched = self
            .app
            .manager
            .switch_account(&self.app.issued(), account.as_str())
            .await;
        assert!(switched.is_ok(), "{switched:?}");
    }

    async fn summary_of(&self, account: &AccountId) -> AccountSummaryData {
        let accounts = self.app.manager.list_accounts().await.accounts;
        let summary = accounts
            .into_iter()
            .find(|summary| summary.id == account.as_str());
        match summary {
            Some(summary) => summary,
            None => panic!("{account:?} is not listed"),
        }
    }

    async fn until_unread(&self, account: &AccountId, unread: u64) {
        self.app
            .heard
            .until(|heard| {
                let mut of_account = heard.iter().filter(|heard| {
                    heard.name == "account_unread" && heard.account.as_ref() == Some(account)
                });
                of_account
                    .next_back()
                    .is_some_and(|heard| heard.data["unreadCount"] == unread)
            })
            .await;
    }
}

fn joined_room(user: &str) -> Value {
    new_room(vec![member(user, "join", None)], false)
}

fn message_from(sender: &str) -> Value {
    json!({
        "type": "m.room.message",
        "sender": sender,
        "event_id": format!("$message{}", NEXT_MESSAGE.fetch_add(1, Ordering::Relaxed)),
        "origin_server_ts": 2,
        "content": { "msgtype": "m.text", "body": "news" },
    })
}

fn push_rooms(server: &TestServer, rooms: Value) {
    server
        .state()
        .room_responses
        .push_back(json!({ "rooms": rooms }));
}

/// Puts a room with a message nobody read yet in front of `server`'s account.
async fn unread_message(two: &TwoAccounts, account: &Account, server: &TestServer, user: &str) {
    push_rooms(server, json!({ "!news:localhost": joined_room(user) }));
    two.until_listed(account, "!news:localhost").await;
    let timeline = json!({ "timeline": [message_from("@carol:localhost")] });
    push_rooms(server, json!({ "!news:localhost": timeline }));
}

#[test]
fn phones_keep_only_the_account_in_front_online_and_desktops_all() {
    for os in ["android", "ios"] {
        assert_eq!(SyncPolicy::for_os(os), SyncPolicy::ForegroundOnly, "{os}");
    }
    for os in ["linux", "macos", "windows"] {
        assert_eq!(SyncPolicy::for_os(os), SyncPolicy::AllOnline, "{os}");
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn two_accounts_sync_at_once_and_keep_to_their_own_rooms() {
    let two = two_accounts("both-sync", SyncPolicy::AllOnline).await;

    push_rooms(
        &two.app.server,
        json!({ "!of-alice:localhost": joined_room(ALICE) }),
    );
    push_rooms(&two.other, json!({ "!of-bob:localhost": joined_room(BOB) }));

    two.until_listed(&two.alice, "!of-alice:localhost").await;
    two.until_listed(&two.bob, "!of-bob:localhost").await;
    assert!(!two.was_listed(&two.alice, "!of-bob:localhost"));
    assert!(!two.was_listed(&two.bob, "!of-alice:localhost"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_backfill_of_the_account_in_front_goes_first_after_a_switch_too() {
    let two = two_accounts("switch-backfill", SyncPolicy::AllOnline).await;
    let turns = two.bob.backfill_turns();
    assert!(Arc::ptr_eq(&turns, &two.alice.backfill_turns()));
    assert_eq!(turns.foreground_account().as_ref(), Some(two.bob.id()));

    two.switch_to(two.alice.id()).await;

    assert_eq!(turns.foreground_account().as_ref(), Some(two.alice.id()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn accounts_opened_at_a_start_share_the_turns_of_the_backfill() {
    let two = two_accounts("restored-backfill", SyncPolicy::AllOnline).await;
    let (alice, bob) = (two.alice.id().clone(), two.bob.id().clone());
    let _bobs_server = two.other;

    let app = started_on(two.app.stop().await).await;
    app.manager.background_starts_finished().await;

    let accounts = [alice, bob].map(|id| app.manager.account(&id));
    let [Some(alice), Some(bob)] = accounts else {
        panic!("both accounts come back");
    };
    assert!(Arc::ptr_eq(&alice.backfill_turns(), &bob.backfill_turns()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_switch_stops_no_account_and_tells_the_list_of_the_one_it_brings_up() {
    let two = two_accounts("switch-keeps-sync", SyncPolicy::AllOnline).await;
    push_rooms(
        &two.app.server,
        json!({ "!of-alice:localhost": joined_room(ALICE) }),
    );
    two.until_listed(&two.alice, "!of-alice:localhost").await;
    let lists_before = two.app.heard.named("room_list").len();

    two.switch_to(two.alice.id()).await;

    assert!(two.alice.is_running() && two.bob.is_running());
    let lists = two.app.heard.named("room_list");
    assert!(
        lists[lists_before..]
            .iter()
            .any(|list| list.to_string().contains("!of-alice:localhost")),
        "nothing tells the room list of an account that was running all along"
    );
    push_rooms(&two.other, json!({ "!later:localhost": joined_room(BOB) }));
    two.until_listed(&two.bob, "!later:localhost").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_in_the_background_that_loses_its_session_takes_nothing_else_with_it() {
    let two = two_accounts("background-session-over", SyncPolicy::AllOnline).await;
    two.switch_to(two.bob.id()).await;
    let changes_before = two.app.heard.named("accounts_changed").len();

    let revoked = Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "gone" }),
    );
    two.app.server.state().failures.push(("/sync", revoked));
    two.app
        .heard
        .until(|heard| {
            let changes = heard
                .iter()
                .filter(|heard| heard.name == "accounts_changed");
            changes.count() > changes_before
        })
        .await;

    assert!(!two.alice.is_running(), "its tasks went with it");
    assert!(two.bob.is_running());
    assert_eq!(
        two.app.manager.foreground().map(|front| front.id().clone()),
        Some(two.bob.id().clone())
    );
    assert!(two.app.heard.named("logged_out").is_empty());
    assert!(
        two.alice.dir().path().exists(),
        "the user did not give it up"
    );
    assert!(two.summary_of(two.alice.id()).await.needs_sign_in);
    push_rooms(&two.other, json!({ "!later:localhost": joined_room(BOB) }));
    two.until_listed(&two.bob, "!later:localhost").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_in_the_background_says_what_waits_in_it() {
    let two = two_accounts("background-unread", SyncPolicy::AllOnline).await;
    let (app_server, alice) = (&two.app.server, &two.alice);

    unread_message(&two, alice, app_server, ALICE).await;
    two.until_unread(alice.id(), 1).await;

    assert_eq!(two.summary_of(alice.id()).await.unread.unread_count, 1);
}

/// The app shows the notifications of the account in front only, so the
/// one behind it tells of nothing, and looks at nothing for it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn only_the_account_in_front_tells_of_what_sync_brings() {
    let two = two_accounts("background-tells-nothing", SyncPolicy::AllOnline).await;
    let told = |heard: &[Heard], account: &AccountId| {
        let of_account = |heard: &&Heard| heard.account.as_ref() == Some(account);
        heard
            .iter()
            .filter(of_account)
            .filter(|heard| heard.name == "notification")
            .count()
    };
    let looked = pause::arm_of("notify.live.looked", "!news:localhost".to_owned());

    unread_message(&two, &two.alice, &two.app.server, ALICE).await;
    looked.until_arrived().await;
    looked.release();
    unread_message(&two, &two.bob, &two.other, BOB).await;
    let bob = two.bob.id().clone();
    two.app.heard.until(|heard| told(heard, &bob) == 1).await;

    assert_eq!(told(&two.app.heard.all(), two.alice.id()), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_total_that_stays_the_same_is_told_once() {
    let two = two_accounts("unread-once", SyncPolicy::AllOnline).await;
    let total = |unread_count| AccountUnreadData {
        unread_count,
        unread_mentions_count: 0,
    };

    two.bob.publish_unread(total(7));
    two.bob.publish_unread(total(7));
    two.bob.publish_unread(total(8));

    let told: Vec<Value> = two.app.heard.named("account_unread");
    let sevens = told.iter().filter(|data| data["unreadCount"] == 7);
    assert_eq!(sevens.count(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_hot_restart_tells_the_totals_dart_forgot() {
    let two = two_accounts("unread-hot-restart", SyncPolicy::AllOnline).await;
    let (app_server, alice) = (&two.app.server, &two.alice);
    unread_message(&two, alice, app_server, ALICE).await;
    two.until_unread(alice.id(), 1).await;
    let told_before = two.app.heard.named("account_unread").len();

    two.app.manager.configure(PathBuf::new()).await;

    let told = two.app.heard.named("account_unread");
    assert!(
        told[told_before..]
            .iter()
            .any(|data| data["unreadCount"] == 1),
        "the total of the account in the background is lost to Dart"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_the_account_left_behind_stops_and_finds_everything_when_back() {
    let (two, late) = alice_left_with_a_late_request("phone-switch").await;
    assert!(!two.alice.is_running());
    let rounds = two.app.server.state().syncs.len();
    late.release();
    late.until_taken_in().await;

    push_rooms(
        &two.app.server,
        json!({ "!while-away:localhost": joined_room(ALICE) }),
    );
    push_rooms(&two.other, json!({ "!of-bob:localhost": joined_room(BOB) }));
    two.until_listed(&two.bob, "!of-bob:localhost").await;
    assert_eq!(two.app.server.state().syncs.len(), rounds, "it still syncs");

    two.switch_to(two.alice.id()).await;

    let alice = two.app.foreground();
    two.until_listed(&alice, "!while-away:localhost").await;
    assert!(!two.bob.is_running());
}

/// Her server answers what alice asked before she stopped, after she
/// stopped, and nobody hears it: she has to come back from where she saved
/// her positions, and gets the room and the key of its message once more.
#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_what_the_server_answered_after_the_account_left_comes_again_when_back() {
    let connections = [ROOMS_CONNECTION, E2EE_CONNECTION];
    let (two, caught_up, late) =
        alice_caught_up_with_late_requests("phone-late-answer", &connections).await;
    let writer = TestDevice::new(&two.app.server, BOB, "BOBDEVICE").await;
    let room = room_with_a_secret(&writer).await;
    push_rooms(&two.app.server, json!({ SECRET_ROOM: room }));
    caught_up.release();
    two.alice_stopped().await;
    let left = two.app.server.state().syncs.len();

    for requests in &late {
        requests.release();
        requests.until_taken_in().await;
    }
    let answered_late = two.app.server.state().syncs[left..].to_vec();
    assert_eq!(answered_late.len(), 2, "{answered_late:?}");
    assert!(two.app.server.state().room_responses.is_empty());
    assert!(!says_the_secret(&two.app.heard.all(), two.alice.id()));
    let back = two.app.server.state().syncs.len();
    let asked_again: Vec<_> = connections
        .iter()
        .map(|connection| two.app.server.requests.take_in_late(&conn_id(connection)))
        .collect();

    two.switch_to(two.alice.id()).await;

    for requests in &asked_again {
        requests.until_arrived().await;
        requests.release();
        requests.until_taken_in().await;
    }
    let syncs = two.app.server.state().syncs[back..].to_vec();
    for asked_late in answered_late {
        let first_again = syncs
            .iter()
            .find(|sync| sync.connection == asked_late.connection);
        assert_eq!(first_again, Some(&asked_late));
    }
    two.app
        .heard
        .until(|heard| says_the_secret(heard, two.alice.id()))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_the_switcher_shows_what_waited_when_the_account_stopped() {
    let two = two_accounts("phone-unread", SyncPolicy::ForegroundOnly).await;
    two.switch_to(two.alice.id()).await;
    let alice = two.app.foreground();
    unread_message(&two, &alice, &two.app.server, ALICE).await;
    two.until_unread(alice.id(), 1).await;

    two.switch_to(two.bob.id()).await;

    assert!(!alice.is_running());
    assert_eq!(two.summary_of(alice.id()).await.unread.unread_count, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_the_account_behind_keeps_its_profile_for_the_switcher_before_it_leaves() {
    let two = two_accounts("phone-profile", SyncPolicy::ForegroundOnly).await;
    assert_eq!(two.summary_of(two.alice.id()).await.display_name, None);
    serve_profile(&two.app.server, "Alice");

    two.app.manager.catch_up_behind().await;
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;

    assert!(two.app.manager.account(two.alice.id()).is_none());
    let summary = two.summary_of(two.alice.id()).await;
    assert_eq!(summary.display_name.as_deref(), Some("Alice"));
    let kept = summary.avatar_path.map(std::fs::read);
    assert_eq!(
        kept.and_then(Result::ok).as_deref(),
        Some(b"avatar".as_slice())
    );

    let fetched = profile_requests(&two.app.server);
    two.app.manager.catch_up_behind().await;
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;
    assert_eq!(
        profile_requests(&two.app.server),
        fetched,
        "a start fetches the profile the card has again"
    );
}

impl TwoAccounts {
    /// Has alice, behind bob on a phone, catch up and leave once.
    async fn alice_behind_once(&self) {
        self.app.manager.catch_up_behind().await;
        self.app
            .manager
            .background_start_finished(self.alice.dir())
            .await;
        assert!(
            self.app.manager.account(self.alice.id()).is_none(),
            "alice left"
        );
    }

    fn alice_card(&self) -> crate::accounts::layout::AccountCard {
        self.alice.dir().card()
    }

    fn alice_shows_an_avatar(&self) -> bool {
        self.alice.dir().kept_avatar(&self.alice_card()).is_some()
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_a_profile_that_stays_rate_limited_does_not_keep_the_account_behind() {
    let two = two_accounts("phone-profile-limited", SyncPolicy::ForegroundOnly).await;
    let limited = Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "retry_after_ms": 600_000 }),
    );
    fail_profile(&two.app.server, limited);
    let fetched = profile_requests(&two.app.server);

    two.alice_behind_once().await;
    assert_eq!(profile_requests(&two.app.server), fetched + 1);
    assert_eq!(two.alice_card().display_name, None);

    serve_profile(&two.app.server, "Alice");
    two.alice_behind_once().await;
    assert_eq!(two.alice_card().display_name.as_deref(), Some("Alice"));
    assert!(two.alice_shows_an_avatar());
}

impl TwoAccounts {
    /// The session alice catches up with behind bob.
    fn alice_behind(&self) -> Arc<Session> {
        let session = self
            .app
            .manager
            .account(self.alice.id())
            .and_then(|alice| alice.session());
        match session {
            Some(session) => session,
            None => panic!("alice is not catching up"),
        }
    }

    /// Has alice's next request for sync fail.
    fn fail_next_sync_of_alice(&self) {
        let down = Route::with_status("502 Bad Gateway", json!({}));
        self.app.server.state().failures.push(("/sync", down));
    }

    /// Alice left without a copy of the avatar the server holds back, and
    /// takes one once it gives it.
    async fn alice_left_without_the_held_avatar(&self, held: &HeldAnswers) {
        self.app
            .manager
            .background_start_finished(self.alice.dir())
            .await;
        assert!(self.app.manager.account(self.alice.id()).is_none());
        assert_eq!(self.alice_card().display_name.as_deref(), Some("Alice"));
        assert!(!self.alice_shows_an_avatar());

        held.release();
        self.alice_behind_once().await;
        assert!(self.alice_shows_an_avatar());
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_an_avatar_that_hangs_does_not_keep_the_account_behind_once_sync_is_lost() {
    let two = two_accounts("phone-avatar-hangs", SyncPolicy::ForegroundOnly).await;
    serve_profile(&two.app.server, "Alice");
    let held = two.app.server.requests.hold("/alice-avatar");
    let settling = pause::arm(crate::ops::SETTLING);

    two.app.manager.catch_up_behind().await;
    settling.until_arrived().await;
    held.until_arrived().await;
    let session = two.alice_behind();
    two.fail_next_sync_of_alice();
    held.until_hung_up().await;
    // Sync is back, and the attempt for its next catch-up hangs on the
    // avatar again before alice gets to look.
    session.account.own_profile.until_attempting_for(2).await;
    settling.release();

    two.alice_left_without_the_held_avatar(&held).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_an_avatar_that_hangs_is_given_up_for_sync_lost_and_back_before_anyone_looked() {
    let two = two_accounts("phone-avatar-hangs-unseen", SyncPolicy::ForegroundOnly).await;
    serve_profile(&two.app.server, "Alice");
    let held = two.app.server.requests.hold("/alice-avatar");
    let settling = pause::arm(crate::ops::SETTLING);
    let watching = pause::arm(crate::ops::WATCHING_SYNC);

    two.app.manager.catch_up_behind().await;
    settling.until_arrived().await;
    watching.until_arrived().await;
    held.until_arrived().await;
    let session = two.alice_behind();
    let mut caught_up = session.sync.subscribe_to_caught_up();
    two.fail_next_sync_of_alice();
    let back = caught_up
        .wait_for(|caught_up| *caught_up >= 2)
        .await
        .is_ok();
    assert!(back);
    watching.release();
    held.until_hung_up().await;
    settling.release();

    two.alice_left_without_the_held_avatar(&held).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_a_change_that_failed_to_come_is_fetched_once_at_the_next_start() {
    let two = two_accounts("phone-profile-stale", SyncPolicy::ForegroundOnly).await;
    serve_profile(&two.app.server, "Alice");
    two.alice_behind_once().await;
    assert_eq!(two.alice_card().display_name.as_deref(), Some("Alice"));
    assert!(two.alice_shows_an_avatar());

    let refused = Route::with_status("403 Forbidden", json!({ "errcode": "M_FORBIDDEN" }));
    fail_profile(&two.app.server, refused);
    let joined = own_join("Alice B.", Some(AVATAR_URL));
    push_rooms(
        &two.app.server,
        json!({ "!renamed:localhost": room_with_timeline(vec![joined]) }),
    );
    two.alice_behind_once().await;
    let card = two.alice_card();
    assert!(card.profile_stale);
    assert_eq!(
        card.display_name.as_deref(),
        Some("Alice"),
        "the old one shows"
    );
    assert!(two.alice_shows_an_avatar());

    serve_profile(&two.app.server, "Alice B.");
    let fetched = profile_requests(&two.app.server);
    two.alice_behind_once().await;
    let card = two.alice_card();
    assert!(!card.profile_stale);
    assert_eq!(card.display_name.as_deref(), Some("Alice B."));
    assert_eq!(profile_requests(&two.app.server), fetched + 1);

    two.alice_behind_once().await;
    assert_eq!(profile_requests(&two.app.server), fetched + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_a_change_coming_in_as_the_account_leaves_is_kept_for_the_next_start() {
    let two = two_accounts("phone-profile-late-change", SyncPolicy::ForegroundOnly).await;
    serve_profile(&two.app.server, "Alice");
    two.alice_behind_once().await;
    let refused = Route::with_status("403 Forbidden", json!({ "errcode": "M_FORBIDDEN" }));
    fail_profile(&two.app.server, refused);
    let caught_up = pause::arm(crate::accounts::BEHIND_CAUGHT_UP);
    let noticing = pause::arm(crate::ops::NOTICING);

    two.app.manager.catch_up_behind().await;
    caught_up.until_arrived().await;
    let Some(alice) = two.app.manager.account(two.alice.id()) else {
        panic!("alice is catching up");
    };
    let joined = own_join("Alice B.", Some(AVATAR_URL));
    push_rooms(
        &two.app.server,
        json!({
            "!renamed:localhost": room_with_timeline(vec![joined]),
            "!late:localhost": joined_room(ALICE),
        }),
    );
    two.until_listed(&alice, "!late:localhost").await;
    caught_up.release();

    let ended = alice.tasks().token();
    let ended_first = tokio::select! {
        biased;
        () = noticing.until_arrived() => false,
        () = ended.cancelled() => true,
    };
    assert!(!ended_first, "alice ended before the change was marked");
    noticing.release();
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;

    let card = two.alice_card();
    assert!(card.profile_stale);
    assert_eq!(card.display_name.as_deref(), Some("Alice"));
}

/// Keeps alice from catching up: her keys do not get through.
fn cut_off_e2ee(server: &TestServer) {
    let trouble = Route::with_status("502 Bad Gateway", json!({}));
    let e2ee = E2EE_CONNECTION.to_owned();
    server.state().outages.push((e2ee, trouble));
}

fn has_room(account: &Account, room: &str) -> bool {
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let rows = session.rooms.snapshot().rows;
    rows.iter().any(|row| row.room_id == room)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_coming_back_fetches_the_rooms_of_the_account_behind_and_stops() {
    let two = two_accounts("phone-catch-up", SyncPolicy::ForegroundOnly).await;
    assert!(two.app.manager.account(two.alice.id()).is_none());
    push_rooms(
        &two.app.server,
        json!({ "!while-away:localhost": joined_room(ALICE) }),
    );

    two.app.manager.catch_up_behind().await;
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;

    assert!(two.app.manager.account(two.alice.id()).is_none());
    assert_eq!(two.app.foreground().id(), two.bob.id());
    let rounds = two.app.server.state().syncs.len();
    push_rooms(&two.other, json!({ "!of-bob:localhost": joined_room(BOB) }));
    two.until_listed(&two.bob, "!of-bob:localhost").await;
    assert_eq!(two.app.server.state().syncs.len(), rounds, "it still syncs");

    // What it fetched is stored: the list is there before the server says
    // anything.
    let down = Route::with_status("502 Bad Gateway", json!({}));
    let sync = "/sync".to_owned();
    two.app.server.state().outages.push((sync, down));
    two.switch_to(two.alice.id()).await;
    assert!(has_room(&two.app.foreground(), "!while-away:localhost"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_signing_in_to_another_account_lets_the_one_now_behind_catch_up() {
    let policy = SyncPolicy::ForegroundOnly;
    let two = bob_just_logged_in("phone-catch-up-login", policy, cut_off_e2ee).await;
    push_rooms(
        &two.app.server,
        json!({ "!after-login:localhost": joined_room(ALICE) }),
    );

    two.until_listed(&two.alice, "!after-login:localhost").await;

    assert_eq!(two.app.foreground().id(), two.bob.id());
    two.app.server.state().outages.clear();
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;
    assert!(two.app.manager.account(two.alice.id()).is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_the_account_behind_stops_only_with_its_to_device_messages_taken_in() {
    let two = two_accounts("phone-catch-up-keys", SyncPolicy::ForegroundOnly).await;
    let session = std::fs::read(two.alice.dir().path().join("meteor_session.json"));
    let session: Value = match session.map(|session| serde_json::from_slice(&session)) {
        Ok(Ok(session)) => session,
        failed => panic!("{failed:?}"),
    };
    let Some(device) = session["session"]["Matrix"]["device_id"].as_str() else {
        panic!("{session}");
    };
    // The server keeps the long polls, so that only what asks at once gets
    // an answer.
    let long_polls = HeldAnswers::default();
    {
        let mut server = two.app.server.state();
        server.e2ee_long_polls = Some(long_polls.clone());
        server.to_device_limit = Some(1);
        for _ in 0..3 {
            server.deliver((ALICE, device), BOB, "m.dummy", json!({}));
        }
    }

    two.app.manager.catch_up_behind().await;
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;

    assert!(two.app.manager.account(two.alice.id()).is_none());
    // Asking with the last token is what makes the server let go of them.
    assert!(two.app.server.state().inbox(ALICE, device).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_the_account_behind_stays_until_its_room_list_is_in() {
    let (two, late) = alice_left_with_a_late_request("phone-catch-up-rooms").await;
    let room_list = HeldAnswers::default();
    let mut kept_back = Route::with_status("502 Bad Gateway", json!({}));
    kept_back.held = Some(room_list.clone());
    let rooms = ROOMS_CONNECTION.to_owned();
    two.app.server.state().outages.push((rooms, kept_back));
    push_rooms(
        &two.app.server,
        json!({ "!kept-back:localhost": joined_room(ALICE) }),
    );
    late.release();
    late.until_taken_in().await;

    two.app.manager.catch_up_behind().await;
    room_list.until_arrived().await;
    let Some(behind) = two.app.manager.account(two.alice.id()) else {
        panic!("alice is not catching up");
    };
    let Some(session) = behind.session() else {
        panic!("alice has no session");
    };
    // Two rounds, for what the first one lets go of to get its turn.
    session.crypto.catch_up().drained().await;
    session.crypto.catch_up().drained().await;
    assert!(behind.is_running());
    drop(session);

    two.app.server.state().outages.clear();
    room_list.release();
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;
    assert!(!behind.is_running());
    let down = Route::with_status("502 Bad Gateway", json!({}));
    let sync = "/sync".to_owned();
    two.app.server.state().outages.push((sync, down));
    two.switch_to(two.alice.id()).await;
    assert!(has_room(&two.app.foreground(), "!kept-back:localhost"));
}

const MANY_ROOMS: u32 = 150;

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_the_account_behind_stays_until_the_end_of_a_long_room_list() {
    let two = two_accounts("phone-catch-up-long-list", SyncPolicy::ForegroundOnly).await;
    let last_window = HeldAnswers::default();
    let mut kept_back = Route::with_status("502 Bad Gateway", json!({}));
    kept_back.held = Some(last_window.clone());
    let to_the_end = format!("[[0,{}]]", MANY_ROOMS - 1);
    {
        let mut server = two.app.server.state();
        server.listed_rooms = MANY_ROOMS;
        server.listed_up_to.clear();
        server.outages.push((to_the_end, kept_back));
    }

    two.app.manager.catch_up_behind().await;
    last_window.until_arrived().await;
    let Some(behind) = two.app.manager.account(two.alice.id()) else {
        panic!("alice is not catching up");
    };
    let Some(session) = behind.session() else {
        panic!("alice has no session");
    };
    // The first hundred rooms are in, and with them the room list runs.
    assert_eq!(two.app.server.state().listed_up_to, [19, 99]);
    session.crypto.catch_up().drained().await;
    session.crypto.catch_up().drained().await;
    session.timelines.settled().await;
    assert!(behind.is_running());
    drop(session);

    push_rooms(
        &two.app.server,
        json!({ "!far-down:localhost": joined_room(ALICE) }),
    );
    two.app.server.state().outages.clear();
    last_window.release();
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;

    assert!(!behind.is_running());
    // One more start from the small window, after the failure, and none
    // for having stopped too early.
    let asked_for = two.app.server.state().listed_up_to.clone();
    assert_eq!(asked_for[..4], [19, 99, 19, 99], "{asked_for:?}");
    let to_the_end = u64::from(MANY_ROOMS - 1);
    assert!(asked_for.len() > 4, "{asked_for:?}");
    assert!(
        asked_for[4..].iter().all(|end| *end == to_the_end),
        "{asked_for:?}"
    );
    let down = Route::with_status("502 Bad Gateway", json!({}));
    let sync = "/sync".to_owned();
    two.app.server.state().outages.push((sync, down));
    two.switch_to(two.alice.id()).await;
    assert!(has_room(&two.app.foreground(), "!far-down:localhost"));
}

const SECRET_ROOM: &str = "!secret:localhost";

fn secret_room_id() -> &'static RoomId {
    match <&RoomId>::try_from(SECRET_ROOM) {
        Ok(room) => room,
        Err(error) => panic!("{error}"),
    }
}

/// A new encrypted room whose only message is one `writer` wrote after
/// sending alice its key.
async fn room_with_a_secret(writer: &TestDevice) -> Value {
    writer.send_room_key(ALICE, secret_room_id()).await;
    let content = json!({ "msgtype": "m.text", "body": "secret" });
    let content = match Raw::new(&content) {
        Ok(content) => content.cast_unchecked(),
        Err(error) => panic!("{error}"),
    };
    let encrypted = match writer.driver.guard().await {
        Ok(guard) => {
            guard
                .encrypt_room_event_raw(secret_room_id(), "m.room.message", &content)
                .await
        }
        Err(error) => panic!("{error}"),
    };
    let content: Value = match encrypted.map(|encrypted| encrypted.content.deserialize_as()) {
        Ok(Ok(content)) => content,
        failed => panic!("{failed:?}"),
    };
    let members = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
    ];
    let mut room = new_room(members, true);
    room["timeline"] = json!([{
        "type": "m.room.encrypted",
        "sender": BOB,
        "event_id": "$message",
        "origin_server_ts": 2,
        "content": content,
    }]);
    room
}

fn says_the_secret(heard: &[Heard], account: &AccountId) -> bool {
    let of_account = heard
        .iter()
        .filter(|heard| heard.account.as_ref() == Some(account));
    of_account
        .flat_map(|heard| match heard.name {
            "room_list" => heard.data.as_array().cloned().unwrap_or_default(),
            "room_summary" => vec![heard.data.clone()],
            _ => Vec::new(),
        })
        .any(|row| row["id"] == SECRET_ROOM && row["lastMessage"].to_string().contains("secret"))
}

/// Stops the timelines of the next account to start where they take their
/// first commit. Those of bob, who is running, have nothing to take: his
/// server keeps its answer back and what he had before is dealt with.
async fn hold_timelines_of_the_next_account(two: &TwoAccounts) -> Arc<Pause> {
    let quiet = HeldAnswers::default();
    let mut kept_back = Route::with_status("502 Bad Gateway", json!({}));
    kept_back.held = Some(quiet.clone());
    let rooms = ROOMS_CONNECTION.to_owned();
    two.other.state().outages.push((rooms, kept_back));
    quiet.until_arrived().await;
    let Some(session) = two.bob.session() else {
        panic!("bob has no session");
    };
    session.timelines.settled().await;
    pause::arm("timelines.commit.taking")
}

/// Returns alice with her whole room list and all her to-device messages in.
async fn alice_with_everything_fetched(two: &TwoAccounts) -> Arc<Account> {
    let Some(behind) = two.app.manager.account(two.alice.id()) else {
        panic!("alice is not catching up");
    };
    let Some(session) = behind.session() else {
        panic!("alice has no session");
    };
    session.sync.until_whole_list().await;
    session.crypto.catch_up().drained().await;
    session.crypto.catch_up().drained().await;
    behind
}

/// Keeps what the e2ee connection of alice asks next from her server until
/// released, and with it the keys the server holds for her.
fn keep_keys_from_alice(two: &TwoAccounts) -> LateRequests {
    let requests = &two.app.server.requests;
    requests.take_in_late(&conn_id(E2EE_CONNECTION))
}

async fn until_alice_says_the_secret(two: &TwoAccounts) {
    let alice = two.alice.id();
    let said = |heard: &[Heard]| says_the_secret(heard, alice);
    two.app.heard.until(said).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_the_account_behind_stops_only_with_its_messages_read_with_their_keys() {
    let two = two_accounts("phone-catch-up-timelines", SyncPolicy::ForegroundOnly).await;
    let writer = TestDevice::new(&two.app.server, BOB, "BOBDEVICE").await;
    let room = room_with_a_secret(&writer).await;
    push_rooms(&two.app.server, json!({ SECRET_ROOM: room }));
    let taking = hold_timelines_of_the_next_account(&two).await;
    // A key that got to the timelines ahead of the commit would have them
    // read the message before they stop at it.
    let keys = keep_keys_from_alice(&two);

    two.app.manager.catch_up_behind().await;
    taking.until_arrived().await;
    keys.release();
    let behind = alice_with_everything_fetched(&two).await;
    assert!(behind.is_running());
    assert!(!says_the_secret(&two.app.heard.all(), two.alice.id()));

    taking.release();
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;

    assert!(!behind.is_running());
    assert!(says_the_secret(&two.app.heard.all(), two.alice.id()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_a_key_ahead_of_the_commit_of_its_message_has_it_read_at_once() {
    let two = two_accounts("phone-catch-up-key-first", SyncPolicy::ForegroundOnly).await;
    let writer = TestDevice::new(&two.app.server, BOB, "BOBDEVICE").await;
    let room = room_with_a_secret(&writer).await;
    push_rooms(&two.app.server, json!({ SECRET_ROOM: room }));
    let stored = pause::arm("rooms.sync.stored");
    let keys = keep_keys_from_alice(&two);

    two.app.manager.catch_up_behind().await;
    stored.until_arrived().await;
    keys.release();

    until_alice_says_the_secret(&two).await;
    stored.release();
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;
    assert!(two.app.manager.account(two.alice.id()).is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_an_account_still_reading_its_messages_can_be_brought_to_the_front() {
    let two = two_accounts("phone-catch-up-reading", SyncPolicy::ForegroundOnly).await;
    push_rooms(
        &two.app.server,
        json!({ "!before:localhost": joined_room(ALICE) }),
    );
    let taking = hold_timelines_of_the_next_account(&two).await;
    two.app.manager.catch_up_behind().await;
    taking.until_arrived().await;
    let behind = alice_with_everything_fetched(&two).await;

    two.switch_to(two.alice.id()).await;
    taking.release();
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;

    assert!(Arc::ptr_eq(&behind, &two.app.foreground()));
    assert!(behind.is_running());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn winding_down_waits_for_the_timelines_to_take_what_was_stored() {
    let app = App::start("wind-down-timelines").await;
    let alice = app.login("alice").await;
    let Some(session) = alice.session() else {
        panic!("alice has no session");
    };
    let writer = TestDevice::new(&app.server, BOB, "BOBDEVICE").await;
    let room = room_with_a_secret(&writer).await;
    session.crypto.catch_up().drained().await;
    session.crypto.catch_up().drained().await;
    session.timelines.settled().await;
    let taking = pause::arm("timelines.commit.taking");
    app.sync_rooms(json!({ SECRET_ROOM: room })).await;
    taking.until_arrived().await;
    session.sync.until_whole_list().await;
    // Stopped already, winding down gets to the timelines without a wait.
    session.sync.stop_syncing().await;
    let runtime = MatrixRuntime::new(SessionEnder::default().callback());

    let mut wound_down = pin!(runtime.wind_down(&alice));
    assert!(futures_util::poll!(&mut wound_down).is_pending());
    taking.release();
    let unread = wound_down.await;

    assert!(unread.is_some(), "the whole list was in");
    assert!(says_the_secret(&app.heard.all(), alice.id()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn winding_down_as_the_list_turns_out_longer_connects_again_to_fetch_the_rest() {
    let app = App::start("wind-down-longer-list").await;
    let alice = app.login("alice").await;
    let Some(session) = alice.session() else {
        panic!("alice has no session");
    };
    session.sync.until_whole_list().await;
    let grown = pause::arm("rooms.sync.list_not_whole");
    app.server.state().listed_rooms = MANY_ROOMS;
    grown.until_arrived().await;
    let runtime = MatrixRuntime::new(SessionEnder::default().callback());

    let unread = runtime.wind_down(&alice).await;

    assert_eq!(unread, None);
    session.sync.until_connected().await;
    session.sync.until_whole_list().await;
    let asked_for = app.server.state().listed_up_to.clone();
    assert_eq!(asked_for.last(), Some(&u64::from(MANY_ROOMS - 1)));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_list_that_starts_over_after_a_failure_is_whole_only_once_it_grew_back() {
    let app = App::start("list-starts-over").await;
    let alice = app.login("alice").await;
    let Some(session) = alice.session() else {
        panic!("alice has no session");
    };
    session.sync.until_whole_list().await;
    let trouble = HeldAnswers::default();
    let failing = Route::with_status("502 Bad Gateway", json!({})).held_by(&trouble);
    let rooms = ROOMS_CONNECTION.to_owned();
    app.server.state().outages.push((rooms, failing));
    trouble.until_arrived().await;

    trouble.release();
    session.sync.until_list_not_whole().await;

    app.server.state().outages.clear();
    session.sync.until_whole_list().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_the_card_counts_what_the_catch_up_brought_without_being_told() {
    let two = two_accounts("phone-catch-up-unread", SyncPolicy::ForegroundOnly).await;
    let mut room = joined_room(ALICE);
    room["timeline"] = json!([message_from("@carol:localhost")]);
    push_rooms(&two.app.server, json!({ "!news:localhost": room }));
    // Whatever follows the rooms to tell of them gets no further than its
    // first look.
    two.app.heard.fall_behind();

    two.app.manager.catch_up_behind().await;
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;

    assert!(two.app.manager.account(two.alice.id()).is_none());
    assert_eq!(two.summary_of(two.alice.id()).await.unread.unread_count, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_an_account_brought_to_the_front_while_catching_up_syncs_on() {
    let two = two_accounts("phone-catch-up-front", SyncPolicy::ForegroundOnly).await;
    cut_off_e2ee(&two.app.server);
    push_rooms(
        &two.app.server,
        json!({ "!before:localhost": joined_room(ALICE) }),
    );
    two.app.manager.catch_up_behind().await;
    two.until_listed(&two.alice, "!before:localhost").await;
    let Some(behind) = two.app.manager.account(two.alice.id()) else {
        panic!("alice is not catching up");
    };
    let rounds = two.app.server.state().syncs.len();

    two.switch_to(two.alice.id()).await;
    two.app.server.state().outages.clear();
    push_rooms(
        &two.app.server,
        json!({ "!after:localhost": joined_room(ALICE) }),
    );
    two.until_listed(&two.alice, "!after:localhost").await;
    two.app
        .manager
        .background_start_finished(two.alice.dir())
        .await;

    assert!(Arc::ptr_eq(&behind, &two.app.foreground()));
    assert!(behind.is_running());
    assert!(has_room(&behind, "!before:localhost"));
    let state = two.app.server.state();
    assert!(state.room_responses.is_empty());
    let started_over = state.syncs[rounds..].iter().any(|sync| sync.pos.is_none());
    assert!(!started_over, "{:?}", &state.syncs[rounds..]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_a_catch_up_cut_short_goes_on_from_its_position_at_the_next_start() {
    let two = two_accounts("phone-catch-up-cut", SyncPolicy::ForegroundOnly).await;
    let (alice, bob) = (two.alice.id().clone(), two.bob.id().clone());
    let alice_dir = two.alice.dir().clone();
    cut_off_e2ee(&two.app.server);
    push_rooms(
        &two.app.server,
        json!({ "!before:localhost": joined_room(ALICE) }),
    );
    two.app.manager.catch_up_behind().await;
    two.until_listed(&two.alice, "!before:localhost").await;
    let _bobs_server = two.other;
    let (server, dir) = two.app.stop().await;
    let rounds = server.state().syncs.len();
    server.state().outages.clear();
    push_rooms(&server, json!({ "!after:localhost": joined_room(ALICE) }));

    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::under(SyncPolicy::ForegroundOnly, server, dir, runtime, ender).await;
    app.manager.background_start_finished(&alice_dir).await;

    assert_eq!(app.foreground().id(), &bob);
    assert!(app.manager.account(&alice).is_none());
    let heard = app.heard.all();
    assert!(
        heard
            .iter()
            .any(|heard| listed(heard, &alice, "!after:localhost"))
    );
    let state = app.server.state();
    assert!(state.room_responses.is_empty());
    assert!(state.syncs.len() > rounds);
    let started_over = state.syncs[rounds..].iter().any(|sync| sync.pos.is_none());
    assert!(!started_over, "{:?}", &state.syncs[rounds..]);
}

const LONGER_THAN_ANY_TEST_MS: u32 = 600_000;

/// The app started again on what `stopped` left, under the desktop policy.
async fn started_on((server, dir): (TestServer, crate::testing::ScratchDir)) -> App {
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    App::under(SyncPolicy::AllOnline, server, dir, runtime, ender).await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_whose_crypto_store_another_process_keeps_waits_behind_the_others() {
    let two = two_accounts("store-kept", SyncPolicy::AllOnline).await;
    let (alice, bob) = (two.alice.id().clone(), two.bob.id().clone());
    let alice_store = two.alice.dir().store();
    let _bobs_server = two.other;
    let stopped = two.app.stop().await;
    lease_as_another_process(&alice_store, LONGER_THAN_ANY_TEST_MS).await;

    let app = started_on(stopped).await;

    assert_eq!(app.foreground().id(), &bob);
    assert!(app.manager.account(&alice).is_none());

    // Quitting does not wait for the store either, and what the wait left
    // behind is no obstacle to the next start.
    let app = started_on(app.stop().await).await;
    assert!(app.manager.account(&alice).is_none());

    lease_as_another_process(&alice_store, 1).await;
    app.manager.background_starts_finished().await;

    assert!(app.manager.account(&alice).is_some());
    assert_eq!(app.foreground().id(), &bob);
}

fn presence_sent_to(server: &TestServer) -> usize {
    let state = server.state();
    let sent = state.requests.iter();
    sent.filter(|(line, _)| line.starts_with("PUT") && line.contains("/presence/"))
        .count()
}

async fn until_presence_sent_to(server: &TestServer, times: usize) {
    let goal = presence_sent_to(server) + times;
    while presence_sent_to(server) < goal {
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
}

async fn report_presence(account: &Account) {
    // The server here answers nothing to it, and a beat never minds that.
    let reported = set_own_presence(account, "online".to_owned()).await;
    assert!(reported.is_err_and(|error| error.code != ErrorCode::SessionEnded));
}

fn beat_often() {
    TestHeartbeat::set(Duration::from_millis(50));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_only_the_account_in_front_repeats_its_presence() {
    beat_often();
    let two = two_accounts("beats-on-a-phone", SyncPolicy::ForegroundOnly).await;
    report_presence(&two.bob).await;

    let of_alice = presence_sent_to(&two.app.server);
    until_presence_sent_to(&two.other, 3).await;
    assert_eq!(presence_sent_to(&two.app.server), of_alice);

    two.switch_to(two.alice.id()).await;
    report_presence(&two.app.foreground()).await;
    let of_bob = presence_sent_to(&two.other);
    until_presence_sent_to(&two.app.server, 3).await;
    assert_eq!(presence_sent_to(&two.other), of_bob);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_desktop_the_account_behind_repeats_its_presence_too() {
    beat_often();
    let two = two_accounts("beats-on-a-desktop", SyncPolicy::AllOnline).await;
    report_presence(&two.alice).await;
    report_presence(&two.bob).await;

    until_presence_sent_to(&two.app.server, 3).await;
    until_presence_sent_to(&two.other, 3).await;
}

fn device_of(account: &Account) -> String {
    let session = std::fs::read(account.dir().path().join("meteor_session.json"));
    let session: Value = match session.map(|session| serde_json::from_slice(&session)) {
        Ok(Ok(session)) => session,
        failed => panic!("{failed:?}"),
    };
    match session["session"]["Matrix"]["device_id"].as_str() {
        Some(device) => device.to_owned(),
        None => panic!("{session}"),
    }
}

const SWITCHED_FLOW: &str = "switched-away-flow";

/// Another device of alice asks hers to verify it, and the request is up
/// before her.
async fn alice_asked_to_verify(two: &TwoAccounts, alice: &Account) {
    let second = TestDevice::new(&two.app.server, ALICE, "SECOND").await;
    let uploaded = second.outgoing.send_pending().await;
    assert!(uploaded.is_ok(), "{uploaded:?}");
    let request = json!({
        "from_device": "SECOND",
        "methods": ["m.sas.v1"],
        "timestamp": ruma::MilliSecondsSinceUnixEpoch::now(),
        "transaction_id": SWITCHED_FLOW,
    });
    let device = device_of(alice);
    two.app.server.state().deliver(
        (ALICE, &device),
        ALICE,
        "m.key.verification.request",
        request,
    );
    let id = alice.id().clone();
    two.app
        .heard
        .until(|heard| {
            heard.iter().any(|heard| {
                heard.name == "verification_status"
                    && heard.account.as_ref() == Some(&id)
                    && heard.data["flows"].as_array().is_some_and(|flows| {
                        flows.iter().any(|flow| flow["flowId"] == SWITCHED_FLOW)
                    })
            })
        })
        .await;
}

fn verification_cancels(server: &TestServer) -> Vec<Value> {
    server
        .state()
        .requests
        .iter()
        .filter(|(line, _)| line.contains("/sendToDevice/m.key.verification.cancel/"))
        .map(|(_, body)| body.clone())
        .collect()
}

/// A phone stops the account it switches away from, and with it the flows
/// it was verifying, so the other side is told before that rather than left
/// waiting for its own time to run out.
#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_a_switch_cancels_the_verifications_of_the_account_it_leaves_before_it_stops() {
    let two = two_accounts("phone-switch-verifying", SyncPolicy::ForegroundOnly).await;
    two.switch_to(two.alice.id()).await;
    let alice = two.app.foreground();
    alice_asked_to_verify(&two, &alice).await;

    two.switch_to(two.bob.id()).await;

    assert!(!alice.is_running());
    let cancels = verification_cancels(&two.app.server);
    assert_eq!(cancels.len(), 1, "{cancels:?}");
    let cancel = &cancels[0]["messages"][ALICE]["SECOND"];
    assert_eq!(cancel["code"], "m.user", "{cancel}");
    assert_eq!(cancel["transaction_id"], SWITCHED_FLOW, "{cancel}");
}

/// The user asked for the other account, and gets it however long the
/// server of this one keeps the cancel waiting.
#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_a_cancel_the_server_keeps_waiting_does_not_hold_up_the_switch() {
    let two = two_accounts("phone-switch-cancel-held", SyncPolicy::ForegroundOnly).await;
    two.switch_to(two.alice.id()).await;
    let alice = two.app.foreground();
    alice_asked_to_verify(&two, &alice).await;
    let held = HeldAnswers::default();
    let mut kept_waiting = Route::ok(json!({}));
    kept_waiting.held = Some(held.clone());
    let cancel = "/sendToDevice/m.key.verification.cancel/".to_owned();
    two.app.server.state().outages.push((cancel, kept_waiting));

    two.switch_to(two.bob.id()).await;

    held.until_arrived().await;
    assert!(!alice.is_running());
    assert_eq!(two.app.foreground().id(), two.bob.id());
    held.release();
}
