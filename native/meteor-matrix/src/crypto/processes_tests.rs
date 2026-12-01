//! Two real processes on one crypto store, driven line by line over their
//! stdin: what one process must not do depends on what the other process
//! wrote to disk, which threads sharing a machine could not show.

use super::{
    CryptoDriver, CryptoError, HoldBack, Holder, OutgoingRequests, pause,
    test_server::{ALICE, BOB, NoRooms, TestDevice, TestServer, net_at},
};
use crate::testing::{Streams, scratch_dir, spawn};
use matrix_sdk_crypto::{
    DecryptionSettings, EncryptionSettings, EncryptionSyncChanges, OlmError, OlmMachine,
    TrustRequirement,
    vodozemac::{megolm::MegolmMessage, olm::Account},
};
use meteor_net::{Net, RefreshLock, SessionStore, testing::Route};
use ruma::{
    OwnedUserId,
    api::client::sync::sync_events::DeviceLists,
    events::room::message::RoomMessageEventContent,
    events::{AnyMessageLikeEventContent, AnyToDeviceEvent},
    owned_device_id, owned_user_id, room_id,
    serde::Raw,
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    env, fs,
    io::{BufRead, BufReader, Write},
    path::Path,
    process::{Child, ChildStdin, Command},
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
const REFUSED: &str = "refused";
const PROBE: &str = "fence-probe";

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
            .env(HOLDER, holder);
        if pause {
            command.env(PAUSE_AFTER_LOADING, "1");
        }
        let mut child = must(spawn(command, Streams::piped_in_and_out()));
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

    fn tell(&mut self, command: &str) {
        must(writeln!(self.stdin, "{command}"));
    }

    fn ask(&mut self, command: &str) -> String {
        self.tell(command);
        self.reply()
    }

    fn kill(&mut self) {
        must(self.child.kill());
        must(self.child.wait());
    }

    #[cfg(unix)]
    fn signal(&self, signal: &str) {
        let pid = self.child.id().to_string();
        let mut kill = Command::new("kill");
        kill.args([signal, &pid]);
        let sent = must(must(spawn(kill, Streams::default())).wait());
        assert!(sent.success());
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

fn net_with_lock_of(driver: &CryptoDriver, dir: &Path) -> Net {
    let store = SessionStore::at(dir.to_owned());
    let Some(stored) = store.read() else {
        panic!("no stored session");
    };
    let lock = Arc::new(driver.refresh_lock());
    must(Net::restore(
        stored,
        store,
        lock,
        meteor_net::AccountTasks::new(),
    ))
}

/// A server that hands out new tokens for each refresh, and holds back the
/// answer to the first.
#[cfg(unix)]
async fn refreshing_server(
    dir: &Path,
) -> (
    meteor_net::testing::HeldAnswers,
    meteor_net::testing::Requests,
) {
    use meteor_net::{
        SessionMeta, SessionTokens, StoredAuthSession, StoredSession, UserSession,
        testing::{HeldAnswers, scripted_server},
    };
    use std::sync::atomic::{AtomicUsize, Ordering};

    let held = HeldAnswers::default();
    let first_answer = held.clone();
    let refreshes = AtomicUsize::new(0);
    let (url, requests) = scripted_server(move |line, _, _| {
        if !line.contains("/refresh") {
            return Route::ok(json!({ "versions": ["v1.11"] }));
        }
        let refresh = refreshes.fetch_add(1, Ordering::Relaxed);
        let answer = Route::ok(json!({
            "access_token": format!("access-{refresh}"),
            "refresh_token": format!("refresh-{refresh}"),
        }));
        match refresh {
            0 => answer.held_by(&first_answer),
            _ => answer,
        }
    })
    .await;
    let written = SessionStore::at(dir.to_owned()).write(&StoredSession {
        homeserver_url: url,
        session: StoredAuthSession::Matrix(UserSession {
            meta: SessionMeta {
                user_id: owned_user_id!("@alice:localhost"),
                device_id: owned_device_id!("ALICE"),
            },
            tokens: SessionTokens {
                access_token: "access".to_owned(),
                refresh_token: Some("refresh".to_owned()),
                access_token_expiry: None,
            },
        }),
        replaced_tokens: None,
        refresh_in_flight: None,
    });
    must(written);
    (held, requests)
}

#[cfg(unix)]
fn stored_access_token(dir: &Path) -> Option<String> {
    let stored = SessionStore::at(dir.to_owned()).read()?;
    Some(stored.session.tokens().access_token.clone())
}

async fn share_with_bob(outgoing: &OutgoingRequests) -> Result<(), CryptoError> {
    let users = [ALICE, BOB].into_iter().map(|user| must(user.try_into()));
    let users = users.collect();
    let content = must(Raw::new(&AnyMessageLikeEventContent::RoomMessage(
        RoomMessageEventContent::text_plain("shared"),
    )));
    let settings = EncryptionSettings::default();
    outgoing
        .encrypt_for(
            room_id!("!room:localhost"),
            &users,
            settings,
            HoldBack::EveryChangedIdentity,
            "m.room.message",
            &content,
        )
        .await
        .map(|_| ())
}

async fn receive_with_token(
    machine: &OlmMachine,
    events: Vec<Raw<AnyToDeviceEvent>>,
    token: &str,
) -> Result<(), OlmError> {
    machine
        .receive_sync_changes_msc4186(
            EncryptionSyncChanges {
                to_device_events: events,
                changed_devices: &DeviceLists::new(),
                one_time_keys_counts: &BTreeMap::new(),
                unused_fallback_keys: None,
                next_batch_token: Some(token.to_owned()),
            },
            &DecryptionSettings {
                sender_device_trust_requirement: TrustRequirement::Untrusted,
            },
        )
        .await
        .map(|_| ())
}

/// Takes in to-device events the way a sync round does, and says how many
/// room keys they held.
pub(crate) async fn take_in(driver: &CryptoDriver, events: Vec<Raw<AnyToDeviceEvent>>) -> usize {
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
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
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
    let mut sharing = None;
    let mut marking = None;
    let mut refreshing = None;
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
            "read" => {
                let stored = must(driver.machine().store().get_custom_value(PROBE).await);
                String::from_utf8_lossy(&stored.unwrap_or_default()).into_owned()
            }
            "token" => {
                let token = must(driver.machine().store().next_batch_token().await);
                token.unwrap_or_default()
            }
            "lost" => driver.lost_turn().to_string(),
            "settle" => {
                guard = None;
                driver.outrun_settled().await;
                OK.to_owned()
            }
            "start refresh" => {
                let net = net_with_lock_of(&driver, Path::new(&dir));
                refreshing = Some(tokio::spawn(
                    async move { net.refresh_access_token().await },
                ));
                OK.to_owned()
            }
            "finish refresh" => {
                must(must(must(refreshing.take().ok_or("no refresh")).await));
                OK.to_owned()
            }
            "refresh" => {
                must(
                    net_with_lock_of(&driver, Path::new(&dir))
                        .refresh_access_token()
                        .await,
                );
                OK.to_owned()
            }
            "finish share" => {
                let (paused, share): (Arc<pause::Pause>, tokio::task::JoinHandle<_>) =
                    must(sharing.take().ok_or("no share under way"));
                paused.release();
                match must(share.await) {
                    Ok(()) => OK.to_owned(),
                    Err(CryptoError::Outrun) => REFUSED.to_owned(),
                    Err(error) => panic!("{error}"),
                }
            }
            "mark bob" => {
                let paused = pause::arm("crypto.devices.refresh");
                let marker = driver.clone();
                let mark = tokio::spawn(async move { marker.refresh_devices_of(&bob()).await });
                paused.until_arrived().await;
                marking = Some((paused, mark));
                PAUSED.to_owned()
            }
            "finish mark" => {
                let (paused, mark): (Arc<pause::Pause>, tokio::task::JoinHandle<_>) =
                    must(marking.take().ok_or("no mark under way"));
                paused.release();
                match must(mark.await) {
                    Ok(()) => OK.to_owned(),
                    Err(CryptoError::Outrun) => REFUSED.to_owned(),
                    Err(error) => panic!("{error}"),
                }
            }
            "mark bob again" => {
                must(driver.refresh_devices_of(&bob()).await);
                OK.to_owned()
            }
            "dirty" => {
                let guard = must(driver.guard().await);
                let tracked = must(guard.store().load_tracked_users().await);
                let dirty = tracked.into_iter().filter(|user| user.dirty);
                dirty.count().to_string()
            }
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
            "current" => must(driver.machine_is_current().await).to_string(),
            "identity" => driver.machine().identity_keys().curve25519.to_base64(),
            "one-time keys" => one_time_keys_stored(&driver).await.to_string(),
            "receive nothing" => take_in(&driver, Vec::new()).await.to_string(),
            other => match other.split_once(' ') {
                Some(("receive", path)) => take_in(&driver, events_in(path)).await.to_string(),
                Some(("save", value)) => {
                    let Some(held) = guard.as_ref() else {
                        panic!("no guard to save with");
                    };
                    let store = held.store();
                    match store.set_custom_value(PROBE, value.into()).await {
                        Ok(()) => OK.to_owned(),
                        Err(_) => REFUSED.to_owned(),
                    }
                }
                Some(("receive-held", events)) => {
                    let Some(held) = guard.as_ref() else {
                        panic!("no guard to receive with");
                    };
                    match receive_with_token(held, events_in(events), "of-the-old-turn").await {
                        Ok(()) => OK.to_owned(),
                        Err(_) => REFUSED.to_owned(),
                    }
                }
                Some(("receive-token", token)) => {
                    let held = must(driver.guard().await);
                    must(receive_with_token(&held, Vec::new(), token).await);
                    OK.to_owned()
                }
                Some(("share", url)) => {
                    let paused = pause::arm("crypto.key_share.sent");
                    let net = net_at(Path::new(&dir), url, ALICE, "ALICE");
                    let outgoing = OutgoingRequests::new(driver.clone(), net, Arc::new(NoRooms));
                    let share = tokio::spawn(async move { share_with_bob(&outgoing).await });
                    paused.until_arrived().await;
                    sharing = Some((paused, share));
                    PAUSED.to_owned()
                }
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

fn bob() -> BTreeSet<OwnedUserId> {
    BTreeSet::from([must(BOB.try_into())])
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
/// How iOS treats an app that goes to the background with a lease: the guard
/// it holds looks as good as ever when it wakes.
#[cfg(unix)]
#[test]
fn a_process_suspended_with_the_store_finds_out_it_lost_its_turn() {
    let dir = scratch_dir("two-processes-suspended");
    let (mut main, mut push) = two_processes(&dir);
    assert_eq!(main.ask("hold"), HELD);
    assert_eq!(main.ask("current"), "true");

    main.signal("-STOP");
    assert_eq!(push.ask("try hold"), HELD);
    assert_eq!(push.ask("release"), OK);
    main.signal("-CONT");

    assert_eq!(main.ask("current"), "false");
}

/// The first look at the store comes before the suspension, as nothing can
/// come after the last one: the commit itself has to refuse.
#[cfg(unix)]
#[test]
fn what_a_suspended_holder_saves_after_waking_up_is_refused() {
    let dir = scratch_dir("two-processes-fence");
    let (mut main, mut push) = two_processes(&dir);
    assert_eq!(main.ask("hold"), HELD);
    assert_eq!(main.ask("save main"), OK);

    main.signal("-STOP");
    assert_eq!(push.ask("try hold"), HELD);
    assert_eq!(push.ask("save push"), OK);
    assert_eq!(push.ask("release"), OK);
    main.signal("-CONT");

    assert_eq!(main.ask("save late"), REFUSED);
    assert_eq!(main.ask("read"), "push");
    assert_eq!(main.ask("lost"), "true");
}

/// Olm changes and the to-device token go together, so neither may get through
/// alone: the token would skip messages, the changes rewind what the other
/// process did. The machine that made them is replaced before it goes on.
#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_late_sync_answer_leaves_olm_state_and_token_of_the_new_holder() {
    let server = TestServer::start().await;
    let dir = scratch_dir("two-processes-late-answer");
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
    let (mut main, mut push) = two_processes(&dir);
    let before = must(main.ask("one-time keys").parse::<usize>());
    assert_eq!(main.ask("hold"), HELD);

    main.signal("-STOP");
    assert_eq!(push.ask(&format!("receive {events}")), "1");
    assert_eq!(push.ask("receive-token of-the-new-turn"), OK);
    assert_eq!(push.ask("release"), OK);
    main.signal("-CONT");

    assert_eq!(main.ask(&format!("receive-held {events}")), REFUSED);
    assert_eq!(main.ask("token"), "of-the-new-turn");
    assert_eq!(main.ask("settle"), OK);
    assert_eq!(main.ask("hold"), HELD);
    assert_eq!(main.ask("one-time keys"), (before - 1).to_string());
    assert_eq!(main.ask("save rebuilt"), OK);
}

/// A key share keeps its guard across the requests of the key, the longest
/// any guard is held over the network.
#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_key_share_outrun_while_sending_is_refused_and_says_so() {
    let dir = scratch_dir("two-processes-share-outrun");
    let server = TestServer::start().await;
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    must(bob.outgoing.send_pending().await);
    let main = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    must(main.outgoing.send_pending().await);
    drop(main);
    let (mut main, mut push) = two_processes(&dir);

    assert_eq!(main.ask(&format!("share {}", server.url)), PAUSED);
    main.signal("-STOP");
    assert_eq!(push.ask("hold"), HELD);
    assert_eq!(push.ask("save push"), OK);
    assert_eq!(push.ask("release"), OK);
    main.signal("-CONT");

    assert_eq!(main.ask("finish share"), REFUSED);
    assert_eq!(main.ask("read"), "push");
}

/// The machine only logs a dirty mark it could not write, so a caller told
/// nothing would go on to store the members as dealt with.
#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_device_refresh_outrun_says_so_and_goes_through_on_the_next_turn() {
    let dir = scratch_dir("two-processes-refresh-outrun");
    let server = TestServer::start().await;
    let bob_device = TestDevice::new(&server, BOB, "BOB").await;
    must(bob_device.outgoing.send_pending().await);
    let main = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    must(main.outgoing.send_pending().await);
    let everyone = bob();
    must(
        main.driver
            .follow_room_members(super::RoomMembersChange {
                is_encrypted: true,
                was_encrypted: false,
                changed: &everyone,
                active: &everyone,
            })
            .await,
    );
    must(main.outgoing.send_pending().await);
    drop(main);
    let (mut main, mut push) = two_processes(&dir);
    assert_eq!(main.ask("dirty"), "0");

    assert_eq!(main.ask("mark bob"), PAUSED);
    main.signal("-STOP");
    assert_eq!(push.ask("hold"), HELD);
    assert_eq!(push.ask("save push"), OK);
    assert_eq!(push.ask("release"), OK);
    main.signal("-CONT");

    assert_eq!(main.ask("finish mark"), REFUSED);
    assert_eq!(main.ask("settle"), OK);
    assert_eq!(main.ask("dirty"), "0");
    assert_eq!(main.ask("mark bob again"), OK);
    assert_eq!(main.ask("dirty"), "1");
}

/// The request of the suspended holder is out and its lease gone. What the
/// other process must not do is spend the same token on that.
#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_token_is_not_spent_again_while_its_suspended_process_may_go_on() {
    let dir = scratch_dir("two-processes-suspended-refresh");
    let (held, requests) = refreshing_server(&dir).await;
    let (mut main, mut push) = two_processes(&dir);

    assert_eq!(main.ask("start refresh"), OK);
    held.until_arrived().await;
    main.signal("-STOP");
    push.tell("refresh");

    assert_eq!(push.reply_within(PAST_A_LEASE), None);
    assert_eq!(requests.count("/refresh"), 1);
    main.signal("-CONT");
    held.release();

    assert_eq!(push.reply(), OK);
    assert_eq!(main.ask("finish refresh"), OK);
    assert_eq!(requests.count("/refresh"), 1);
    assert_eq!(stored_access_token(&dir).as_deref(), Some("access-0"));
}

/// With its process gone the flight can't go on, and the session must not end
/// with it: what the server issued for the token was never used.
#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_token_goes_out_again_once_its_process_is_known_to_be_dead() {
    let dir = scratch_dir("two-processes-killed-refresh");
    let (held, requests) = refreshing_server(&dir).await;
    let (mut main, mut push) = two_processes(&dir);

    assert_eq!(main.ask("start refresh"), OK);
    held.until_arrived().await;
    main.signal("-STOP");
    push.tell("refresh");
    assert_eq!(push.reply_within(PAST_A_LEASE), None);
    main.kill();

    assert_eq!(push.reply(), OK);
    assert_eq!(requests.count("/refresh"), 2);
    assert_eq!(stored_access_token(&dir).as_deref(), Some("access-1"));
}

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
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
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
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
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
        let shared = outgoing.encrypt_for(
            room,
            &users,
            settings,
            HoldBack::EveryChangedIdentity,
            "m.room.message",
            &content,
        );
        shared.await.map(|_| ())
    });
    while server.requests.count("/sendToDevice/") == 0 {
        tokio::time::sleep(Duration::from_millis(5)).await;
    }

    assert_eq!(push.ask("try hold"), HELD);
    assert_eq!(push.ask("release"), OK);
    assert!(matches!(must(share.await), Err(CryptoError::Net(_))));
}

