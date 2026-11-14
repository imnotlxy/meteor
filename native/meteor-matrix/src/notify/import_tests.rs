//! A push next to an import, each in a process of its own as they are on a
//! phone. The account is the data directory of an SDK-based build, whose crypto
//! store is one upgrade behind: the push process runs out of `push_process`.

use super::{ActionOutcome, NotificationScope, Resolving, fetch, perform_action};
use crate::accounts::SyncPolicy;
use crate::accounts::layout::AccountDir;
use crate::crypto::{
    CryptoDriver, Holder, pause,
    test_server::{ShareList, TestServer},
};
use crate::import::{check_old_stores, import_account, is_pending, take_migration_turn};
use crate::rooms::RoomRules;
use crate::runtime::{
    MatrixRuntime, STATE_DATABASE,
    testing::{App, SessionEnder, member, new_room},
};
use crate::send::draft_wording;
use crate::share::{self, ShareRequest};
use crate::testing::{ScratchDir, copy_tree, scratch_dir};
use crate::uninterrupted::AccountLease;
use meteor_dto::{MessagePreviewData, PushNotificationStatus, ShareRoomsState};
use meteor_net::testing::Route;
use meteor_store::{Store, SyncConnection};
use ruma::{OwnedDeviceId, OwnedUserId};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    env, fs,
    path::{Path, PathBuf},
    process::{Child, Command},
    sync::Arc,
};
use tokio_util::{sync::CancellationToken, task::TaskTracker};

const APP_DIR: &str = "METEOR_PUSH_PROCESS_APP_DIR";
const ACCOUNT: &str = "METEOR_PUSH_PROCESS_ACCOUNT";
const WORK: &str = "METEOR_PUSH_PROCESS_WORK";
const ROOM_OF_BUTTONS: &str = "METEOR_PUSH_PROCESS_ROOM";
const REPLY: &str = "reply: ";
const ROOM: &str = "!room:localhost";
const EVENT: &str = "$pushed";
const BOB: &str = "@bob:localhost";
const POSITION_FILE: &str = "meteor-room-list-position";

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

/// An upgraded app that has not started yet, signed in on `server`.
struct NotImported {
    root: ScratchDir,
    id: String,
    account: AccountDir,
    user_id: OwnedUserId,
    device_id: OwnedDeviceId,
    server: TestServer,
}

impl NotImported {
    async fn new(test: &str) -> Self {
        let root = scratch_dir(test);
        let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/sdk-0.18");
        copy_tree(&fixture, &root);
        let id = must(fs::read_to_string(root.join("active_account")));
        let id = id.trim().to_owned();
        let account = AccountDir::at(root.join("accounts").join(&id));
        let server = TestServer::start().await;

        let session_file = account.path().join("meteor_session.json");
        let mut session: Value = must(serde_json::from_slice(&must(fs::read(&session_file))));
        let matrix = &session["session"]["Matrix"];
        let user = matrix["user_id"].as_str().unwrap_or_default().to_owned();
        let device = matrix["device_id"].as_str().unwrap_or_default().to_owned();
        session["homeserver_url"] = json!(format!("{}/", server.url));
        session["session"]["Matrix"]["access_token"] = json!(format!("{user}/{device}"));
        must(fs::write(&session_file, must(serde_json::to_vec(&session))));

        let not_imported = Self {
            root,
            id,
            account,
            user_id: must(user.as_str().try_into()),
            device_id: device.as_str().into(),
            server,
        };
        assert!(must(is_pending(&not_imported.account)));
        not_imported
    }

    /// A message that takes keys to read, for the next look at the room.
    fn push_encrypted_message(&self) {
        let members = vec![
            member(self.user_id.as_str(), "join", Some("Me")),
            member(BOB, "join", Some("Bob")),
        ];
        let mut room = new_room(members, true);
        room["timeline"] = json!([{
            "type": "m.room.encrypted",
            "sender": BOB,
            "event_id": EVENT,
            "origin_server_ts": 10,
            "content": {
                "algorithm": "m.megolm.v1.aes-sha2",
                "ciphertext": "AwgAEhAA",
                "sender_key": "c2VuZGVy",
                "device_id": "BOB",
                "session_id": "c2Vzc2lvbg",
            },
        }]);
        let response = json!({ "rooms": { ROOM: room } });
        self.server.state().push_room_responses.push_back(response);
    }

