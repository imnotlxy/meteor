//! Shares judged by what reaches the server and what another device makes of
//! it, next to a running app and without one.

use super::{Progress, ShareRequest, SharedFile, Shares, account_dir, accounts, rooms};
use crate::{
    crypto::{
        Round, pause,
        test_server::{ALICE, BOB, RoomEvent, ShareList, TestDevice, TestServer},
    },
    runtime::{
        STATE_DATABASE,
        testing::{App, member, new_room, state_event},
    },
    send::{OutgoingMentions, OutgoingText, RoomMessages, SendOutcome, SendTarget},
    testing::ScratchDir,
};
use image::{ImageFormat, Rgb, RgbImage};
use matrix_sdk_crypto::{
    DecryptionSettings, TrustRequirement, types::events::room::encrypted::EncryptedEvent,
};
use meteor_dto::{ErrorCode, HubResult, ShareProgressData, ShareRoomsData, ShareRoomsState};
use meteor_net::testing::{HeldAnswers, Route};
use meteor_store::{ReadStore, StateRow, Store, SyncConnection};
use ruma::{events::StateEventType, room_id, serde::Raw};
use serde_json::{Value, json};
use std::{
    io::Cursor,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicBool, Ordering},
    },
};

/// The test's share process, which no other test shares.
fn shares() -> Arc<Shares> {
    crate::testing::scope::part()
}

async fn refresh_rooms(app_dir: &Path, account_id: &str) -> HubResult<ShareRoomsData> {
    shares().refresh_rooms(app_dir, account_id).await
}

async fn send(app_dir: &Path, request: ShareRequest, progress: Progress) -> HubResult<()> {
    shares().send(app_dir, request, progress).await
}

fn cancel(share_id: &str) {
    shares().cancel(share_id);
}

async fn close() {
    shares().close().await;
}

const ROOM: &str = "!room:localhost";
const SECRET: &[u8] = b"the minutes of the meeting, not for the server";

/// Alice's app with one room synced, Bob in it as far as the server goes.
struct Shared {
    app: App,
    account_id: String,
}

impl Shared {
    async fn into_room(name: &str, encrypted: bool) -> Self {
        Self::of(App::start(name).await, encrypted).await
    }

    async fn of(app: App, encrypted: bool) -> Self {
        let account = app.login("alice").await;
        let members = vec![
            member(ALICE, "join", None),
            member(BOB, "join", Some("Bob")),
        ];
        app.server.state().members.insert(ROOM.to_owned(), members);
        let synced = vec![member(ALICE, "join", None)];
        app.sync_rooms(json!({ ROOM: new_room(synced, encrypted) }))
            .await;
        if encrypted {
            let key = (
                ROOM.to_owned(),
                "m.room.encryption".to_owned(),
                String::new(),
            );
            let content = json!({ "algorithm": "m.megolm.v1.aes-sha2" });
            app.server.state().room_state.insert(key, content);
        }
        Self {
            account_id: account.id().as_str().to_owned(),
            app,
        }
    }

    fn app_dir(&self) -> PathBuf {
        self.app.dir.to_path_buf()
    }

    fn file(&self, name: &str, mime_type: &str, bytes: &[u8]) -> SharedFile {
        let path = self.app.dir.join(format!("incoming-{name}"));
        assert!(std::fs::write(&path, bytes).is_ok());
        SharedFile {
            path,
            file_name: name.to_owned(),
            mime_type: mime_type.to_owned(),
            width: 2,
            height: 2,
            duration_millis: None,
            is_animated: false,
            thumbnail: None,
        }
    }

    /// A picture as the platform hands it over, with a small copy of it.
    fn picture(&self, name: &str, mime_type: &str, bytes: &[u8]) -> SharedFile {
        let small = self.app.dir.join(format!("incoming-small-{name}"));
        assert!(std::fs::write(&small, png()).is_ok());
        SharedFile {
            width: 4000,
            height: 3000,
            thumbnail: Some(crate::media::VideoThumbnailFile {
                path: small,
                mime_type: "image/png".to_owned(),
                width: 2,
                height: 2,
            }),
            ..self.file(name, mime_type, bytes)
        }
    }

    fn request(&self, share_id: &str, text: Option<&str>, files: Vec<SharedFile>) -> ShareRequest {
        ShareRequest {
            share_id: share_id.to_owned(),
            account_id: self.account_id.clone(),
            room_id: room_id!("!room:localhost").to_owned(),
            text: text.map(str::to_owned),
            files,
        }
    }

    async fn share(&self, request: ShareRequest) -> HubResult<()> {
        send(&self.app_dir(), request, unheard()).await
    }

    async fn bob(&self) -> TestDevice {
        let bob = TestDevice::new(&self.app.server, BOB, "BOB").await;
        let sent = bob.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
        bob
    }

    fn events(&self) -> Vec<RoomEvent> {
        events_of(&self.app.server)
    }
}

fn events_of(server: &TestServer) -> Vec<RoomEvent> {
    server.state().room_events.clone()
}

fn unheard() -> Progress {
    Arc::new(|_| {})
}

fn png() -> Vec<u8> {
    let picture = RgbImage::from_pixel(2, 2, Rgb([200, 30, 30]));
    let mut bytes = Cursor::new(Vec::new());
    assert!(picture.write_to(&mut bytes, ImageFormat::Png).is_ok());
    bytes.into_inner()
}

