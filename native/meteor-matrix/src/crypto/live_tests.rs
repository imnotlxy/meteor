//! The driver against a real homeserver:
//!
//! ```text
//! METEOR_TEST_HOMESERVER=http://127.0.0.1:PORT \
//!     cargo nextest run -p meteor-matrix --run-ignored only -E 'test(/live_/)'
//! ```
//!
//! The homeserver needs the accounts `tpl1`, `tpl2` and `tpl3`, each with its
//! name and `-pass` as password, as those of `mt-hs` have. Tests run at the
//! same time, so each receives on an account of its own: a room key goes to
//! every device of an account.

use super::{CryptoError, E2eeChanges, Holder, Round, test_server::TestDevice};
use crate::testing::scratch_dir;
use matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent;
use meteor_net::{AuthFlow, NetError, SessionStore};
use ruma::{
    OwnedUserId, RoomId,
    api::client::uiaa::{AuthData, MatrixUserIdentifier, Password, UserIdentifier},
};
use std::{
    env, fs,
    io::Write,
    os::unix::process::ExitStatusExt,
    path::{Path, PathBuf},
    process::Command,
};

const HOMESERVER: &str = "METEOR_TEST_HOMESERVER";
const CHILD_DIR: &str = "METEOR_CRYPTO_LIVE_DIR";
const CHILD_WANTS: &str = "METEOR_CRYPTO_LIVE_WANTS";
const SIGKILL: i32 = 9;
const LOG: &str = "events.log";
const UNDECRYPTABLE: &str = "undecryptable";

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn homeserver() -> String {
    match env::var(HOMESERVER) {
        Ok(url) => url,
        Err(_) => panic!("set {HOMESERVER} to a private homeserver"),
    }
}

/// Logs in a new device of `name`, with its session and stores in `dir`.
async fn signed_in(name: &str, dir: &Path) -> (TestDevice, OwnedUserId) {
    let flow = must(AuthFlow::discover(&homeserver()).await);
    let password = format!("{name}-pass");
    let Ok(login) = flow.password_login(name, &password, None).await else {
        panic!("logging in {name} failed");
    };
    let store = SessionStore::at(dir.to_path_buf());
    // A server in a container names an address of its own in the login answer.
    must(store.save(&format!("{}/", homeserver()), login.session.clone()));
    let meta = login.session.meta();
    (reopened(dir, meta).await, meta.user_id.clone())
}

async fn reopened(dir: &Path, meta: &meteor_net::SessionMeta) -> TestDevice {
    let net = super::test_server::restored_net(dir);
    TestDevice::with_net(
        dir,
        net,
        meta.user_id.as_str(),
        meta.device_id.as_str(),
        Holder::MainApp,
    )
    .await
}

/// With the password only if the server asks for it, which some do just for
/// replacing keys and others always.
async fn bootstrapped(device: &TestDevice, user: &OwnedUserId, password: &str) {
    let result = device
        .driver
        .bootstrap_cross_signing_if_needed(&device.net, &device.outgoing, None)
        .await;
    let Err(CryptoError::Net(NetError::Uiaa(challenge))) = result else {
        must(result);
        return;
    };
    let identifier = UserIdentifier::Matrix(MatrixUserIdentifier::new(user.to_string()));
    let mut auth = Password::new(identifier, password.to_owned());
    auth.session = challenge.session.clone();
    must(
        device
            .driver
            .bootstrap_cross_signing_if_needed(
                &device.net,
                &device.outgoing,
                Some(AuthData::Password(auth)),
            )
            .await,
    );
}

fn log_changes(dir: &Path, changes: &E2eeChanges) {
    let mut log = must(
        fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(dir.join(LOG)),
    );
    for event in &changes.to_device_events {
        if matches!(event, ProcessedToDeviceEvent::UnableToDecrypt { .. }) {
            must(writeln!(log, "{UNDECRYPTABLE}"));
        }
    }
}

/// Syncs until `wanted` room keys are in the store; the test's own time limit
/// is what ends this when they never come.
async fn sync_until(device: &TestDevice, dir: &Path, wanted: usize) {
    let mut sync = device.e2ee_sync().await;
    while device.room_key_count().await < wanted {
        let round = must(sync.round().await);
        let Round::Applied(changes) = round else {
            panic!("{round:?}");
        };
        log_changes(dir, &changes);
        must(device.outgoing.send_pending().await);
    }
}