    /// A room of the old stores, which a button needs the import to bring.
    fn plain_room(&self) -> String {
        let manifest = fs::read(self.root.join("manifest.json"));
        let manifest: Value = must(serde_json::from_slice(&must(manifest)));
        let account = manifest["accounts"][self.user_id.as_str()]["rooms"]["plain"].as_str();
        account.unwrap_or_default().to_owned()
    }

    fn scope(&self) -> NotificationScope {
        NotificationScope {
            app_dir: self.root.to_path_buf(),
            account_id: Some(self.id.clone()),
        }
    }

    fn session_file(&self) -> PathBuf {
        self.account.path().join("meteor_session.json")
    }

    fn session(&self) -> Value {
        must(serde_json::from_slice(&must(fs::read(self.session_file()))))
    }

    fn access_token(&self) -> String {
        let session = self.session();
        let token = &session["session"]["Matrix"]["access_token"];
        token.as_str().unwrap_or_default().to_owned()
    }

    fn sign_in_with_oauth(&self) {
        let mut session = self.session();
        let mut user_session = session["session"]["Matrix"].take();
        user_session["refresh_token"] = json!("the first one");
        session["session"] = json!({
            "OAuth": { "client_id": "client", "user_session": user_session },
        });
        must(fs::write(
            self.session_file(),
            must(serde_json::to_vec(&session)),
        ));
    }

    fn crypto_store_files(&self) -> BTreeMap<PathBuf, Vec<u8>> {
        let files = must(fs::read_dir(self.account.store()));
        let files = files.map(|file| must(file).path());
        let files = files.filter(|path| {
            let name = path.file_name().and_then(|name| name.to_str());
            name.is_some_and(|name| name.starts_with("matrix-sdk-crypto"))
        });
        files
            .map(|path| (path.clone(), must(fs::read(path))))
            .collect()
    }

    fn start_process(&self, work: &str) -> Child {
        let mut command = Command::new(must(env::current_exe()));
        command
            .args([
                "--exact",
                "notify::import_tests::push_process",
                "--ignored",
                "--nocapture",
            ])
            .env(APP_DIR, self.root.as_os_str())
            .env(ACCOUNT, &self.id)
            .env(WORK, work)
            .env(ROOM_OF_BUTTONS, self.plain_room());
        must(crate::testing::spawn(
            command,
            crate::testing::Streams::piped_out(),
        ))
    }

    async fn run_process(&self, work: &str) -> Value {
        result_of(self.start_process(work)).await
    }

    /// What the app does first when it starts after the upgrade.
    async fn app_upgrades_and_imports(&self) {
        let lease = AccountLease::of(Arc::new(must(self.account.lock())), TaskTracker::new());
        must(check_old_stores(&lease, &self.account, &self.user_id).await);
        let opened = CryptoDriver::open_leased(
            &lease,
            &self.account.store(),
            self.user_id.clone(),
            self.device_id.clone(),
            Holder::MainApp,
        )
        .await;
        let driver = must(opened);
        let rules = Arc::new(RoomRules::new(false, draft_wording));
        let database = self.account.native().join(STATE_DATABASE);
        must(import_account(&lease, &self.account, &database, &self.user_id, &rules).await);
        driver.close().await;
        assert!(!must(is_pending(&self.account)));
    }
}

async fn result_of(child: Child) -> Value {
    let output = must(must(
        tokio::task::spawn_blocking(move || child.wait_with_output()).await,
    ));
    assert!(output.status.success(), "{output:?}");
    let stdout = String::from_utf8_lossy(&output.stdout);
    let reply = stdout.lines().find_map(|line| line.strip_prefix(REPLY));
    let Some(reply) = reply else {
        panic!("the process said nothing: {stdout}");
    };
    must(serde_json::from_str(reply))
}

