//! A database SQLite refuses: what the server holds comes back, what only
//! this device holds is never given up.

use super::STATE_DATABASE;
use crate::accounts::layout::AccountDir;
use crate::crypto::test_server::TestServer;
use crate::runtime::MatrixRuntime;
use crate::runtime::testing::{App, SessionEnder, member, new_room};
use crate::testing::ScratchDir;
use serde_json::json;
use std::path::{Path, PathBuf};
use std::sync::Arc;

const CRYPTO_DATABASE: &str = "matrix-sdk-crypto.sqlite3";
const ROOM: &str = "!room:localhost";

fn damage(database: &Path) {
    for sidecar in ["-wal", "-shm"] {
        let mut name = database.as_os_str().to_owned();
        name.push(sidecar);
        let removed = std::fs::remove_file(PathBuf::from(name));
        assert!(
            removed.is_ok() || removed.is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
        );
    }
    let written = std::fs::write(database, vec![0x5a; 4096]);
    assert!(written.is_ok(), "{written:?}");
}

fn contents(database: &Path) -> Vec<u8> {
    let read = std::fs::read(database);
    assert!(read.is_ok(), "{read:?}");
    read.unwrap_or_default()
}

/// An account that ran and was shut down, with a room in its state database.
async fn account_that_ran(name: &str) -> (TestServer, ScratchDir, AccountDir) {
    let app = App::start(name).await;
    let account = app.login("alice").await;
    let dir = account.dir().clone();
    app.heard.until_idle().await;
    let entry = new_room(vec![member("@alice:localhost", "join", None)], false);
    app.sync_rooms(json!({ ROOM: entry })).await;
    app.heard.until_listed(ROOM).await;
    drop(account);
    let (server, scratch) = app.stop().await;
    (server, scratch, dir)
}

async fn launch(server: TestServer, dir: ScratchDir) -> App {
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    App::on(server, dir, runtime, ender).await
}

/// A device that lost its identity has to publish a new one.
fn device_keys_published(server: &TestServer) -> usize {
    let state = server.state();
    let uploads = state.requests.iter();
    uploads
        .filter(|(line, body)| line.contains("/keys/upload") && body.get("device_keys").is_some())
        .count()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_damaged_state_database_comes_back_from_the_server_under_the_same_device() {
    let (server, scratch, dir) = account_that_ran("state-damaged").await;
    let published = device_keys_published(&server);
    damage(&dir.native().join(STATE_DATABASE));

    let app = launch(server, scratch).await;

    let account = app.foreground();
    assert_eq!(account.dir(), &dir);
    assert!(!dir.card().needs_sign_in);
    app.heard.until_idle().await;
    let entry = new_room(vec![member("@alice:localhost", "join", None)], false);
    app.sync_rooms(json!({ ROOM: entry })).await;
    app.heard.until_listed(ROOM).await;
    assert_eq!(device_keys_published(&app.server), published);
    assert_eq!(app.server.state().logins, 1);
    assert!(app.server.state().key_conflicts.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_damaged_crypto_store_is_kept_for_the_user_and_the_account_for_a_new_login() {
    let (server, scratch, dir) = account_that_ran("crypto-damaged").await;
    let crypto = dir.store().join(CRYPTO_DATABASE);
    damage(&crypto);
    let crypto_before = contents(&crypto);
    let state_before = contents(&dir.native().join(STATE_DATABASE));

    let app = launch(server, scratch).await;

    assert!(app.manager.foreground().is_none());
    assert!(dir.card().needs_sign_in);
    assert!(dir.has_session());
    assert_eq!(contents(&crypto), crypto_before);
    assert_eq!(contents(&dir.native().join(STATE_DATABASE)), state_before);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nothing_is_rebuilt_while_the_crypto_store_is_damaged_too() {
    let (server, scratch, dir) = account_that_ran("both-damaged").await;
    let state = dir.native().join(STATE_DATABASE);
    damage(&dir.store().join(CRYPTO_DATABASE));
    damage(&state);
    let state_before = contents(&state);

    let app = launch(server, scratch).await;

    assert!(app.manager.foreground().is_none());
    assert!(dir.card().needs_sign_in);
    assert_eq!(contents(&state), state_before);
}
