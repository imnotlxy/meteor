//! A push in a process of its own that lacks a key: the app asks the backup
//! for it once it runs, even when its sync never brings the event.

use super::*;
use matrix_sdk_crypto::store::types::BackupDecryptionKey;
use ruma::events::room::member::MembershipState;
use std::fs;

const BACKUP_VERSION: &str = "/room_keys/version";
const ROOM_KEY: &str = "/room_keys/keys/";

fn backup_version(key: &BackupDecryptionKey) -> Route {
    Route::ok(json!({
        "algorithm": "m.megolm_backup.v1.curve25519-aes-sha2",
        "auth_data": { "public_key": key.megolm_v1_public_key().to_base64() },
        "count": 1,
        "etag": "1",
        "version": "1",
    }))
}

/// Signed in, with the backup of `key` open, and gone again.
async fn backing_up_and_gone(test: &str, key: &BackupDecryptionKey) -> Stopped {
    let app = App::start(test).await;
    let route = (BACKUP_VERSION.to_owned(), backup_version(key));
    app.server.state().outages.push(route);
    let account = app.login("alice").await;
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    session.sync.encryption_set_up_tried().await;
    let enabled = session
        .security
        .enable_backup_with_key(&key.to_base64())
        .await;
    assert!(matches!(enabled, Ok(true)), "{enabled:?}");
    drop(session);
    let dir = account.dir().clone();
    drop(account);
    let (server, app_dir) = app.stop().await;
    Stopped {
        server,
        dir: app_dir,
        account: dir,
    }
}

/// What Bob's device puts into the backup of `key` for `session_id`.
async fn backed_up(sender: &Sender, key: &BackupDecryptionKey, session_id: &str) -> Value {
    let public_key = key.megolm_v1_public_key();
    public_key.set_version("1".to_owned());
    let guard = match sender.device.driver.guard().await {
        Ok(guard) => guard,
        Err(error) => panic!("{error}"),
    };
    let enabled = guard.backup_machine().enable_backup_v1(public_key).await;
    assert!(enabled.is_ok(), "{enabled:?}");
    let backup = guard.backup_machine().backup().await;
    let Ok(Some((_, request))) = backup else {
        panic!("Bob has nothing to back up: {backup:?}");
    };
    let rooms = serde_json::to_value(&request.rooms);
    match rooms {
        Ok(rooms) => rooms[ROOM]["sessions"][session_id].clone(),
        Err(error) => panic!("{error}"),
    }
}

fn wanted_keys_of(account: &AccountDir) -> usize {
    match fs::read_dir(account.path().join("wanted-room-keys")) {
        Ok(listed) => listed.count(),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => 0,
        Err(error) => panic!("{error}"),
    }
}

/// Asked for in a request of its own, by the session's id in the path.
fn asked_for(server: &TestServer, session_id: &str) -> usize {
    server.requests.count(&session_id.replace('/', "%2F"))
}

/// A push lacking the key of a session Bob backed up, with the app gone.
struct Pushed {
    gone: Stopped,
    backed_up: Value,
    session_id: String,
}

async fn pushed_without_key(test: &str) -> Pushed {
    let key = BackupDecryptionKey::new();
    let gone = backing_up_and_gone(test, &key).await;
    let sender = Sender::of(&gone).await;
    sender.share_key_with_nobody().await;
    let event = sender.encrypted("unreadable").await;
    let Some(session_id) = event["content"]["session_id"].as_str().map(str::to_owned) else {
        panic!("no session id in {event}");
    };
    let response = push_response(encrypted_room(vec![event]));
    gone.server.state().push_room_responses.push_back(response);
    let data = gone.fetch().await;
    assert!(data.awaiting_key);
    assert_eq!(wanted_keys_of(&gone.account), 1);
    let backed_up = backed_up(&sender, &key, &session_id).await;
    Pushed {
        gone,
        backed_up,
        session_id,
    }
}

/// The app starting again, with a sync that begins past the pushed event.
async fn app_starts(gone: Stopped) -> App {
    let later = message("$later", BOB, "later");
    app_starts_syncing(gone, json!({ ROOM: encrypted_room(vec![later]) })).await
}

async fn app_starts_syncing(gone: Stopped, rooms: Value) -> App {
    gone.server
        .state()
        .room_responses
        .push_back(json!({ "rooms": rooms }));
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    App::on(gone.server, gone.dir, runtime, ender).await
}

fn session_of(app: &App) -> Arc<crate::runtime::Session> {
    match app.foreground().session() {
        Some(session) => session,
        None => panic!("the account has no session"),
    }
}

async fn until_none_wanted(account: &AccountDir) {
    while wanted_keys_of(account) > 0 {
        tokio::task::yield_now().await;
    }
}