/// What a test starts as the other process.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "only runs as the other process of a test"]
async fn push_process() {
    let (Some(app_dir), Ok(account), Ok(work)) =
        (env::var_os(APP_DIR), env::var(ACCOUNT), env::var(WORK))
    else {
        return;
    };
    let scope = NotificationScope {
        app_dir: app_dir.into(),
        account_id: Some(account),
    };
    let button_room = env::var(ROOM_OF_BUTTONS).unwrap_or_default();
    let result = match work.as_str() {
        "fetch" => must(serde_json::to_value(
            fetch(scope, ROOM, EVENT, Resolving::default(), &|_| None).await,
        )),
        "reply" => {
            let reply = Some("hello".to_owned());
            let outcome = perform_action(
                scope,
                &button_room,
                None,
                reply,
                CancellationToken::new(),
                &|_| None,
            )
            .await;
            json!(outcome as i32)
        }
        "read" => {
            let outcome = perform_action(
                scope,
                &button_room,
                Some(EVENT),
                None,
                CancellationToken::new(),
                &|_| None,
            )
            .await;
            json!(outcome as i32)
        }
        other => panic!("{other}"),
    };
    println!("{REPLY}{result}");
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

fn deferred() -> Value {
    json!(ActionOutcome::Deferred as i32)
}

fn assert_shows_as_encrypted(data: &Value) {
    let status = must(serde_json::to_value(PushNotificationStatus::Event));
    assert_eq!(data["status"], status, "{data}");
    let encrypted = must(serde_json::to_value(MessagePreviewData::Encrypted));
    assert_eq!(data["preview"], encrypted, "{data}");
    assert_eq!(data["senderName"], "Bob", "{data}");
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_push_before_the_import_upgrades_the_crypto_store_and_no_more() {
    let account = NotImported::new("push-before-import").await;
    account.push_encrypted_message();

    let data = account.run_process("fetch").await;

    assert_shows_as_encrypted(&data);
    assert!(must(is_pending(&account.account)));
    assert!(!account.account.native().join(STATE_DATABASE).exists());
    let connections = account.server.state().connections.clone();
    assert!(
        connections.iter().any(|name| name == "meteor-nse"),
        "the keys on the server were left there: {connections:?}"
    );
}

/// The upgrade drops the position of the rooms connection, which only the
/// import can make use of.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_import_after_a_push_finds_all_the_upgrade_took_from_it() {
    let account = NotImported::new("push-then-import").await;
    account.push_encrypted_message();
    account.run_process("fetch").await;
    let kept = account.account.store().join(POSITION_FILE);
    assert!(kept.exists());

    account.app_upgrades_and_imports().await;

    let opened = Store::open(&account.account.native().join(STATE_DATABASE)).await;
    let store = must(opened);
    let position = store.read(|tx| tx.sync_pos(SyncConnection::Rooms)).await;
    assert!(must(position).is_some());
    must(store.close().await);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_push_before_the_import_can_refresh_the_session() {
    let account = NotImported::new("push-refresh").await;
    let access_token = account.access_token();
    account.sign_in_with_oauth();
    account.push_encrypted_message();
    let expired = Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "soft_logout": true, "error": "expired" }),
    );
    let base = account.server.url.clone();
    {
        let mut state = account.server.state();
        state.failures.push(("/sync", expired));
        state.rooms_api = Some(Box::new(move |line, _| {
            if line.contains("auth_metadata") {
                Some(Route::ok(oauth_metadata(&base)))
            } else if line.contains("/oauth2/token") {
                Some(Route::ok(json!({
                    "access_token": access_token,
                    "token_type": "Bearer",
                    "refresh_token": "the next one",
                    "expires_in": 60,
                })))
            } else {
                None
            }
        }));
    }

    let data = account.run_process("fetch").await;

    assert_shows_as_encrypted(&data);
    assert_eq!(account.server.requests.count("/oauth2/token"), 1);
    let session = must(fs::read_to_string(account.session_file()));
    assert!(session.contains("the next one"), "{session}");
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_push_waits_for_the_app_to_let_go_of_the_store() {
    let account = NotImported::new("push-waits-for-import").await;
    account.push_encrypted_message();
    let importing = must(take_migration_turn(&account.account).await);
    assert!(importing.is_some());
    let waiting = pause::arm("import.turn.taken");
    let scope = account.scope();
    let fetching =
        tokio::spawn(
            async move { fetch(scope, ROOM, EVENT, Resolving::default(), &|_| None).await },
        );

    waiting.until_arrived().await;
    waiting.release();
    assert_eq!(account.server.requests.count("/sync"), 0);
    drop(importing);

    let data = must(serde_json::to_value(must(fetching.await)));
    assert_shows_as_encrypted(&data);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_platform_ends_the_wait_for_the_app_to_let_go_of_the_store() {
    let account = NotImported::new("push-cancelled-by-import").await;
    let importing = must(take_migration_turn(&account.account).await);
    let waiting = pause::arm("import.turn.taken");
    let cancel = CancellationToken::new();
    let resolving = Resolving {
        waits_for_key: true,
        cancel: cancel.clone(),
    };
    let scope = account.scope();
    let fetching =
        tokio::spawn(async move { fetch(scope, ROOM, EVENT, resolving, &|_| None).await });

    waiting.until_arrived().await;
    waiting.release();
    cancel.cancel();

    let data = must(fetching.await);
    assert!(data.status == PushNotificationStatus::Failed);
    assert_eq!(account.server.requests.count("/sync"), 0);
    drop(importing);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_app_waits_for_a_push_that_is_upgrading_the_store() {
    let account = NotImported::new("import-waits-for-push").await;
    let upgrading = must(take_migration_turn(&account.account).await);
    let waiting = pause::arm("import.turn.taken");
    let NotImported { root, server, .. } = account;
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));

    let starting = App::on(server, root, runtime, ender);
    let upgraded = async {
        waiting.until_arrived().await;
        waiting.release();
        drop(upgrading);
    };
    let (app, ()) = tokio::join!(starting, upgraded);

    app.stop().await;
}