fn room(name: &str) -> ruma::OwnedRoomId {
    must(RoomId::parse(format!("!{name}:localhost")))
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn live_keys_reach_the_other_device_across_a_restart() {
    let alice_dir = scratch_dir("live-alice");
    let bob_dir = scratch_dir("live-bob");
    let (alice, alice_id) = signed_in("tpl1", &alice_dir).await;
    let (bob, bob_id) = signed_in("tpl2", &bob_dir).await;
    must(alice.driver.upload_device_keys(&alice.net).await);
    must(bob.driver.upload_device_keys(&bob.net).await);
    bootstrapped(&alice, &alice_id, "tpl1-pass").await;
    bootstrapped(&bob, &bob_id, "tpl2-pass").await;
    must(alice.outgoing.send_pending().await);
    must(bob.outgoing.send_pending().await);
    let identity = alice.driver.machine().get_identity(&alice_id, None).await;
    assert!(matches!(identity, Ok(Some(_))), "{identity:?}");

    bob.send_room_key(alice_id.as_str(), &room("before")).await;
    sync_until(&alice, &alice_dir, 1).await;

    let Some(meta) = alice.net.meta().cloned() else {
        panic!("no session");
    };
    drop(alice);
    let restarted = reopened(&alice_dir, &meta).await;
    bob.send_room_key(alice_id.as_str(), &room("after")).await;
    sync_until(&restarted, &alice_dir, 2).await;

    let log = fs::read_to_string(alice_dir.join(LOG)).unwrap_or_default();
    assert!(!log.contains(UNDECRYPTABLE), "{log}");
    assert_eq!(restarted.room_key_count().await, 2);
}

/// What the killed process runs.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "only runs as the other process of a test"]
async fn live_child() {
    let Some(dir) = env::var_os(CHILD_DIR).map(PathBuf::from) else {
        return;
    };
    let wanted: usize = must(must(env::var(CHILD_WANTS)).parse());
    let Some(stored) = SessionStore::at(dir.clone()).read() else {
        panic!("no stored session");
    };
    let device = reopened(&dir, stored.session.meta()).await;
    sync_until(&device, &dir, wanted).await;
}

fn finished(command: Command) -> std::process::ExitStatus {
    let child = crate::testing::spawn(command, crate::testing::Streams::quiet());
    must(must(child).wait())
}

fn child(dir: &Path, wanted: usize) -> Command {
    let mut child = Command::new(must(env::current_exe()));
    child
        .args([
            "--exact",
            "crypto::live_tests::live_child",
            "--ignored",
            "--nocapture",
        ])
        .env(CHILD_DIR, dir)
        .env(CHILD_WANTS, wanted.to_string());
    child
}

/// Points past the gap the crash matrix documents: the first save of a round
/// holds a new Olm session, and the crash matrix on the fake server goes
/// through each of the others.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn live_a_killed_process_takes_in_each_key_once() {
    const KEYS: usize = 2;
    let points = [
        "crypto.sync.response.after:1",
        "crypto.save.after:2",
        "crypto.account.save.after:1",
        "crypto.sync.pos.before:1",
        "crypto.sync.pos.after:1",
    ];
    for (index, point) in points.into_iter().enumerate() {
        let dir = scratch_dir("live-crash-alice");
        let (alice, alice_id) = signed_in("tpl3", &dir).await;
        must(alice.outgoing.send_pending().await);
        drop(alice);
        // Anew each time: an earlier Bob would only learn of this device from
        // a shared room, which there isn't.
        let bob_dir = scratch_dir("live-crash-bob");
        let (bob, _) = signed_in("tpl2", &bob_dir).await;
        must(bob.outgoing.send_pending().await);
        for key in 0..KEYS {
            let name = format!("cell{index}key{key}");
            bob.send_room_key(alice_id.as_str(), &room(&name)).await;
        }

        let mut killed = child(&dir, KEYS);
        killed.env("METEOR_CRASH_AT", point);
        let status = finished(killed);
        assert_eq!(status.signal(), Some(SIGKILL), "{point}: {status}");
        let status = finished(child(&dir, KEYS));
        assert!(status.success(), "{point}: {status}");

        let log = fs::read_to_string(dir.join(LOG)).unwrap_or_default();
        assert!(!log.contains(UNDECRYPTABLE), "{point}: {log}");
    }
}
