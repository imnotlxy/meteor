//! Two real processes on one crypto store, driven line by line over their
//! stdin: what one process must not do depends on what the other process
//! wrote to disk, which threads sharing a machine could not show.

use super::{
    CryptoDriver, CryptoError, Holder, pause,
    test_server::{ALICE, BOB, TestDevice, TestServer},
};
use crate::testing::scratch_dir;
use matrix_sdk_crypto::{
    DecryptionSettings, EncryptionSettings, EncryptionSyncChanges, TrustRequirement,
    vodozemac::{megolm::MegolmMessage, olm::Account},
};
use meteor_net::{RefreshLock, testing::Route};
use ruma::{
    api::client::sync::sync_events::DeviceLists,
    events::room::message::RoomMessageEventContent,
    events::{AnyMessageLikeEventContent, AnyToDeviceEvent},
    owned_device_id, owned_user_id, room_id,
    serde::Raw,
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    env, fs,
    io::{BufRead, BufReader, Write},
    path::Path,
    process::{Child, ChildStdin, Command, Stdio},
    sync::{
        Arc,
        mpsc::{self, Receiver},
    },
    thread,
    time::Duration,
};
use tokio::time::timeout;

const DIR: &str = "METEOR_CRYPTO_PROCESS_DIR";
const HOLDER: &str = "METEOR_CRYPTO_PROCESS_HOLDER";
const PAUSE_AFTER_LOADING: &str = "METEOR_CRYPTO_PROCESS_PAUSE";
const REPLY: &str = "reply: ";
const HELD: &str = "held";
const BUSY: &str = "busy";
const OK: &str = "ok";
const PAUSED: &str = "paused";

/// Longer than a lease: a holder that was going to lose it has by then.
const PAST_A_LEASE: Duration = Duration::from_millis(1200);

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

/// A process with the store open, which does as it is told.
struct StoreProcess {
    child: Child,
    stdin: ChildStdin,
    replies: Receiver<String>,
}

impl StoreProcess {
    fn spawn(dir: &Path, holder: &str, pause: bool) -> Self {
        let mut command = Command::new(must(env::current_exe()));
        command
            .args([
                "--exact",
                "crypto::processes_tests::store_process",
                "--ignored",
                "--nocapture",
            ])
            .env(DIR, dir)
            .env(HOLDER, holder)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped());
        if pause {
            command.env(PAUSE_AFTER_LOADING, "1");
        }
        let mut child = must(command.spawn());
        let (Some(stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
            panic!("the process has no pipes");
        };
        let (reply, replies) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if let Some(text) = line.strip_prefix(REPLY)
                    && reply.send(text.to_owned()).is_err()
                {
                    return;
                }
            }
        });
        Self {
            child,
            stdin,
            replies,
        }
    }

    fn start(dir: &Path, holder: &str) -> Self {
        let mut process = Self::spawn(dir, holder, false);
        assert_eq!(process.reply(), OK);
        process
    }

    /// A process stopped right after it read the account off the store, or
    /// found there is none, on its way to having the store open.
    fn stopped_while_opening(dir: &Path, holder: &str) -> Self {
        let mut process = Self::spawn(dir, holder, true);
        assert_eq!(process.reply(), PAUSED);
        process
    }

    fn go_on_opening(&mut self) {
        assert_eq!(self.ask("go on"), OK);
    }

    fn reply(&mut self) -> String {
        must(self.replies.recv())
    }

    fn reply_within(&mut self, time: Duration) -> Option<String> {
        self.replies.recv_timeout(time).ok()
    }

    fn ask(&mut self, command: &str) -> String {
        must(writeln!(self.stdin, "{command}"));
        self.reply()
    }

    fn kill(&mut self) {
        must(self.child.kill());
        must(self.child.wait());
    }

    /// Message index and session of a message encrypted now.
    fn encrypt(&mut self) -> (u32, String) {
        let reply = self.ask("encrypt");
        let Some((index, session)) = reply.split_once(' ') else {
            panic!("{reply}");
        };
        (must(index.parse()), session.to_owned())
    }
}