/// The account of the upgraded app that is not the one in front, signed in
/// on the server of the one that is.
fn account_behind(account: &NotImported) -> AccountDir {
    let accounts = must(fs::read_dir(account.root.join("accounts")));
    let mut others = accounts
        .map(|entry| must(entry).path())
        .filter(|path| path != account.account.path());
    let Some(path) = others.next() else {
        panic!("the fixture has one account only");
    };
    let session_file = path.join("meteor_session.json");
    let mut session: Value = must(serde_json::from_slice(&must(fs::read(&session_file))));
    let matrix = &session["session"]["Matrix"];
    let user = matrix["user_id"].as_str().unwrap_or_default().to_owned();
    let device = matrix["device_id"].as_str().unwrap_or_default().to_owned();
    session["homeserver_url"] = json!(format!("{}/", account.server.url));
    session["session"]["Matrix"]["access_token"] = json!(format!("{user}/{device}"));
    must(fs::write(&session_file, must(serde_json::to_vec(&session))));
    let behind = AccountDir::at(path);
    assert!(must(is_pending(&behind)));
    behind
}

async fn start_on_a_phone(account: NotImported) -> App {
    let NotImported { root, server, .. } = account;
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    App::under(SyncPolicy::ForegroundOnly, server, root, runtime, ender).await
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_phone_imports_the_account_behind_when_it_starts() {
    let account = NotImported::new("import-behind").await;
    let behind = account_behind(&account);
    let in_front = account.account.clone();

    let app = start_on_a_phone(account).await;
    app.manager.background_start_finished(&behind).await;

    assert!(!must(is_pending(&behind)));
    assert!(behind.native().join(STATE_DATABASE).exists());
    assert_eq!(app.foreground().dir(), &in_front);
    assert_eq!(app.manager.accounts().len(), 1);
    app.stop().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_phone_leaves_the_account_behind_to_a_push_that_is_upgrading_its_store() {
    let account = NotImported::new("import-behind-waits").await;
    let behind = account_behind(&account);
    let upgrading = must(take_migration_turn(&behind).await);
    let waiting = pause::arm("import.turn.taken");

    // The account in front does not wait for the one behind.
    let app = start_on_a_phone(account).await;
    waiting.until_arrived().await;
    assert!(must(is_pending(&behind)));
    assert!(!behind.native().join(STATE_DATABASE).exists());
    waiting.release();
    drop(upgrading);
    app.manager.background_start_finished(&behind).await;

    assert!(!must(is_pending(&behind)));
    app.stop().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn buttons_before_the_import_wait_for_the_app_that_does_it() {
    let account = NotImported::new("action-before-import").await;
    let before = account.crypto_store_files();

    assert_eq!(account.run_process("reply").await, deferred());
    assert_eq!(account.run_process("read").await, deferred());

    assert_eq!(account.server.requests.count("/read_markers"), 0);
    assert!(account.crypto_store_files() == before);
    assert!(must(is_pending(&account.account)));
    assert!(!account.account.native().join(STATE_DATABASE).exists());

    let NotImported { root, server, .. } = account;
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, root, runtime, ender).await;
    let replied = || {
        let state = app.server.state();
        let mut events = state.room_events.iter();
        events.any(|event| event.content["body"] == "hello")
    };
    while !replied() || app.server.requests.count("/read_markers") == 0 {
        tokio::task::yield_now().await;
    }
    app.stop().await;
}

/// A half-done import has its database in place, and is pending all the same.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn buttons_keep_away_from_an_import_that_has_its_clean_up_left() {
    let account = NotImported::new("action-during-clean-up").await;
    must(fs::create_dir_all(account.account.native()));
    let database = account.account.native().join(STATE_DATABASE);
    must(fs::write(&database, b""));
    let before = account.crypto_store_files();

    assert_eq!(account.run_process("reply").await, deferred());

    assert!(account.crypto_store_files() == before);
    assert!(must(fs::read(&database)).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_app_upgrades_the_store_while_a_push_is_under_way() {
    let account = NotImported::new("push-during-import").await;
    account.push_encrypted_message();
    let syncing = account.server.requests.hold("/sync");
    let push = account.start_process("fetch");
    syncing.until_arrived().await;

    account.app_upgrades_and_imports().await;
    syncing.release();

    assert_shows_as_encrypted(&result_of(push).await);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn after_the_import_a_push_opens_the_store_again() {
    let account = NotImported::new("push-after-import").await;
    account.app_upgrades_and_imports().await;
    account.push_encrypted_message();

    let data = account.run_process("fetch").await;

    assert_shows_as_encrypted(&data);
    let connections = account.server.state().connections.clone();
    assert!(
        connections.iter().any(|name| name == "meteor-nse"),
        "{connections:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_share_before_the_import_lists_and_sends_and_leaves_the_import_to_the_app() {
    let account = NotImported::new("share-before-import").await;
    let room = account.plain_room();
    let joined = new_room(vec![member(account.user_id.as_str(), "join", None)], false);
    account.server.state().share_list = Some(ShareList::of([(room.clone(), joined)]));

    let stored = must(share::rooms(&account.root, &account.id).await);
    assert_eq!(stored.state, ShareRoomsState::NotFetched);
    let shares = share::Shares::default();
    let fetched = must(shares.refresh_rooms(&account.root, &account.id).await);
    let ids: Vec<_> = fetched.rooms.iter().map(|room| room.id.as_str()).collect();
    assert_eq!(ids, [room.as_str()]);
    let request = ShareRequest {
        share_id: "before-import".to_owned(),
        account_id: account.id.clone(),
        room_id: must(room.as_str().try_into()),
        text: Some("hello".to_owned()),
        files: Vec::new(),
    };
    let sent = shares.send(&account.root, request, Arc::new(|_| {})).await;
    shares.close().await;

    must(sent);
    let bodies: Vec<_> = {
        let state = account.server.state();
        let events = state.room_events.iter();
        events.map(|event| event.content["body"].clone()).collect()
    };
    assert_eq!(bodies, [json!("hello")]);
    assert!(must(is_pending(&account.account)));
    account.app_upgrades_and_imports().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_share_waits_for_the_app_to_let_go_of_the_store() {
    let account = NotImported::new("share-waits-for-import").await;
    let room = account.plain_room();
    let joined = new_room(vec![member(account.user_id.as_str(), "join", None)], false);
    account.server.state().share_list = Some(ShareList::of([(room.clone(), joined)]));
    let importing = must(take_migration_turn(&account.account).await);
    assert!(importing.is_some());
    let waiting = pause::arm("import.turn.taken");
    let request = ShareRequest {
        share_id: "waits-for-import".to_owned(),
        account_id: account.id.clone(),
        room_id: must(room.as_str().try_into()),
        text: Some("hello".to_owned()),
        files: Vec::new(),
    };
    let root = account.root.to_path_buf();
    let shares = Arc::new(share::Shares::default());
    let sharing = tokio::spawn({
        let shares = shares.clone();
        async move {
            shares.refresh_rooms(&root, &request.account_id).await?;
            shares.send(&root, request, Arc::new(|_| {})).await
        }
    });

    waiting.until_arrived().await;
    waiting.release();
    assert_eq!(account.server.requests.count("/sync"), 0);
    drop(importing);

    must(must(sharing.await));
    shares.close().await;
    assert_eq!(account.server.state().room_events.len(), 1);
}
