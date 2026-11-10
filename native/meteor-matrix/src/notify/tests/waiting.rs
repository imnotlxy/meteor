//! The second step of a push: the wait for its key, which only a decrypted
//! event, the end of the session or the platform ends.

use super::*;
use crate::crypto::{VerificationHold, pause};
use crate::notify::STANDALONE_TURNS;
use crate::testing::ScratchDir;
use meteor_sync::{
    PUSH_KEY_NEWS_CONNECTION, PUSH_KEYS_CONNECTION, PUSH_ROOM_CONNECTION, ROOMS_CONNECTION,
};
use tokio::task::JoinHandle;

fn until_decrypted(cancel: &CancellationToken) -> Resolving {
    Resolving {
        waits_for_key: true,
        cancel: cancel.clone(),
    }
}

/// A push of a message whose key is held back at the server, with an answer
/// for each look at the room.
async fn pushed_without_its_key(test: &str) -> (Stopped, OwnedDeviceId) {
    let (gone, device) = device_up_and_gone(test).await;
    let sender = Sender::of(&gone).await;
    gone.server.state().to_device_limit = Some(0);
    sender.share_key().await;
    let event = sender.encrypted("at last").await;
    let response = push_response(encrypted_room(vec![event]));
    for _ in 0..3 {
        let response = response.clone();
        gone.server.state().push_room_responses.push_back(response);
    }
    (gone, device)
}

fn start_waiting(gone: &Stopped, cancel: &CancellationToken) -> JoinHandle<PushNotificationData> {
    let (scope, resolving) = (gone.scope(), until_decrypted(cancel));
    tokio::spawn(async move { fetch(scope, ROOM, EVENT, resolving, &|_| None).await })
}

/// An app that synced its rooms before it went, which a push that keeps off
/// the server must not be mistaken for.
async fn synced_and_gone(test: &str) -> Stopped {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let dir = account.dir().clone();
    drop(account);
    while !app
        .server
        .state()
        .connections
        .iter()
        .any(|name| name == ROOMS_CONNECTION)
    {
        tokio::task::yield_now().await;
    }
    let (server, app_dir) = app.stop().await;
    Stopped {
        server,
        dir: app_dir,
        account: dir,
    }
}

fn push_syncs(server: &TestServer) -> Vec<String> {
    let pushes = [
        PUSH_KEYS_CONNECTION,
        PUSH_ROOM_CONNECTION,
        PUSH_KEY_NEWS_CONNECTION,
    ];
    let state = server.state();
    let connections = state.connections.iter();
    connections
        .filter(|name| pushes.contains(&name.as_str()))
        .cloned()
        .collect()
}

fn news_requests(server: &TestServer) -> usize {
    let state = server.state();
    let connections = state.connections.iter();
    connections
        .filter(|name| *name == PUSH_KEY_NEWS_CONNECTION)
        .count()
}

/// Ends early if the wait does, for the assertion after it to tell.
async fn until_asked_for_news(
    server: &TestServer,
    times: usize,
    fetching: &JoinHandle<PushNotificationData>,
) {
    while news_requests(server) < times && !fetching.is_finished() {
        tokio::task::yield_now().await;
    }
}

fn finished(fetched: Result<PushNotificationData, tokio::task::JoinError>) -> PushNotificationData {
    match fetched {
        Ok(data) => data,
        Err(error) => panic!("{error}"),
    }
}

fn assert_all_given_back(gone: &Stopped) {
    assert!(!gone.account.path().join(VIEW_DATABASE).exists());
}

