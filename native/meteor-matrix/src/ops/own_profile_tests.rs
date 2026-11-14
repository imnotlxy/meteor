use crate::accounts::{Account, AccountRuntime};
use crate::crypto::test_server::ALICE;
use crate::ops::account_info;
use crate::runtime::MatrixRuntime;
use crate::runtime::Session;
use crate::runtime::testing::{
    AVATAR_URL, App, fail_profile, member, new_room, own_join, profile_requests,
    room_with_timeline, serve_profile, serve_profile_with_avatar,
};
use meteor_net::testing::{HeldAnswers, Route};
use serde_json::json;
use std::sync::Arc;

const PROFILE: &str = "/profile/";

fn session_of(account: &Account) -> Arc<Session> {
    match account.session() {
        Some(session) => session,
        None => panic!("the account has no session"),
    }
}

/// Logs alice in with `name` as her profile, and returns once the card has
/// it.
async fn alice_as(app: &App, name: &str) -> (Arc<Account>, Arc<Session>) {
    serve_profile(&app.server, name);
    let alice = app.login("alice").await;
    let session = session_of(&alice);
    session.account.own_profile.settled_for(1).await;
    assert_eq!(alice.dir().card().display_name.as_deref(), Some(name));
    (alice, session)
}

/// Has sync fail once and come back: the next catch-up.
async fn lose_and_regain_sync(app: &App, session: &Session) {
    let attempts = session.account.own_profile.attempts();
    let down = Route::with_status("502 Bad Gateway", json!({}));
    app.server.state().failures.push(("/sync", down));
    app.heard
        .until_sync_state(|state| state["state"] != "idle")
        .await;
    session.sync.retry_now();
    session
        .account
        .own_profile
        .until_attempts(attempts + 1)
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_keeps_its_profile_and_avatar_for_the_switcher_without_being_asked() {
    let app = App::start("own-profile").await;
    let (alice, _session) = alice_as(&app, "Alice").await;

    let card = alice.dir().card();
    assert_eq!(card.avatar_url.as_deref(), Some(AVATAR_URL));
    assert_eq!(card.avatar_file_url.as_deref(), Some(AVATAR_URL));
    let kept = alice.dir().kept_avatar(&card).map(std::fs::read);
    assert_eq!(
        kept.and_then(Result::ok).as_deref(),
        Some(b"avatar".as_slice())
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_that_keeps_profiles_from_strangers_gives_the_account_its_own() {
    let app = App::start("own-profile-auth").await;
    {
        let mut state = app.server.state();
        state.requires_auth_for_profiles = true;
        state.rooms_api = Some(Box::new(|line, _| {
            line.contains(PROFILE)
                .then(|| Route::ok(json!({ "displayname": "Alice" })))
        }));
    }
    let alice = app.login("alice").await;
    session_of(&alice).account.own_profile.settled_for(1).await;

    assert_eq!(alice.dir().card().display_name.as_deref(), Some("Alice"));
}

/// Whatever failed this attempt, the next catch-up of sync tries again.
async fn a_failed_fetch_is_tried_again_at_the_next_catch_up(name: &str, failure: Route) {
    let app = App::start(name).await;
    fail_profile(&app.server, failure);
    let alice = app.login("alice").await;
    let session = session_of(&alice);
    session.account.own_profile.settled_for(1).await;
    assert_eq!(alice.dir().card().display_name, None);
    assert_eq!(profile_requests(&app.server), 1, "one attempt only");

    serve_profile(&app.server, "Alice");
    lose_and_regain_sync(&app, &session).await;

    assert_eq!(alice.dir().card().display_name.as_deref(), Some("Alice"));
    assert_eq!(profile_requests(&app.server), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_fetch_of_the_profile_is_tried_again_once_sync_is_back() {
    let refused = Route::with_status("403 Forbidden", json!({ "errcode": "M_FORBIDDEN" }));
    a_failed_fetch_is_tried_again_at_the_next_catch_up("own-profile-refused", refused).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_fetch_of_the_profile_cut_off_is_tried_again_once_sync_is_back() {
    a_failed_fetch_is_tried_again_at_the_next_catch_up("own-profile-cut", Route::hang_up()).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limited_fetch_of_the_profile_is_tried_again_once_sync_is_back() {
    let limited = Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "retry_after_ms": 1 }),
    );
    a_failed_fetch_is_tried_again_at_the_next_catch_up("own-profile-limited", limited).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_without_a_profile_of_the_account_leaves_nothing_to_fetch() {
    let app = App::start("own-profile-none").await;
    let unknown = Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_NOT_FOUND", "error": "Profile not found" }),
    );
    fail_profile(&app.server, unknown);
    let alice = app.login("alice").await;
    let session = session_of(&alice);
    session.account.own_profile.settled_for(1).await;
    assert_eq!(alice.dir().card().display_name.as_deref(), Some(ALICE));

    let down = Route::with_status("502 Bad Gateway", json!({}));
    app.server.state().failures.push(("/sync", down));
    app.heard
        .until_sync_state(|state| state["state"] != "idle")
        .await;
    session.sync.retry_now();
    app.heard.until_idle().await;
    let caught_up = *session.sync.subscribe_to_caught_up().borrow();
    session.account.own_profile.settled_for(caught_up).await;

    assert_eq!(profile_requests(&app.server), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_own_member_event_coming_in_fetches_the_profile_anew() {
    let app = App::start("own-profile-changed").await;
    let (alice, session) = alice_as(&app, "Alice").await;
    let attempts = session.account.own_profile.attempts();

    serve_profile(&app.server, "Alice B.");
    let joined = own_join("Alice B.", Some(AVATAR_URL));
    app.sync_rooms(json!({ "!renamed:localhost": room_with_timeline(vec![joined]) }))
        .await;
    session
        .account
        .own_profile
        .until_attempts(attempts + 1)
        .await;

    let card = alice.dir().card();
    assert_eq!(card.display_name.as_deref(), Some("Alice B."));
    assert!(!card.profile_stale);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_profiles_extension_telling_of_a_change_fetches_the_profile_anew() {
    let app = App::start("own-profile-extension").await;
    let (alice, session) = alice_as(&app, "Alice").await;
    let attempts = session.account.own_profile.attempts();

    serve_profile(&app.server, "Alice X");
    let update = json!({ "updated": { "displayname": "Alice X" } });
    let extensions = json!({ "org.matrix.msc4262.profiles": { "users": { ALICE: update } } });
    app.sync_response(json!({}), extensions).await;
    session
        .account
        .own_profile
        .until_attempts(attempts + 1)
        .await;

    assert_eq!(alice.dir().card().display_name.as_deref(), Some("Alice X"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_join_with_the_profile_the_card_holds_fetches_nothing() {
    let app = App::start("own-profile-same").await;
    let (_alice, session) = alice_as(&app, "Alice").await;
    let noted = session.account.own_profile.changes_noted();

    let joined = own_join("Alice", Some(AVATAR_URL));
    app.sync_rooms(json!({ "!joined:localhost": room_with_timeline(vec![joined]) }))
        .await;

    assert_eq!(session.account.own_profile.changes_noted(), noted);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_history_and_state_a_room_comes_with_fetch_nothing() {
    let app = App::start("own-profile-history").await;
    let (_alice, session) = alice_as(&app, "Alice").await;
    let noted = session.account.own_profile.changes_noted();

    let mut room = new_room(vec![member(ALICE, "join", Some("Long Ago"))], false);
    room["timeline"] = json!([own_join("Long Ago", None)]);
    let mut known = room_with_timeline(Vec::new());
    known["required_state"] = json!([own_join("Also Long Ago", None)]);
    app.sync_rooms(json!({ "!old:localhost": room, "!known:localhost": known }))
        .await;

    assert_eq!(session.account.own_profile.changes_noted(), noted);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_profile_change_coming_through_many_rooms_and_rounds_is_fetched_once() {
    let app = App::start("own-profile-once").await;
    let (alice, session) = alice_as(&app, "Alice").await;
    let own = &session.account.own_profile;
    let (noted, attempts) = (own.changes_noted(), own.attempts());
    let fetched = profile_requests(&app.server);
    serve_profile(&app.server, "Alice B.");
    let held = app.server.requests.hold(PROFILE);
    let joined = || room_with_timeline(vec![own_join("Alice B.", Some(AVATAR_URL))]);

    app.sync_rooms(json!({ "!a:localhost": joined(), "!b:localhost": joined() }))
        .await;
    held.until_arrived().await;
    app.sync_rooms(json!({ "!c:localhost": joined() })).await;
    held.release();
    own.until_attempts(attempts + 1).await;
    app.sync_rooms(json!({ "!d:localhost": joined() })).await;

    assert_eq!(own.changes_noted(), noted + 1);
    assert_eq!(profile_requests(&app.server), fetched + 1);
    assert_eq!(alice.dir().card().display_name.as_deref(), Some("Alice B."));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_late_answer_does_not_take_back_a_newer_profile() {
    let app = App::start("own-profile-late").await;
    let (alice, session) = alice_as(&app, "Alice").await;
    let attempts = session.account.own_profile.attempts();
    let held = HeldAnswers::default();
    let old = Route::ok(json!({ "displayname": "Alice", "avatar_url": AVATAR_URL }));
    app.server
        .state()
        .failures
        .push((PROFILE, old.held_by(&held)));
    let asked = tokio::spawn({
        let alice = alice.clone();
        async move { account_info(&alice).await }
    });
    held.until_arrived().await;

    serve_profile(&app.server, "Alice B.");
    let joined = own_join("Alice B.", Some(AVATAR_URL));
    app.sync_rooms(json!({ "!renamed:localhost": room_with_timeline(vec![joined]) }))
        .await;
    session
        .account
        .own_profile
        .until_attempts(attempts + 1)
        .await;
    assert_eq!(alice.dir().card().display_name.as_deref(), Some("Alice B."));
    held.release();

    let answered = asked.await.ok().flatten();
    assert_eq!(
        answered.map(|info| info.display_name).as_deref(),
        Some("Alice B.")
    );
    assert_eq!(alice.dir().card().display_name.as_deref(), Some("Alice B."));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_avatar_comes_to_the_switcher_under_a_new_path() {
    let app = App::start("own-profile-new-avatar").await;
    let (alice, session) = alice_as(&app, "Alice").await;
    let shown = || {
        let card = alice.dir().card();
        let file = alice.dir().kept_avatar(&card)?;
        let bytes = std::fs::read(&file).ok()?;
        Some((file, bytes))
    };
    let Some((first, _)) = shown() else {
        panic!("the first avatar is kept");
    };
    let attempts = session.account.own_profile.attempts();

    serve_profile_with_avatar(&app.server, "Alice", "alice-new-avatar", "new avatar");
    let joined = own_join("Alice", Some("mxc://localhost/alice-new-avatar"));
    app.sync_rooms(json!({ "!new-avatar:localhost": room_with_timeline(vec![joined]) }))
        .await;
    session
        .account
        .own_profile
        .until_attempts(attempts + 1)
        .await;

    let Some((second, bytes)) = shown() else {
        panic!("the new avatar is kept");
    };
    assert_eq!(bytes, b"new avatar");
    assert_ne!(first, second);
    assert!(!first.exists());
}

/// What lets an account behind the one in front leave.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_has_not_caught_up_while_its_profile_is_on_the_way() {
    let app = App::start("own-profile-caught-up").await;
    serve_profile(&app.server, "Alice");
    let held = app.server.requests.hold(PROFILE);
    let alice = app.login("alice").await;
    held.until_arrived().await;
    let session = session_of(&alice);
    let caught_up = || {
        let catch_up = session.crypto.catch_up();
        session.sync.until_caught_up(catch_up, &session.timelines)
    };
    caught_up().await;

    // Whatever else the runtime waits for, it waits for it as long as this.
    let runtime = MatrixRuntime::new(Arc::new(|_| {}));
    let left_early = tokio::select! {
        biased;
        () = runtime.caught_up(&alice) => true,
        () = caught_up() => false,
    };
    assert!(
        !left_early,
        "the account can leave while its profile is on the way"
    );

    held.release();
    runtime.caught_up(&alice).await;
    assert_eq!(alice.dir().card().display_name.as_deref(), Some("Alice"));
}

/// An attempt that ended before the latest sign of a change does not count
/// for it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_has_not_caught_up_while_the_profile_of_a_later_change_is_on_the_way() {
    let app = App::start("own-profile-later-change").await;
    let (alice, session) = alice_as(&app, "Alice").await;
    let own = &session.account.own_profile;
    let attempts = own.attempts();
    serve_profile(&app.server, "Alice B.");
    let held = app.server.requests.hold(PROFILE);

    let joined = own_join("Alice B.", Some(AVATAR_URL));
    app.sync_rooms(json!({ "!renamed:localhost": room_with_timeline(vec![joined]) }))
        .await;
    held.until_arrived().await;
    assert!(alice.dir().card().profile_stale);
    let settled_early = tokio::select! {
        biased;
        () = own.settled_for(1) => true,
        () = std::future::ready(()) => false,
    };
    assert!(
        !settled_early,
        "the attempt for the change is still on the way"
    );

    held.release();
    own.until_attempts(attempts + 1).await;
    own.settled_for(1).await;
    let card = alice.dir().card();
    assert_eq!(card.display_name.as_deref(), Some("Alice B."));
    assert!(!card.profile_stale);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sync_losing_the_server_ends_the_wait_for_the_avatar() {
    let app = App::start("own-profile-avatar-hangs").await;
    serve_profile(&app.server, "Alice");
    let held = app.server.requests.hold("/alice-avatar");
    let alice = app.login("alice").await;
    held.until_arrived().await;
    let session = session_of(&alice);

    let down = Route::with_status("502 Bad Gateway", json!({}));
    app.server.state().failures.push(("/sync", down));
    held.until_hung_up().await;
    session.account.own_profile.until_attempts(1).await;

    let card = alice.dir().card();
    assert_eq!(card.display_name.as_deref(), Some("Alice"));
    assert_eq!(alice.dir().kept_avatar(&card), None);
}