/// What `reader` reads of `event`, with all that was sent to it taken in.
async fn read_as(reader: &TestDevice, event: &RoomEvent) -> Value {
    match reader.e2ee_sync().await.round().await {
        Ok(Round::Applied(_)) => {}
        other => panic!("the round was not applied: {other:?}"),
    }
    assert_eq!(event.event_type, "m.room.encrypted");
    let raw = match Raw::new(&event.as_synced()) {
        Ok(raw) => raw.cast_unchecked::<EncryptedEvent>(),
        Err(error) => panic!("{error}"),
    };
    let settings = DecryptionSettings {
        sender_device_trust_requirement: TrustRequirement::Untrusted,
    };
    let machine = reader.driver.machine();
    let room = room_id!("!room:localhost");
    let decrypted = match machine.decrypt_room_event(&raw, room, &settings).await {
        Ok(decrypted) => decrypted,
        Err(error) => panic!("{error}"),
    };
    match decrypted.event.deserialize_as_unchecked() {
        Ok(event) => event,
        Err(error) => panic!("{error}"),
    }
}

/// Whether anything a share staged is still on disk.
fn staged(app_dir: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(app_dir.join("share_scratch")) else {
        return Vec::new();
    };
    entries
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.is_dir())
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_accounts_and_their_rooms_are_listed_without_the_app() {
    let shared = Shared::into_room("share-lists", false).await;
    let account_id = shared.account_id.clone();
    let (_server, dir) = shared.app.stop().await;

    let listed = accounts(&dir).await;
    let listed = match listed {
        Ok(listed) => listed.accounts,
        Err(error) => panic!("{error:?}"),
    };
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].id, account_id);
    assert_eq!(listed[0].user_id, ALICE);

    let (state, ids) = stored_rooms(&dir, &account_id).await;
    assert_eq!(state, ShareRoomsState::Stored);
    assert!(ids.contains(&ROOM.to_owned()), "{ids:?}");
}

fn ids_of(rooms: HubResult<ShareRoomsData>) -> (ShareRoomsState, Vec<String>) {
    match rooms {
        Ok(rooms) => {
            let mut ids: Vec<_> = rooms.rooms.into_iter().map(|room| room.id).collect();
            ids.sort();
            (rooms.state, ids)
        }
        Err(error) => panic!("{error:?}"),
    }
}

/// What the sheet shows before it asked the server.
async fn stored_rooms(dir: &Path, account_id: &str) -> (ShareRoomsState, Vec<String>) {
    ids_of(rooms(dir, account_id).await)
}

/// The rooms after the sheet asked the server for them.
async fn refreshed_rooms(dir: &Path, account_id: &str) -> Vec<String> {
    let (state, ids) = ids_of(refresh_rooms(dir, account_id).await);
    assert_eq!(state, ShareRoomsState::Stored);
    ids
}

fn listed(id: &str) -> (String, Value) {
    let room = new_room(vec![member(ALICE, "join", None)], false);
    (id.to_owned(), room)
}

fn numbered_rooms(count: usize) -> Vec<(String, Value)> {
    (0..count)
        .map(|number| listed(&format!("!r{number:04}:localhost")))
        .collect()
}

fn sorted(mut ids: Vec<String>) -> Vec<String> {
    ids.sort();
    ids
}

/// An account that signed in and whose app never synced a room: it stopped
/// before, or never had the account in front.
struct NeverSynced {
    server: TestServer,
    dir: ScratchDir,
    account_id: String,
    native: PathBuf,
}

impl NeverSynced {
    async fn new(name: &str) -> Self {
        Self::after(Shared::into_room(name, false).await).await
    }

    async fn after(shared: Shared) -> Self {
        let account_id = shared.account_id.clone();
        let (server, dir) = shared.app.stop().await;
        let native = match account_dir(&dir, &account_id).await {
            Ok((_held, account)) => account.native(),
            Err(error) => panic!("{error:?}"),
        };
        for suffix in ["", "-wal", "-shm"] {
            let file = native.join(format!("{STATE_DATABASE}{suffix}"));
            let _ = std::fs::remove_file(file);
        }
        assert!(!native.join(STATE_DATABASE).exists());
        Self {
            server,
            dir,
            account_id,
            native,
        }
    }

    fn list(&self, rooms: Vec<(String, Value)>) {
        self.server.state().share_list = Some(ShareList::of(rooms));
    }

    async fn stored(&self) -> (ShareRoomsState, Vec<String>) {
        stored_rooms(&self.dir, &self.account_id).await
    }

    async fn refresh(&self) -> HubResult<Vec<String>> {
        let refreshed = refresh_rooms(&self.dir, &self.account_id).await;
        refreshed.map(|rooms| ids_of(Ok(rooms)).1)
    }

    async fn refreshed(&self) -> Vec<String> {
        refreshed_rooms(&self.dir, &self.account_id).await
    }