impl Drop for StoreProcess {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn holder_named(name: &str) -> Holder {
    match name {
        "main" => Holder::MainApp,
        "push" => Holder::Push,
        other => panic!("{other}"),
    }
}

pub(super) async fn encrypt_a_message(driver: &CryptoDriver) -> String {
    let guard = must(driver.guard().await);
    let room = room_id!("!room:localhost");
    must(
        guard
            .share_room_key(room, std::iter::empty(), EncryptionSettings::default())
            .await,
    );
    let encrypted = must(
        guard
            .encrypt_room_event(room, RoomMessageEventContent::text_plain("hello"))
            .await,
    );
    let content: Value = must(serde_json::from_str(encrypted.content.json().get()));
    let (Some(ciphertext), Some(session)) = (
        content["ciphertext"].as_str(),
        content["session_id"].as_str(),
    ) else {
        panic!("{content}");
    };
    let message = must(MegolmMessage::from_base64(ciphertext));
    format!("{} {session}", message.message_index())
}

/// Takes in to-device events the way a sync round does, and says how many
/// room keys they held.
async fn take_in(driver: &CryptoDriver, events: Vec<Raw<AnyToDeviceEvent>>) -> usize {
    let guard = must(driver.guard().await);
    let (_, room_keys) = must(
        guard
            .receive_sync_changes_msc4186(
                EncryptionSyncChanges {
                    to_device_events: events,
                    changed_devices: &DeviceLists::new(),
                    one_time_keys_counts: &BTreeMap::new(),
                    unused_fallback_keys: None,
                    next_batch_token: None,
                },
                &DecryptionSettings {
                    sender_device_trust_requirement: TrustRequirement::Untrusted,
                },
            )
            .await,
    );
    room_keys.len()
}

fn events_in(path: &str) -> Vec<Raw<AnyToDeviceEvent>> {
    must(serde_json::from_slice(&must(fs::read(path))))
}

/// The private one-time keys in the store, which using one takes out for
/// good. An old account saved over a newer one brings them back.
async fn one_time_keys_stored(driver: &CryptoDriver) -> usize {
    let Some(account) = must(driver.inner.store.load_account().await) else {
        panic!("no account");
    };
    Account::from_pickle(account.pickle().pickle).stored_one_time_key_count()
}

/// Opens the store, stopped half way if the test said so.
async fn opened(dir: &Path, holder: Holder) -> CryptoDriver {
    let paused = env::var_os(PAUSE_AFTER_LOADING).map(|_| pause::arm("crypto.account.loaded"));
    let dir = dir.to_owned();
    let opening = tokio::spawn(async move {
        CryptoDriver::open(
            &dir,
            owned_user_id!("@alice:localhost"),
            owned_device_id!("ALICE"),
            holder,
        )
        .await
    });
    if let Some(paused) = paused {
        paused.until_arrived().await;
        println!("{REPLY}{PAUSED}");
        must(must(
            tokio::task::spawn_blocking(|| {
                let mut go_on = String::new();
                std::io::stdin().read_line(&mut go_on)
            })
            .await,
        ));
        paused.release();
    }
    must(must(opening.await))
}

/// What a [`StoreProcess`] runs.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "only runs as the other process of a test"]
async fn store_process() {
    let Some(dir) = env::var_os(DIR) else {
        return;
    };
    let holder = holder_named(&must(env::var(HOLDER)));
    let driver = opened(Path::new(&dir), holder).await;
    let refresh = driver.refresh_lock();
    let mut guard = None;
    let mut refresh_lease = None;
    println!("{REPLY}{OK}");

    for command in std::io::stdin().lines().map_while(Result::ok) {
        let reply = match command.as_str() {
            "hold" => {
                guard = Some(must(driver.guard().await));
                HELD.to_owned()
            }
            "try hold" => match timeout(PAST_A_LEASE, driver.guard()).await {
                Ok(held) => {
                    guard = Some(must(held));
                    HELD.to_owned()
                }
                Err(_) => BUSY.to_owned(),
            },
            "release" => {
                guard = None;
                OK.to_owned()
            }
            "encrypt" => encrypt_a_message(&driver).await,
            "try refresh" => match timeout(PAST_A_LEASE, refresh.acquire()).await {
                Ok(lease) => {
                    refresh_lease = Some(must(lease));
                    HELD.to_owned()
                }
                Err(_) => BUSY.to_owned(),
            },
            "end refresh" => {
                refresh_lease = None;
                OK.to_owned()
            }
            "identity" => driver.machine().identity_keys().curve25519.to_base64(),
            "one-time keys" => one_time_keys_stored(&driver).await.to_string(),
            "receive nothing" => take_in(&driver, Vec::new()).await.to_string(),
            other => match other.split_once(' ') {
                Some(("receive", path)) => take_in(&driver, events_in(path)).await.to_string(),
                Some(("try-receive", path)) => {
                    match timeout(PAST_A_LEASE, take_in(&driver, events_in(path))).await {
                        Ok(room_keys) => room_keys.to_string(),
                        Err(_) => BUSY.to_owned(),
                    }
                }
                _ => panic!("{other}"),
            },
        };
        println!("{REPLY}{reply}");
    }
    drop((guard, refresh_lease));
}

/// A store both have opened, so neither's first turn counts as a change.
fn two_processes(dir: &Path) -> (StoreProcess, StoreProcess) {
    (
        StoreProcess::start(dir, "main"),
        StoreProcess::start(dir, "push"),
    )
}

#[test]
fn one_process_at_a_time_holds_the_store() {
    let dir = scratch_dir("two-processes-exclusive");
    let (mut main, mut push) = two_processes(&dir);

    assert_eq!(main.ask("hold"), HELD);
    assert_eq!(push.ask("try hold"), BUSY);

    assert_eq!(main.ask("release"), OK);
    assert_eq!(push.ask("try hold"), HELD);
    assert_eq!(main.ask("try hold"), BUSY);
}

/// Encrypting advances the ratchet of a room key, and a process that went on
/// from its old copy would use a message index twice.
#[test]
fn taking_turns_never_reuses_a_message_index() {
    let dir = scratch_dir("two-processes-megolm");
    let (mut main, mut push) = two_processes(&dir);

    let mut encrypted = Vec::new();
    for _ in 0..3 {
        encrypted.push(main.encrypt());
        encrypted.push(push.encrypt());
    }

    let session = &encrypted[0].1;
    assert!(
        encrypted.iter().all(|(_, other)| other == session),
        "{encrypted:?}"
    );
    let indices: Vec<u32> = encrypted.iter().map(|(index, _)| *index).collect();
    assert!(
        indices.windows(2).all(|pair| pair[0] < pair[1]),
        "{indices:?}"
    );
}

#[test]
fn the_store_passes_on_when_its_holder_is_killed() {
    let dir = scratch_dir("two-processes-kill");
    let (mut main, mut push) = two_processes(&dir);
    assert_eq!(main.ask("hold"), HELD);

    main.kill();

    assert_eq!(push.ask("hold"), HELD);
}

/// The lease goes by name, which is why each kind of process has its own and
/// why a restarted app needn't wait for what its dead self held.
#[test]
fn processes_of_one_name_do_not_exclude_each_other() {
    let dir = scratch_dir("two-processes-same-name");
    let mut first = StoreProcess::start(&dir, "main");
    let mut second = StoreProcess::start(&dir, "main");

    assert_eq!(first.ask("hold"), HELD);
    assert_eq!(second.ask("try hold"), HELD);
}

/// Taking in a pre-key message uses up a one-time key. A process that read the
/// account before that and saved it after would bring the key back, and
/// nothing later would notice: the first open has no earlier generation that
/// could tell it its machine is old.
#[tokio::test(flavor = "multi_thread")]
async fn an_opening_process_never_saves_the_account_it_read_before_another_turn() {
    let server = TestServer::start().await;
    let dir = scratch_dir("two-processes-first-open");
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    must(bob.outgoing.send_pending().await);
    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    must(alice.outgoing.send_pending().await);
    drop(alice);
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;
    let events = dir.join("events.json");
    let inbox = server.state().inbox(ALICE, "ALICE");
    must(fs::write(&events, must(serde_json::to_vec(&inbox))));
    let events = events.display();

    let mut push = StoreProcess::start(&dir, "push");
    let before = must(push.ask("one-time keys").parse::<usize>());
    let mut main = StoreProcess::stopped_while_opening(&dir, "main");

    assert_eq!(push.ask(&format!("try-receive {events}")), BUSY);
    main.go_on_opening();
    assert_eq!(push.ask(&format!("receive {events}")), "1");
    let after = push.ask("one-time keys");
    assert_eq!(after, (before - 1).to_string());

    assert_eq!(main.ask("receive nothing"), "0");
    assert_eq!(main.ask("one-time keys"), after);
}

#[test]
fn two_processes_opening_an_empty_store_make_one_device_identity() {
    let dir = scratch_dir("two-processes-empty-store");
    let mut main = StoreProcess::stopped_while_opening(&dir, "main");
    let mut push = StoreProcess::spawn(&dir, "push", false);

    let early = push.reply_within(PAST_A_LEASE);
    main.go_on_opening();
    assert_eq!(early.unwrap_or_else(|| push.reply()), OK);

    assert_eq!(main.ask("identity"), push.ask("identity"));
}

#[test]
fn a_token_refresh_keeps_other_processes_waiting() {
    let dir = scratch_dir("two-processes-refresh");
    let (mut main, mut push) = two_processes(&dir);

    assert_eq!(main.ask("try refresh"), HELD);
    assert_eq!(push.ask("try refresh"), BUSY);

    assert_eq!(main.ask("end refresh"), OK);
    assert_eq!(push.ask("try refresh"), HELD);
}

/// A key that can't get out for a while must not keep a notification from
/// reading what arrived meanwhile.
#[tokio::test(flavor = "multi_thread")]
async fn a_rate_limited_key_share_leaves_the_store_to_other_processes() {
    let dir = scratch_dir("two-processes-limited-share");
    let server = TestServer::start().await;
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    must(bob.outgoing.send_pending().await);
    let main = Arc::new(TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await);
    must(main.outgoing.send_pending().await);
    let mut push = StoreProcess::start(&dir, "push");
    let limited = Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow", "retry_after_ms": 60_000 }),
    );
    server.state().failures.push(("/sendToDevice/", limited));

    let sharing = main.clone();
    let share = tokio::spawn(async move {
        let users = [ALICE, BOB].into_iter().map(|user| must(user.try_into()));
        let content = must(Raw::new(&AnyMessageLikeEventContent::RoomMessage(
            RoomMessageEventContent::text_plain("limited"),
        )));
        let room = room_id!("!room:localhost");
        let settings = EncryptionSettings::default();
        let outgoing = &sharing.outgoing;
        let users = users.collect();
        let shared = outgoing.encrypt_for(room, &users, settings, "m.room.message", &content);
        shared.await.map(|_| ())
    });
    while server.requests.count("/sendToDevice/") == 0 {
        tokio::time::sleep(Duration::from_millis(5)).await;
    }

    assert_eq!(push.ask("try hold"), HELD);
    assert_eq!(push.ask("release"), OK);
    assert!(matches!(must(share.await), Err(CryptoError::Net(_))));
}