#[tokio::test(flavor = "multi_thread")]
async fn the_first_step_ends_without_the_key_and_says_so() {
    let (gone, _) = pushed_without_its_key("notify-first-step").await;

    let data = gone.fetch().await;

    assert!(matches!(data.preview, Some(MessagePreviewData::Encrypted)));
    assert!(data.awaiting_key);
    assert_eq!(news_requests(&gone.server), 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_wait_outlasts_every_look_that_finds_nothing() {
    let (gone, _) = pushed_without_its_key("notify-wait-empty").await;
    let fetching = start_waiting(&gone, &CancellationToken::new());

    until_asked_for_news(&gone.server, 3, &fetching).await;
    assert!(!fetching.is_finished());
    gone.server.state().to_device_limit = None;

    let data = finished(fetching.await);
    assert_eq!(body_of(&data), Some("at last"));
    assert!(!data.awaiting_key);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_wait_outlasts_a_server_that_fails_for_a_while() {
    let (gone, _) = pushed_without_its_key("notify-wait-trouble").await;
    let fetching = start_waiting(&gone, &CancellationToken::new());
    until_asked_for_news(&gone.server, 1, &fetching).await;

    let trouble = Route::with_status("502 Bad Gateway", json!({}));
    let news = PUSH_KEY_NEWS_CONNECTION.to_owned();
    gone.server.state().outages.push((news, trouble));
    let before = gone.server.requests.count("/sync");
    while gone.server.requests.count("/sync") < before + 2 && !fetching.is_finished() {
        tokio::task::yield_now().await;
    }
    assert!(!fetching.is_finished());
    gone.server.state().outages.clear();
    gone.server.state().to_device_limit = None;

    assert_eq!(body_of(&finished(fetching.await)), Some("at last"));
}

#[tokio::test(flavor = "multi_thread")]
async fn the_end_of_the_session_ends_a_wait() {
    let (gone, _) = pushed_without_its_key("notify-wait-session").await;
    let fetching = start_waiting(&gone, &CancellationToken::new());
    until_asked_for_news(&gone.server, 1, &fetching).await;

    let refusal = Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "gone" }),
    );
    let news = PUSH_KEY_NEWS_CONNECTION.to_owned();
    gone.server.state().outages.push((news, refusal));

    let data = finished(fetching.await);
    assert!(matches!(data.preview, Some(MessagePreviewData::Encrypted)));
    assert!(data.awaiting_key);
    assert_all_given_back(&gone);
}

#[tokio::test(flavor = "multi_thread")]
async fn the_platform_ends_a_wait_and_gets_all_that_was_taken_back() {
    let (gone, device) = pushed_without_its_key("notify-wait-cancel").await;
    let cancel = CancellationToken::new();
    let fetching = start_waiting(&gone, &cancel);
    until_asked_for_news(&gone.server, 1, &fetching).await;

    cancel.cancel();

    let data = finished(fetching.await);
    assert!(matches!(data.preview, Some(MessagePreviewData::Encrypted)));
    assert!(data.awaiting_key);
    assert_all_given_back(&gone);
    let store = gone.account.store();
    let main = CryptoDriver::open(&store, owned_user(ALICE), device, Holder::MainApp).await;
    let main = main.unwrap_or_else(|error| panic!("{error}"));
    let lease = main.guard().await;
    assert!(lease.is_ok(), "{:?}", lease.err());
    drop(lease);
    main.close().await;
}

/// An app in the middle of a verification, which keeps the store between its
/// guards, and a message for the device on the server that only it can take
/// in.
async fn kept_by_the_app(
    gone: &Stopped,
    device: OwnedDeviceId,
) -> (CryptoDriver, VerificationHold) {
    let store = gone.account.store();
    let main = CryptoDriver::open(&store, owned_user(ALICE), device, Holder::MainApp).await;
    let main = main.unwrap_or_else(|error| panic!("{error}"));
    let guard = main.guard().await;
    let guard = guard.unwrap_or_else(|error| panic!("{error}"));
    let hold = main.keep_for_verification(&guard).await;
    let hold = hold.unwrap_or_else(|error| panic!("{error}"));
    drop(guard);
    gone.server.state().to_device_limit = None;
    (main, hold)
}