    /// Every room the server sent, as often as it sent it.
    fn deliveries(&self) -> Vec<String> {
        let state = self.server.state();
        let Some(list) = &state.share_list else {
            panic!("no list was set");
        };
        sorted(list.deliveries.iter().map(|(id, _)| id.clone()).collect())
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_the_app_never_synced_gets_its_rooms_from_the_server() {
    let account = NeverSynced::new("share-never-synced").await;
    account.list(vec![listed(ROOM), listed("!other:localhost")]);

    let before = account.stored().await;
    assert_eq!(before, (ShareRoomsState::NotFetched, Vec::new()));

    let fetched = account.refreshed().await;
    assert_eq!(fetched, ["!other:localhost", ROOM]);
    let after = account.stored().await;
    assert_eq!(after, (ShareRoomsState::Stored, fetched));
    assert!(!account.native.join(STATE_DATABASE).exists());
    close().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_without_any_room_shows_none_once_the_server_said_so() {
    let account = NeverSynced::new("share-no-rooms").await;
    account.list(Vec::new());

    assert_eq!(account.stored().await.0, ShareRoomsState::NotFetched);
    assert!(account.refreshed().await.is_empty());
    assert_eq!(
        account.stored().await,
        (ShareRoomsState::Stored, Vec::new())
    );
    close().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_never_synced_account_sends_nothing_readable_into_an_encrypted_room() {
    let shared = Shared::into_room("share-cold-encrypted", true).await;
    let bob = shared.bob().await;
    let request = shared.request("cold", Some("for your eyes"), Vec::new());
    let account = NeverSynced::after(shared).await;
    // The list tells nothing of encryption, as a server's doesn't for a room
    // whose state it holds back.
    account.list(vec![listed(ROOM)]);
    assert_eq!(account.refreshed().await, [ROOM]);

    let sent = send(&account.dir, request, unheard()).await;
    close().await;

    assert!(sent.is_ok(), "{sent:?}");
    let events = events_of(&account.server);
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].event_type, "m.room.encrypted");
    assert!(!events[0].content.to_string().contains("for your eyes"));
    let read = read_as(&bob, &events[0]).await;
    assert_eq!(read["content"]["body"], "for your eyes");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_no_store_has_is_not_sent_to() {
    let shared = Shared::into_room("share-unknown-room", false).await;
    let request = shared.request("unknown", Some("hello"), Vec::new());
    let account = NeverSynced::after(shared).await;
    account.list(vec![listed("!other:localhost")]);
    assert_eq!(account.refreshed().await, ["!other:localhost"]);

    let sent = send(&account.dir, request, unheard()).await;
    close().await;

    assert!(
        matches!(&sent, Err(error) if error.code == ErrorCode::NotFound),
        "{sent:?}"
    );
    assert!(events_of(&account.server).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_rooms_the_app_stored_show_until_the_server_tells_of_one_joined_elsewhere() {
    let shared = Shared::into_room("share-joined-elsewhere", false).await;
    let account_id = shared.account_id.clone();
    let (server, dir) = shared.app.stop().await;
    server.state().share_list = Some(ShareList::of([listed(ROOM), listed("!new:localhost")]));

    let (state, of_app) = stored_rooms(&dir, &account_id).await;
    assert_eq!(state, ShareRoomsState::Stored);
    assert!(of_app.contains(&ROOM.to_owned()), "{of_app:?}");
    assert!(!of_app.contains(&"!new:localhost".to_owned()), "{of_app:?}");

    let fetched = refreshed_rooms(&dir, &account_id).await;
    assert_eq!(fetched, ["!new:localhost", ROOM]);
    let (state, stored) = stored_rooms(&dir, &account_id).await;
    assert_eq!((state, stored), (ShareRoomsState::Stored, fetched));
    close().await;
}

fn out_of_reach() -> Route {
    Route::with_status(
        "502 Bad Gateway",
        json!({ "errcode": "M_UNKNOWN", "error": "no server behind the proxy" }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn without_the_server_the_rooms_stored_stay_as_they_are() {
    let account = NeverSynced::new("share-offline").await;
    account.list(vec![listed(ROOM), listed("!other:localhost")]);
    let fetched = account.refreshed().await;
    let outage = ("/sync".to_owned(), out_of_reach());
    account.server.state().outages.push(outage);

    let refreshed = account.refresh().await;

    assert!(refreshed.is_err(), "{refreshed:?}");
    assert_eq!(account.stored().await, (ShareRoomsState::Stored, fetched));
    close().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_list_cut_short_is_not_shown_and_goes_on_from_where_it_stopped() {
    let account = NeverSynced::new("share-cut-short").await;
    account.list(numbered_rooms(150));
    // The first request carries no position, each one after it does.
    account
        .server
        .state()
        .failures
        .push(("pos=", out_of_reach()));

    let cut_short = account.refresh().await;

    assert!(cut_short.is_err(), "{cut_short:?}");
    assert_eq!(account.deliveries().len(), 20);
    let shown = account.stored().await;
    assert_eq!(shown, (ShareRoomsState::NotFetched, Vec::new()));

    let fetched = account.refreshed().await;

    let all: Vec<_> = numbered_rooms(150).into_iter().map(|(id, _)| id).collect();
    assert_eq!(fetched, all);
    assert_eq!(account.deliveries(), all);
    close().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_list_is_not_shown_before_the_server_told_which_rooms_are_joined() {
    let account = NeverSynced::new("share-unchecked").await;
    account.list(vec![listed(ROOM)]);
    account
        .server
        .state()
        .failures
        .push(("/joined_rooms", out_of_reach()));

    let unchecked = account.refresh().await;

    assert!(
        matches!(&unchecked, Err(error) if error.code == ErrorCode::Network),
        "{unchecked:?}"
    );
    assert_eq!(account.stored().await.0, ShareRoomsState::NotFetched);
    assert_eq!(account.refreshed().await, [ROOM]);
    close().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn two_sheets_asking_at_once_get_every_room_once_between_them() {
    let account = NeverSynced::new("share-two-sheets").await;
    account.list(numbered_rooms(150));

    let (one, other) = tokio::join!(account.refresh(), account.refresh());

    let all: Vec<_> = numbered_rooms(150).into_iter().map(|(id, _)| id).collect();
    assert_eq!(one.ok(), Some(all.clone()));
    assert_eq!(other.ok(), Some(all.clone()));
    assert_eq!(account.deliveries(), all);
    close().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_sheet_asks_nothing_while_another_process_has_the_turn() {
    let account = NeverSynced::new("share-waits-for-turn").await;
    account.list(numbered_rooms(30));
    assert!(std::fs::create_dir_all(&account.native).is_ok());
    let lock = std::fs::File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(account.native.join("share-rooms.lock"));
    let other_process = match lock {
        Ok(lock) => lock,
        Err(error) => panic!("{error}"),
    };
    assert!(other_process.lock().is_ok());
    let waiting = pause::arm("share.list.turn.taken");
    let (dir, account_id) = (account.dir.to_path_buf(), account.account_id.clone());
    let refreshing = tokio::spawn(async move { refresh_rooms(&dir, &account_id).await });

    waiting.until_arrived().await;
    waiting.release();
    assert!(account.deliveries().is_empty());
    assert!(other_process.unlock().is_ok());

    let fetched = match refreshing.await {
        Ok(fetched) => ids_of(fetched).1,
        Err(error) => panic!("{error}"),
    };
    assert_eq!(fetched.len(), 30);
    assert_eq!(account.deliveries(), fetched);
    close().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_position_the_server_forgot_starts_the_list_over() {
    let account = NeverSynced::new("share-forgotten-position").await;
    account.list(numbered_rooms(30));
    assert_eq!(account.refreshed().await.len(), 30);
    {
        let mut state = account.server.state();
        state.forget_positions();
        if let Some(list) = &mut state.share_list {
            list.rooms.insert(0, {
                let (id, room) = listed("!new:localhost");
                (id, 1, room)
            });
        }
    }

    let fetched = account.refreshed().await;

    assert_eq!(fetched.len(), 31);
    assert!(fetched.contains(&"!new:localhost".to_owned()));
    close().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_left_on_another_device_is_no_longer_offered() {
    let account = NeverSynced::new("share-left-elsewhere").await;
    account.list(vec![listed(ROOM), listed("!left:localhost")]);
    assert_eq!(account.refreshed().await, ["!left:localhost", ROOM]);
    if let Some(list) = &mut account.server.state().share_list {
        list.rooms.retain(|(id, ..)| id != "!left:localhost");
    }

    assert_eq!(account.refreshed().await, [ROOM]);
    assert_eq!(account.stored().await.1, [ROOM]);
    close().await;
}

/// The rooms in the app's own store, and where its rooms connection is.
async fn app_store(native: &Path) -> (Vec<String>, Option<String>) {
    let reader = match ReadStore::open(native.join(STATE_DATABASE)).await {
        Ok(reader) => reader,
        Err(error) => panic!("{error}"),
    };
    let read = reader
        .read(|tx| {
            let rooms = tx.rooms()?.into_iter().map(|room| room.room_id.to_string());
            Ok((rooms.collect(), tx.sync_pos(SyncConnection::Rooms)?))
        })
        .await;
    match read {
        Ok((rooms, pos)) => (sorted(rooms), pos),
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sheet_next_to_the_running_app_leaves_its_rooms_and_its_sync_alone() {
    let shared = Shared::into_room("share-list-beside-app", false).await;
    let dir = shared.app_dir();
    let native = match account_dir(&dir, &shared.account_id).await {
        Ok((_held, account)) => account.native(),
        Err(error) => panic!("{error:?}"),
    };
    let (of_app, _) = app_store(&native).await;
    let mut on_server: Vec<_> = of_app.iter().map(|id| listed(id)).collect();
    on_server.push(listed("!new:localhost"));
    shared.app.server.state().share_list = Some(ShareList::of(on_server));

    let fetched = refreshed_rooms(&dir, &shared.account_id).await;

    assert!(
        fetched.contains(&"!new:localhost".to_owned()),
        "{fetched:?}"
    );
    assert_eq!(app_store(&native).await.0, of_app);
    let later = json!({ "!later:localhost": new_room(vec![member(ALICE, "join", None)], false) });
    shared.app.sync_rooms(later).await;
    let (of_app_later, _) = app_store(&native).await;
    assert!(of_app_later.contains(&"!later:localhost".to_owned()));
    assert!(!of_app_later.contains(&"!new:localhost".to_owned()));
    let (_, of_sheet) = stored_rooms(&dir, &shared.account_id).await;
    assert_eq!(of_sheet, fetched);
    close().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_list_stored_by_a_prerelease_build_starts_over() {
    let account = NeverSynced::new("share-prerelease-list").await;
    account.list(vec![listed(ROOM)]);
    assert_eq!(account.refreshed().await, [ROOM]);
    let list = account.native.join("share-rooms.sqlite3");
    let aged = rusqlite::Connection::open(&list)
        .and_then(|connection| connection.pragma_update(None, "user_version", 12));
    assert!(aged.is_ok(), "{aged:?}");

    assert_eq!(account.refreshed().await, [ROOM]);
    close().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_store_of_an_older_app_is_left_for_the_app_to_upgrade() {
    let shared = Shared::into_room("share-older-schema", false).await;
    let request = shared.request("older", Some("hello"), Vec::new());
    let account_id = shared.account_id.clone();
    let (server, dir) = shared.app.stop().await;
    let native = match account_dir(&dir, &account_id).await {
        Ok((_held, account)) => account.native(),
        Err(error) => panic!("{error:?}"),
    };
    let database = native.join(STATE_DATABASE);
    let version = |database: &Path| -> rusqlite::Result<u32> {
        rusqlite::Connection::open(database)?
            .pragma_query_value(None, "user_version", |row| row.get(0))
    };
    let aged = rusqlite::Connection::open(&database)
        .and_then(|connection| connection.pragma_update(None, "user_version", 1));
    assert!(aged.is_ok(), "{aged:?}");
    server.state().share_list = Some(ShareList::of([listed(ROOM)]));

    let before = stored_rooms(&dir, &account_id).await;
    assert_eq!(before, (ShareRoomsState::NotFetched, Vec::new()));
    assert_eq!(refreshed_rooms(&dir, &account_id).await, [ROOM]);
    let sent = send(&dir, request, unheard()).await;
    close().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(events_of(&server).len(), 1);
    assert!(matches!(version(&database), Ok(1)));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_nobody_is_signed_in_to_has_no_rooms_to_share_to() {
    let shared = Shared::into_room("share-signed-out", false).await;
    let dir = shared.app_dir();

    let rooms = rooms(&dir, "no-such-account").await;
    let refused = rooms.err().map(|error| error.code);
    assert_eq!(refused, Some(ErrorCode::NeedsSignIn));
    let request = ShareRequest {
        account_id: "no-such-account".to_owned(),
        ..shared.request("signed-out", Some("hello"), Vec::new())
    };
    let sent = shared.share(request).await;
    assert!(
        matches!(&sent, Err(error) if error.code == ErrorCode::NeedsSignIn),
        "{sent:?}"
    );
    assert!(shared.events().is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn text_reaches_a_room_without_encryption_as_it_is() {
    let shared = Shared::into_room("share-text", false).await;
    let dir = shared.app_dir();
    let account_id = shared.account_id.clone();
    let (server, _dir) = shared.app.stop().await;
    let request = ShareRequest {
        share_id: "text".to_owned(),
        account_id,
        room_id: room_id!("!room:localhost").to_owned(),
        text: Some("https://example.org/page".to_owned()),
        files: Vec::new(),
    };

    let sent = send(&dir, request, unheard()).await;
    close().await;

    assert!(sent.is_ok(), "{sent:?}");
    let events = events_of(&server);
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].event_type, "m.room.message");
    assert_eq!(events[0].content["msgtype"], "m.text");
    assert_eq!(events[0].content["body"], "https://example.org/page");
    assert_eq!(events[0].txn_id, "share-text-0");
    assert!(server.state().uploads.is_empty());
    assert!(staged(&dir).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_file_that_comes_alone_carries_the_text_as_its_caption() {
    let shared = Shared::into_room("share-caption", false).await;
    let picture = shared.picture("dot.png", "image/png", &png());

    let sent = shared
        .share(shared.request("caption", Some("look at this"), vec![picture]))
        .await;

    assert!(sent.is_ok(), "{sent:?}");
    let events = shared.events();
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].content["msgtype"], "m.image");
    assert_eq!(events[0].content["body"], "look at this");
    assert_eq!(events[0].content["filename"], "dot.png");
    assert_eq!(events[0].content["url"], "mxc://localhost/upload2");
    assert!(staged(&shared.app_dir()).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_picture_goes_as_the_platform_made_it_without_being_decoded() {
    let shared = Shared::into_room("share-picture", false).await;
    let nothing_to_decode = b"only the platform ever looked at these pixels";
    let picture = SharedFile {
        is_animated: true,
        ..shared.picture("photo.jpg", "image/jpeg", nothing_to_decode)
    };

    let sent = shared
        .share(shared.request("picture", None, vec![picture]))
        .await;

    assert!(sent.is_ok(), "{sent:?}");
    let events = shared.events();
    assert_eq!(events.len(), 1);
    let content = &events[0].content;
    assert_eq!(content["msgtype"], "m.image");
    assert_eq!(content["info"]["mimetype"], "image/jpeg");
    assert_eq!(content["info"]["size"], nothing_to_decode.len());
    assert_eq!(content["info"]["w"], 4000);
    assert_eq!(content["info"]["h"], 3000);
    assert_eq!(content["info"]["org.matrix.msc4230.is_animated"], true);
    assert!(content["info"]["xyz.amorgan.blurhash"].is_string());
    assert_eq!(content["info"]["thumbnail_info"]["w"], 2);
    assert_eq!(content["info"]["thumbnail_info"]["mimetype"], "image/png");
    let uploads = shared.app.server.state().uploads.clone();
    assert!(uploads.contains(&nothing_to_decode.to_vec()));
    assert!(uploads.contains(&png()));
    assert_eq!(uploads.len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_picture_the_platform_made_no_small_copy_of_goes_as_a_file() {
    let shared = Shared::into_room("share-unread-picture", false).await;
    let too_large_to_look_at = shared.file("poster.png", "image/png", &png());

    let sent = shared
        .share(shared.request("poster", None, vec![too_large_to_look_at]))
        .await;

    assert!(sent.is_ok(), "{sent:?}");
    let events = shared.events();
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].content["msgtype"], "m.file");
    assert_eq!(events[0].content["body"], "poster.png");
    assert_eq!(events[0].content["info"]["mimetype"], "image/png");
    assert!(events[0].content["info"].get("thumbnail_url").is_none());
    assert_eq!(shared.app.server.state().uploads, [png()]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_text_goes_ahead_of_several_files_which_keep_their_order() {
    let shared = Shared::into_room("share-several", false).await;
    let files = vec![
        shared.file("one.txt", "text/plain", b"one"),
        shared.picture("two.png", "image/png", &png()),
        shared.file("three.txt", "text/plain", b"three"),
    ];
    let heard = Arc::new(Mutex::new(Vec::<ShareProgressData>::new()));
    let hearing = heard.clone();
    let progress: Progress = Arc::new(move |progress| {
        let mut heard = hearing.lock().unwrap_or_else(PoisonError::into_inner);
        heard.push(progress);
    });

    let request = shared.request("several", Some("from the trip"), files);
    let sent = send(&shared.app_dir(), request, progress).await;

    assert!(sent.is_ok(), "{sent:?}");
    let events = shared.events();
    let kinds: Vec<_> = events
        .iter()
        .map(|event| event.content["msgtype"].as_str().unwrap_or_default())
        .collect();
    assert_eq!(kinds, ["m.text", "m.file", "m.image", "m.file"]);
    assert_eq!(events[0].content["body"], "from the trip");
    assert_eq!(events[1].content["body"], "one.txt");
    assert_eq!(events[3].content["body"], "three.txt");
    let heard = heard.lock().unwrap_or_else(PoisonError::into_inner);
    assert!(heard.iter().all(|progress| progress.messages == 4));
    assert!(heard.iter().all(|progress| progress.share_id == "several"));
    let counted: Vec<_> = heard.iter().map(|progress| progress.sent).collect();
    assert!(counted.is_sorted(), "{counted:?}");
    assert_eq!(counted.last(), Some(&4));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_room_gets_nothing_the_server_can_read() {
    let shared = Shared::into_room("share-encrypted", true).await;
    let bob = shared.bob().await;
    let minutes = shared.file("minutes.txt", "text/plain", SECRET);
    let request = shared.request("encrypted", Some("for your eyes"), vec![minutes]);
    let (server, dir) = shared.app.stop().await;

    let sent = send(&dir, request, unheard()).await;
    close().await;

    assert!(sent.is_ok(), "{sent:?}");
    let events = events_of(&server);
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].event_type, "m.room.encrypted");
    assert!(!events[0].content.to_string().contains("for your eyes"));
    let uploads = server.state().uploads.clone();
    assert_eq!(uploads.len(), 1);
    assert!(!uploads[0].windows(SECRET.len()).any(|part| part == SECRET));
    let read = read_as(&bob, &events[0]).await;
    assert_eq!(read["content"]["msgtype"], "m.file");
    assert_eq!(read["content"]["body"], "for your eyes");
    assert_eq!(read["content"]["filename"], "minutes.txt");
    assert!(read["content"]["file"]["key"].is_object());
    assert!(read["content"].get("url").is_none());
    assert!(staged(&dir).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_the_app_knows_as_encrypted_gets_nothing_in_the_clear() {
    let shared = Shared::into_room("share-downgrade", true).await;
    shared.app.server.state().room_state.clear();
    let notes = shared.file("notes.txt", "text/plain", SECRET);

    let sent = shared
        .share(shared.request("downgrade", Some("hello"), vec![notes]))
        .await;

    assert!(sent.is_err(), "{sent:?}");
    assert!(shared.events().is_empty());
    let uploads = shared.app.server.state().uploads.clone();
    assert!(
        uploads
            .iter()
            .all(|upload| !upload.windows(SECRET.len()).any(|part| part == SECRET))
    );
    assert!(staged(&shared.app_dir()).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_app_goes_on_sending_after_a_share_next_to_it() {
    let shared = Shared::into_room("share-beside-app", true).await;
    let bob = shared.bob().await;
    let Some(session) = shared.app.foreground().session() else {
        panic!("the account has no session");
    };
    let messages = RoomMessages::new(session);
    let target = SendTarget::room(room_id!("!room:localhost").to_owned());
    let text = |body: &str| OutgoingText {
        body: body.to_owned(),
        formatted_body: None,
        mentions: OutgoingMentions::default(),
        is_emote: false,
    };

    let before = messages
        .send_text_and_wait(&target, text("from the app"), None)
        .await;
    assert!(matches!(before, Ok(SendOutcome::Sent(_))), "{before:?}");
    // A server keeps a long poll back for as long as it has nothing, and the
    // app's lease lapses meanwhile. The test server answers at once.
    let long_polls = HeldAnswers::default();
    shared.app.server.state().e2ee_long_polls = Some(long_polls.clone());
    let sent = shared
        .share(shared.request("beside", Some("from the sheet"), Vec::new()))
        .await;
    assert!(sent.is_ok(), "{sent:?}");
    let after = messages
        .send_text_and_wait(&target, text("from the app again"), None)
        .await;
    assert!(matches!(after, Ok(SendOutcome::Sent(_))), "{after:?}");

    shared.app.server.state().e2ee_long_polls = None;
    long_polls.release();
    let events = shared.events();
    assert_eq!(events.len(), 3);
    let mut bodies = Vec::new();
    for event in &events {
        let read = read_as(&bob, event).await;
        bodies.push(
            read["content"]["body"]
                .as_str()
                .unwrap_or_default()
                .to_owned(),
        );
    }
    assert_eq!(
        bodies,
        ["from the app", "from the sheet", "from the app again"]
    );
    close().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn trying_again_after_a_failure_sends_only_what_is_missing() {
    let shared = Shared::into_room("share-retry", false).await;
    let files = || {
        vec![
            shared.file("one.txt", "text/plain", b"one"),
            shared.file("two.txt", "text/plain", b"two"),
        ]
    };
    shared
        .app
        .server
        .state()
        .outages
        .push(("share-retry-1".to_owned(), Route::hang_up()));

    let first = shared.share(shared.request("retry", None, files())).await;

    assert!(
        matches!(&first, Err(error) if error.code == ErrorCode::Network),
        "{first:?}"
    );
    assert_eq!(shared.events().len(), 1);
    assert!(staged(&shared.app_dir()).is_empty());

    shared.app.server.state().outages.clear();
    let second = shared.share(shared.request("retry", None, files())).await;

    assert!(second.is_ok(), "{second:?}");
    let events = shared.events();
    let bodies: Vec<_> = events
        .iter()
        .map(|event| event.content["body"].as_str().unwrap_or_default())
        .collect();
    assert_eq!(bodies, ["one.txt", "two.txt"]);
    assert_eq!(shared.app.server.state().uploads.len(), 3);
    assert_eq!(shared.app.server.requests.count("/send/m.room.message"), 3);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_cancelled_share_sends_nothing_more_and_leaves_nothing_staged() {
    let app = App::start("share-cancel").await;
    let held = HeldAnswers::default();
    let answer = Route::ok(json!({ "content_uri": "mxc://localhost/held" })).held_by(&held);
    // Waits from before the app signs in, so that all the keys it uploads,
    // some of them while the share is under way, come by it: it is for the
    // file alone.
    let uploads = ("/media/v3/upload", answer);
    app.server.state().failures.push(uploads);
    let shared = Shared::of(app, false).await;
    let request = shared.request(
        "cancel",
        None,
        vec![shared.file("big.bin", "application/octet-stream", &[7; 4096])],
    );
    let dir = shared.app_dir();
    let sending = tokio::spawn(async move { send(&dir, request, unheard()).await });
    held.until_arrived().await;
    assert_eq!(staged(&shared.app_dir()).len(), 1);

    cancel("cancel");
    let sent = match sending.await {
        Ok(sent) => sent,
        Err(error) => panic!("{error}"),
    };
    held.release();

    assert!(
        matches!(&sent, Err(error) if error.code == ErrorCode::Cancelled),
        "{sent:?}"
    );
    assert!(shared.events().is_empty());
    assert!(staged(&shared.app_dir()).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_a_killed_share_left_is_removed_by_the_next_one() {
    let shared = Shared::into_room("share-leftovers", false).await;
    let left = shared.app_dir().join("share_scratch").join("1-0");
    assert!(std::fs::create_dir_all(left.join("media")).is_ok());
    assert!(std::fs::write(left.join("owner.lock"), b"").is_ok());
    assert!(std::fs::write(left.join("media").join("half"), b"half a file").is_ok());

    let sent = shared
        .share(shared.request("after", Some("hello"), Vec::new()))
        .await;

    assert!(sent.is_ok(), "{sent:?}");
    assert!(!left.exists());
}

fn has_in_the_clear(uploads: &[Vec<u8>], secret: &[u8]) -> bool {
    uploads
        .iter()
        .any(|upload| upload.windows(secret.len()).any(|part| part == secret))
}

fn encryption() -> Value {
    json!({ "algorithm": "m.megolm.v1.aes-sha2" })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_that_turns_encrypted_after_the_upload_gets_the_file_encrypted() {
    let shared = Shared::into_room("share-turns-encrypted", false).await;
    let bob = shared.bob().await;
    let minutes = shared.file("minutes.txt", "text/plain", SECRET);
    let request = shared.request("turns", None, vec![minutes]);
    let (server, dir) = shared.app.stop().await;
    let uploaded = pause::arm("share.uploaded");
    let app_dir = dir.to_path_buf();
    let sending = tokio::spawn(async move { send(&app_dir, request, unheard()).await });
    uploaded.until_arrived().await;
    assert_eq!(server.state().uploads.len(), 1);
    assert!(events_of(&server).is_empty());

    let key = (
        ROOM.to_owned(),
        "m.room.encryption".to_owned(),
        String::new(),
    );
    server.state().room_state.insert(key, encryption());
    uploaded.release();
    let sent = match sending.await {
        Ok(sent) => sent,
        Err(error) => panic!("{error}"),
    };
    close().await;

    assert!(sent.is_ok(), "{sent:?}");
    let events = events_of(&server);
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].txn_id, "share-turns-0");
    let uploads = server.state().uploads.clone();
    assert_eq!(uploads.len(), 2);
    assert!(!has_in_the_clear(&uploads[1..], SECRET));
    let read = read_as(&bob, &events[0]).await;
    assert_eq!(read["content"]["body"], "minutes.txt");
    assert_eq!(read["content"]["file"]["url"], "mxc://localhost/upload2");
    assert!(read["content"]["file"]["key"].is_object());
    assert!(read["content"].get("url").is_none());
    assert!(staged(&dir).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn encryption_the_app_turned_on_itself_counts_before_a_sync_tells_of_it() {
    let shared = Shared::into_room("share-enabled-here", false).await;
    let notes = shared.file("notes.txt", "text/plain", SECRET);
    let request = shared.request("enabled-here", None, vec![notes]);
    let account_id = shared.account_id.clone();
    let (server, dir) = shared.app.stop().await;
    let event = state_event("m.room.encryption", "", encryption());
    let (Ok(event_id), Ok(raw)) = (
        serde_json::from_value(event["event_id"].clone()),
        Raw::new(&event),
    ) else {
        panic!("{event}");
    };
    let row = StateRow {
        room_id: room_id!("!room:localhost").to_owned(),
        event_type: StateEventType::RoomEncryption,
        state_key: String::new(),
        event_id,
        raw: raw.cast_unchecked(),
    };
    let account = match account_dir(&dir, &account_id).await {
        Ok((_held, account)) => account,
        Err(error) => panic!("{error:?}"),
    };
    let store = match Store::open(&account.native().join(STATE_DATABASE)).await {
        Ok(store) => store,
        Err(error) => panic!("{error}"),
    };
    let stored = store
        .write_durable(move |tx| tx.put_state_event(&row))
        .await;
    assert!(stored.is_ok(), "{stored:?}");
    assert!(store.close().await.is_ok());

    let sent = send(&dir, request, unheard()).await;
    close().await;

    assert!(sent.is_err(), "{sent:?}");
    assert!(events_of(&server).is_empty());
    assert!(!has_in_the_clear(&server.state().uploads, SECRET));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_the_server_took_without_saying_so_is_not_sent_twice() {
    let shared = Shared::into_room("share-answer-lost", false).await;
    let files = || {
        vec![
            shared.file("one.txt", "text/plain", b"one"),
            shared.file("two.txt", "text/plain", b"two"),
        ]
    };
    shared.app.server.state().answers_cut = 1;

    let first = shared.share(shared.request("lost", None, files())).await;

    assert!(
        matches!(&first, Err(error) if error.code == ErrorCode::Network),
        "{first:?}"
    );
    assert_eq!(shared.events().len(), 1);

    let second = shared.share(shared.request("lost", None, files())).await;

    assert!(second.is_ok(), "{second:?}");
    let events = shared.events();
    let bodies: Vec<_> = events
        .iter()
        .map(|event| event.content["body"].as_str().unwrap_or_default())
        .collect();
    assert_eq!(bodies, ["one.txt", "two.txt"]);
    let transactions: Vec<_> = events.iter().map(|event| event.txn_id.as_str()).collect();
    assert_eq!(transactions, ["share-lost-0", "share-lost-1"]);
    assert_eq!(shared.app.server.requests.count("/send/m.room.message"), 3);
    assert_eq!(shared.app.server.state().uploads.len(), 3);
}

fn oauth_metadata(base: &str) -> Value {
    json!({
        "issuer": format!("{base}/"),
        "authorization_endpoint": format!("{base}/authorize"),
        "token_endpoint": format!("{base}/oauth2/token"),
        "revocation_endpoint": format!("{base}/oauth2/revoke"),
        "registration_endpoint": format!("{base}/oauth2/registration"),
        "response_types_supported": ["code"],
        "response_modes_supported": ["query", "fragment"],
        "grant_types_supported": ["authorization_code", "refresh_token"],
        "code_challenge_methods_supported": ["S256"],
    })
}

/// Turns the stored session into one that refreshes its tokens, and returns
/// the access token it has.
fn sign_in_with_oauth(session_file: &Path) -> String {
    let read = std::fs::read(session_file).map(|bytes| serde_json::from_slice::<Value>(&bytes));
    let Ok(Ok(mut session)) = read else {
        panic!("no session at {}", session_file.display());
    };
    let mut user_session = session["session"]["Matrix"].take();
    let access_token = user_session["access_token"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    user_session["refresh_token"] = json!("the first one");
    session["session"] = json!({
        "OAuth": { "client_id": "client", "user_session": user_session },
    });
    assert!(std::fs::write(session_file, session.to_string()).is_ok());
    access_token
}

fn expired() -> Route {
    Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "soft_logout": true, "error": "expired" }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn closing_drops_a_token_refresh_under_way_and_the_next_share_repeats_it() {
    let shared = Shared::into_room("share-close-refresh", false).await;
    let request = || shared.request("refresh", Some("hello"), Vec::new());
    let (first, second) = (request(), request());
    let account_id = shared.account_id.clone();
    let (server, dir) = shared.app.stop().await;
    let account = match account_dir(&dir, &account_id).await {
        Ok((_held, account)) => account,
        Err(error) => panic!("{error:?}"),
    };
    let access_token = sign_in_with_oauth(&account.path().join("meteor_session.json"));
    let held = HeldAnswers::default();
    let (holding, base) = (held.clone(), server.url.clone());
    let is_first = AtomicBool::new(true);
    {
        let mut state = server.state();
        state.failures.push(("/send/", expired()));
        state.rooms_api = Some(Box::new(move |line, _| {
            if line.contains("auth_metadata") {
                return Some(Route::ok(oauth_metadata(&base)));
            }
            if !line.contains("/oauth2/token") {
                return None;
            }
            let tokens = Route::ok(json!({
                "access_token": access_token,
                "token_type": "Bearer",
                "refresh_token": "the next one",
                "expires_in": 60,
            }));
            Some(match is_first.swap(false, Ordering::SeqCst) {
                true => tokens.held_by(&holding),
                false => tokens,
            })
        }));
    }
    let app_dir = dir.to_path_buf();
    let sending = tokio::spawn(async move { send(&app_dir, first, unheard()).await });
    held.until_arrived().await;

    close().await;

    held.until_hung_up().await;
    let sent = match sending.await {
        Ok(sent) => sent,
        Err(error) => panic!("{error}"),
    };
    assert!(
        matches!(&sent, Err(error) if error.code == ErrorCode::Cancelled),
        "{sent:?}"
    );
    assert!(events_of(&server).is_empty());

    server.state().failures.push(("/send/", expired()));
    let sent = send(&dir, second, unheard()).await;
    close().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count("/oauth2/token"), 2);
    assert_eq!(events_of(&server).len(), 1);
    let session = std::fs::read_to_string(account.path().join("meteor_session.json"));
    assert!(session.is_ok_and(|session| session.contains("the next one")));
}
