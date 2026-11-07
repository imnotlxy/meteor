//! Two accounts of one app, each on a server of its own: what a server sends
//! can only reach the account that server belongs to, unless something mixes
//! them up.

use super::super::MatrixRuntime;
use super::super::testing::{App, Heard, SessionEnder, member, new_room};
use crate::accounts::{Account, PasswordLogin, SyncPolicy};
use crate::crypto::test_server::{ALICE, BOB, TestServer, lease_as_another_process};
use crate::ops::{TEST_HEARTBEAT, set_own_presence};
use meteor_dto::{AccountId, AccountSummaryData, AccountUnreadData, ErrorCode};
use meteor_net::testing::Route;
use serde_json::{Value, json};
use std::path::PathBuf;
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
    let app = App::start_under(name, policy).await;
    let alice = app.login("alice").await;
    app.heard.until_idle().await;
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

#[tokio::test]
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

#[tokio::test]
async fn the_backfill_of_the_account_in_front_goes_first_after_a_switch_too() {
    let two = two_accounts("switch-backfill", SyncPolicy::AllOnline).await;
    let turns = two.bob.backfill_turns();
    assert!(Arc::ptr_eq(&turns, &two.alice.backfill_turns()));
    assert_eq!(turns.foreground_account().as_ref(), Some(two.bob.id()));

    two.switch_to(two.alice.id()).await;

    assert_eq!(turns.foreground_account().as_ref(), Some(two.alice.id()));
}

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
async fn an_account_in_the_background_says_what_waits_in_it() {
    let two = two_accounts("background-unread", SyncPolicy::AllOnline).await;
    let (app_server, alice) = (&two.app.server, &two.alice);

    unread_message(&two, alice, app_server, ALICE).await;
    two.until_unread(alice.id(), 1).await;

    assert_eq!(two.summary_of(alice.id()).await.unread.unread_count, 1);
}

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
async fn on_a_phone_the_account_left_behind_stops_and_finds_everything_when_back() {
    let two = two_accounts("phone-switch", SyncPolicy::ForegroundOnly).await;
    assert!(!two.alice.is_running());
    let rounds = two.app.server.state().syncs.len();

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

#[tokio::test]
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

const LONGER_THAN_ANY_TEST_MS: u32 = 600_000;

/// The app started again on what `stopped` left, under the desktop policy.
async fn started_on((server, dir): (TestServer, crate::testing::ScratchDir)) -> App {
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    App::under(SyncPolicy::AllOnline, server, dir, runtime, ender).await
}

#[tokio::test]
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
    assert!(TEST_HEARTBEAT.set(Duration::from_millis(50)).is_ok());
}

#[tokio::test]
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

#[tokio::test]
async fn on_a_desktop_the_account_behind_repeats_its_presence_too() {
    beat_often();
    let two = two_accounts("beats-on-a-desktop", SyncPolicy::AllOnline).await;
    report_presence(&two.alice).await;
    report_presence(&two.bob).await;

    until_presence_sent_to(&two.app.server, 3).await;
    until_presence_sent_to(&two.other, 3).await;
}