async fn until_kept_from_the_store(times: usize) {
    for _ in 0..times {
        let kept = pause::arm("notify.key_wait.kept_from_store");
        kept.until_arrived().await;
        kept.release();
    }
}

/// The server answers at once for as long as nobody takes the message in,
/// so asking it again would never rest.
#[tokio::test(flavor = "multi_thread")]
async fn a_wait_asks_the_server_once_for_what_the_app_keeps_it_from_taking_in() {
    let (gone, device) = pushed_without_its_key("notify-wait-kept").await;
    let (main, hold) = kept_by_the_app(&gone, device).await;
    let fetching = start_waiting(&gone, &CancellationToken::new());

    until_kept_from_the_store(4).await;

    assert!(!fetching.is_finished());
    assert_eq!(news_requests(&gone.server), 1);
    drop(hold);
    main.close().await;
    assert_eq!(body_of(&finished(fetching.await)), Some("at last"));
    assert_eq!(news_requests(&gone.server), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn the_platform_ends_a_wait_for_a_store_the_app_keeps() {
    let (gone, device) = pushed_without_its_key("notify-wait-kept-cancel").await;
    let (main, hold) = kept_by_the_app(&gone, device).await;
    let cancel = CancellationToken::new();
    let fetching = start_waiting(&gone, &cancel);
    until_kept_from_the_store(1).await;

    cancel.cancel();

    let data = finished(fetching.await);
    assert!(data.awaiting_key);
    assert_all_given_back(&gone);
    drop(hold);
    main.close().await;
}

/// Whoever takes the lease after the app has the app load its machine anew,
/// and whatever that machine was in the middle of is gone with it.
#[tokio::test(flavor = "multi_thread")]
async fn a_push_with_no_keys_waiting_leaves_the_lease_with_the_app() {
    let (gone, _) = pushed_without_its_key("notify-no-keys-no-lease").await;
    let of_the_app = lease_of(&gone);

    let data = gone.fetch().await;

    assert!(data.awaiting_key);
    assert_eq!(lease_of(&gone), of_the_app);
}

/// Who had the lease on the crypto store last, and the count of the times it
/// changed hands.
fn lease_of(gone: &Stopped) -> (String, u64) {
    let database = gone
        .account
        .store()
        .join(meteor_crypto_store::DATABASE_NAME);
    let lease = rusqlite::Connection::open(database).and_then(|connection| {
        connection.query_row(
            "SELECT holder, generation FROM lease_locks WHERE key = ?1",
            [meteor_crypto_store::LOCK_KEY],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
    });
    lease.unwrap_or_else(|error| panic!("{error}"))
}

#[tokio::test(flavor = "multi_thread")]
async fn a_second_step_does_not_count_the_push_again() {
    let (gone, _) = pushed_without_its_key("notify-wait-count").await;
    let first = gone.fetch().await;
    assert!(first.awaiting_key);
    assert_eq!(gone.account.card().unread.unread_count, 1);
    let response = gone.server.state().push_room_responses.front().cloned();
    if let Some(response) = response {
        gone.server.state().push_room_responses.push_back(response);
    }

    let fetching = start_waiting(&gone, &CancellationToken::new());
    gone.server.state().to_device_limit = None;

    assert_eq!(body_of(&finished(fetching.await)), Some("at last"));
    assert_eq!(gone.account.card().unread.unread_count, 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn the_platform_ends_the_wait_for_another_push_of_the_account() {
    let gone = synced_and_gone("notify-turn-cancel").await;
    let turns = STANDALONE_TURNS.of(gone.account.path());
    let turn = turns.lock().await;
    let waiting = pause::arm("notify.turn");
    let cancel = CancellationToken::new();
    let fetching = start_waiting(&gone, &cancel);
    waiting.until_arrived().await;
    waiting.release();

    cancel.cancel();

    assert_status(&finished(fetching.await), PushNotificationStatus::Failed);
    assert_eq!(push_syncs(&gone.server), Vec::<String>::new());
    drop(turn);
}

fn room_with_avatar(timeline: Vec<Value>) -> Value {
    let mut room = room_with(timeline);
    let avatar = state_event(
        "m.room.avatar",
        "",
        json!({ "url": "mxc://localhost/face" }),
    );
    let state = room["required_state"].as_array_mut();
    state
        .into_iter()
        .for_each(|state| state.push(avatar.clone()));
    room
}

#[tokio::test(flavor = "multi_thread")]
async fn the_platform_ending_a_download_leaves_the_notification_without_a_picture() {
    let gone = signed_in_and_gone("notify-avatar-cancel").await;
    let room = room_with_avatar(vec![message(EVENT, BOB, "look")]);
    let response = push_response(room);
    gone.server.state().push_room_responses.push_back(response);
    let downloading = gone.server.requests.hold("/thumbnail/");
    let cancel = CancellationToken::new();
    let resolving = Resolving {
        waits_for_key: false,
        cancel: cancel.clone(),
    };
    let scope = gone.scope();
    let fetching =
        tokio::spawn(async move { fetch(scope, ROOM, EVENT, resolving, &|_| None).await });
    downloading.until_arrived().await;

    cancel.cancel();

    let data = finished(fetching.await);
    assert_eq!(body_of(&data), Some("look"));
    assert!(data.room_avatar_path.is_none());
    downloading.release();
    assert_all_given_back(&gone);
}

/// The session's wait for a key that sync has not brought.
async fn session_waiting(
    test: &str,
    cancel: &CancellationToken,
) -> (App, Arc<Account>, JoinHandle<PushNotificationData>) {
    let (app, account) = app_in_room(test, Vec::new()).await;
    if let Some(session) = account.session() {
        session.sync.encryption_set_up_tried().await;
    }
    let sender = TestDevice::new(&app.server, BOB, "BOB").await;
    let sent = sender.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let sender = Sender { device: sender };
    app.server.state().to_device_limit = Some(0);
    sender.share_key().await;
    let event = sender.encrypted("never read").await;
    app.server.state().rooms_api = Some(Box::new(move |line, _| {
        line.contains("/event/").then(|| Route::ok(event.clone()))
    }));
    let waiting = pause::arm("notify.key_wait");
    let (running, scope) = (account.clone(), scope_of_app(&app, &account));
    let resolving = until_decrypted(cancel);
    let fetching = tokio::spawn(async move {
        fetch(scope, ROOM, EVENT, resolving, &|_| Some(running.clone())).await
    });
    waiting.until_arrived().await;
    waiting.release();
    (app, account, fetching)
}

#[tokio::test(flavor = "multi_thread")]
async fn the_platform_ends_a_wait_in_the_session() {
    let cancel = CancellationToken::new();
    let (app, account, fetching) = session_waiting("notify-session-cancel", &cancel).await;

    cancel.cancel();

    let data = finished(fetching.await);
    assert!(matches!(data.preview, Some(MessagePreviewData::Encrypted)));
    assert!(data.awaiting_key);
    drop(account);
    app.stop().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn the_end_of_the_session_ends_a_wait_in_it() {
    let cancel = CancellationToken::new();
    let (app, account, fetching) = session_waiting("notify-session-over", &cancel).await;

    account.tasks().token().cancel();

    let data = finished(fetching.await);
    assert!(data.awaiting_key);
    drop(account);
    let _: (TestServer, ScratchDir) = app.stop().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_wait_in_the_session_asks_the_shared_scheduler_for_the_key() {
    let cancel = CancellationToken::new();
    let asking = pause::arm("crypto.key_downloads.ask");
    let (app, account, fetching) = session_waiting("notify-session-ask", &cancel).await;

    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    asking.until_arrived().await;
    assert!(session.security.is_fetching_room_keys(&room_id()));
    asking.release();

    cancel.cancel();
    finished(fetching.await);
    drop(session);
    drop(account);
    app.stop().await;
}