/// A holder that was killed renews nothing any more. It is in the way until
/// the lease it last took or renewed runs out, to the millisecond, and that
/// is no later than a lease after it died.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_killed_holder_is_in_the_way_until_its_last_lease_ran_out_and_no_longer() {
    use super::{
        CryptoStoreAccess,
        driver_tests::{MovedClock, NEVER},
        lease_lock::LEASE_MS,
    };
    use meteor_crypto_store::{Clock, DATABASE_NAME, LOCK_KEY, SystemClock};

    let lease_in = |dir: &Path| -> (String, u64, u64) {
        let connection = must(rusqlite::Connection::open(dir.join(DATABASE_NAME)));
        must(connection.query_row(
            "SELECT holder, generation, expiration FROM lease_locks WHERE key = ?1",
            [LOCK_KEY],
            |row| {
                let expiration: f64 = row.get(2)?;
                Ok((row.get(0)?, row.get(1)?, expiration as u64))
            },
        ))
    };
    let dir = scratch_dir("killed-holder-lease");
    let mut main = StoreProcess::start(&dir, "main");
    assert_eq!(main.ask("hold"), HELD);

    main.kill();
    let dead_by = SystemClock.wall();
    let (holder, generation, expiration) = lease_in(&dir);
    assert_eq!(holder, "main");
    assert!(
        expiration <= dead_by + u64::from(LEASE_MS),
        "{expiration} is more than a lease after {dead_by}"
    );

    let clock = MovedClock::set(NEVER);
    clock.day_is_set_ahead_by(Duration::from_millis(expiration - 1 - clock.wall()));
    let push = must(
        CryptoStoreAccess::open(
            &dir,
            owned_user_id!("@alice:localhost"),
            owned_device_id!("ALICE"),
            Holder::Push,
        )
        .await,
    );
    assert!(must(push.lease_is_with_another().await));
    assert!(must(push.free_driver().await).is_none());
    clock.day_is_set_ahead_by(Duration::from_millis(1));

    assert!(!must(push.lease_is_with_another().await));
    let Some(taken) = must(push.free_driver().await) else {
        panic!("the lease of the killed holder ran out and push did not get it");
    };
    let guard = must(taken.guard().await);
    must(
        guard
            .store()
            .set_custom_value(PROBE, b"push".to_vec())
            .await,
    );
    let (holder, taken_generation, _) = lease_in(&dir);
    assert_eq!(
        (holder.as_str(), taken_generation),
        ("push", generation + 1)
    );
}