async fn holds_key(app: &App, session_id: &str) -> bool {
    let held = session_of(app)
        .crypto
        .machine()
        .store()
        .get_inbound_group_session(&room_id(), session_id)
        .await;
    matches!(held, Ok(Some(_)))
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_app_asks_for_a_key_a_push_lacked_though_its_sync_starts_past_the_event() {
    let pushed = pushed_without_key("notify-wanted-key").await;
    let route = (ROOM_KEY.to_owned(), Route::ok(pushed.backed_up));
    pushed.gone.server.state().outages.push(route);
    let account = pushed.gone.account.clone();
    assert_eq!(asked_for(&pushed.gone.server, &pushed.session_id), 0);

    let app = app_starts(pushed.gone).await;

    until_none_wanted(&account).await;
    session_of(&app)
        .security
        .until_room_keys_settled(&room_id())
        .await;
    assert!(holds_key(&app, &pushed.session_id).await);
    assert_eq!(asked_for(&app.server, &pushed.session_id), 1);
    app.stop().await;
}

/// The backup answers again, and a sync says so.
fn back_up(server: &TestServer, backed_up: Value) {
    let mut state = server.state();
    state.outages.retain(|(path, _)| path != ROOM_KEY);
    state
        .outages
        .push((ROOM_KEY.to_owned(), Route::ok(backed_up)));
    state
        .room_responses
        .push_back(json!({ "rooms": { ROOM: encrypted_room(Vec::new()) } }));
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_key_the_backup_could_not_be_asked_for_stays_wanted() {
    let pushed = pushed_without_key("notify-wanted-key-failed").await;
    let failing = Route::with_status(
        "500 Internal Server Error",
        json!({ "errcode": "M_UNKNOWN", "error": "down" }),
    );
    let route = (ROOM_KEY.to_owned(), failing);
    pushed.gone.server.state().outages.push(route);
    let account = pushed.gone.account.clone();
    let app = app_starts(pushed.gone).await;
    while asked_for(&app.server, &pushed.session_id) == 0 {
        tokio::task::yield_now().await;
    }
    let session = session_of(&app);
    session.security.until_room_keys_settled(&room_id()).await;
    assert_eq!(wanted_keys_of(&account), 1);

    back_up(&app.server, pushed.backed_up);

    until_none_wanted(&account).await;
    assert!(holds_key(&app, &pushed.session_id).await);
    drop(session);
    app.stop().await;
}

/// A push lacking a key no backup has, with the app gone.
async fn pushed_without_backup(test: &str) -> (Stopped, Value) {
    let (gone, _) = device_up_and_gone(test).await;
    let sender = Sender::of(&gone).await;
    sender.share_key_with_nobody().await;
    let event = sender.encrypted("unreadable").await;
    let response = push_response(encrypted_room(vec![event.clone()]));
    gone.server.state().push_room_responses.push_back(response);
    let data = gone.fetch().await;
    assert!(data.awaiting_key);
    assert_eq!(wanted_keys_of(&gone.account), 1);
    (gone, event)
}

async fn membership_of(app: &App) -> Option<MembershipState> {
    match session_of(app).rooms.membership(room_id()).await {
        Ok(membership) => membership,
        Err(error) => panic!("{error}"),
    }
}

async fn stores_event(app: &App, event_id: &str) -> bool {
    let Ok(event_id) = ruma::OwnedEventId::try_from(event_id) else {
        panic!("{event_id} is no event id");
    };
    let stored = session_of(app)
        .store
        .read(move |tx| tx.event(&room_id(), &event_id))
        .await;
    matches!(stored, Ok(Some(_)))
}

/// Any sign of the server, which tells nothing of the room.
fn sync_goes_on(server: &TestServer) {
    server
        .state()
        .room_responses
        .push_back(json!({ "rooms": {} }));
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn without_a_backup_a_key_is_wanted_no_longer_than_until_the_app_stores_the_event() {
    let (gone, event) = pushed_without_backup("notify-wanted-key-stored").await;
    let account = gone.account.clone();

    let app = app_starts_syncing(gone, json!({ ROOM: encrypted_room(vec![event]) })).await;

    until_none_wanted(&account).await;
    assert!(stores_event(&app, EVENT).await);
    app.stop().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_key_of_a_room_left_since_is_wanted_no_longer() {
    let (gone, _) = pushed_without_backup("notify-wanted-key-left").await;
    let account = gone.account.clone();
    let app = app_starts(gone).await;
    while membership_of(&app).await != Some(MembershipState::Join) {
        tokio::task::yield_now().await;
    }
    assert!(!stores_event(&app, EVENT).await);
    assert_eq!(wanted_keys_of(&account), 1);

    let left = session_of(&app).rooms.mark_left(&room_id()).await;
    assert!(left.is_ok(), "{left:?}");
    sync_goes_on(&app.server);

    until_none_wanted(&account).await;
    app.stop().await;
}

async fn until_caught_up(app: &App, times: u64) {
    let mut caught_up = session_of(app).sync.subscribe_to_caught_up();
    let reached = caught_up.wait_for(|count| *count >= times).await.is_ok();
    assert!(reached);
}

/// Whether the app first looked at the entry before or after its sync first
/// caught up is up to the scheduler. The second time it catches up is past
/// that look either way.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_key_of_a_room_the_account_has_no_more_is_wanted_no_longer_once_sync_caught_up() {
    let (gone, _) = pushed_without_backup("notify-wanted-key-forgotten").await;
    let account = gone.account.clone();
    let app = app_starts_syncing(gone, json!({})).await;
    until_caught_up(&app, 1).await;

    let down = Route::with_status("502 Bad Gateway", json!({}));
    app.server.state().failures.push(("/sync", down));
    until_caught_up(&app, 2).await;

    until_none_wanted(&account).await;
    assert_eq!(membership_of(&app).await, None);
    app.stop().await;
}
