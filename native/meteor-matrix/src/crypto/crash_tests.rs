//! Kills a process at every crash point it passes while a real crypto store
//! takes in real Olm messages, and checks that each to-device event was
//! processed exactly once: no room key lost, none seen twice. What to kill is
//! enumerated from a dry run, so a new point is covered once a run reaches it.
//!
//! So this doesn't hold for every to-device event: `matrix-sdk-crypto` has a
//! window that loses one, on `main` as well, see
//! [`Kill::interrupts_a_new_olm_session`]. There the check is that the loss
//! stays at that one event.

use super::{
    E2eeChanges, Holder, Round,
    test_server::{ALICE, BOB, ServerSnapshot, TestDevice, TestServer},
};
use crate::testing::{ScratchDir, copy_tree, move_server, scratch_dir};
use matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent;
use meteor_faults::POINTS;
use ruma::RoomId;
use std::{
    collections::BTreeMap,
    env,
    fs::{self, OpenOptions},
    io::Write,
    os::unix::process::ExitStatusExt,
    path::{Path, PathBuf},
    process::{Command, ExitStatus, Stdio},
};

const DIR: &str = "METEOR_CRYPTO_CRASH_DIR";
const URL: &str = "METEOR_CRYPTO_CRASH_URL";
const STAGE: &str = "METEOR_CRYPTO_CRASH_STAGE";
const EVENTS: usize = 3;
const SIGKILL: i32 = 9;
const LOG: &str = "events.log";
const UNDECRYPTABLE: &str = "undecryptable";
const ROOM_KEY: &str = "room-key";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Stage {
    /// A new device putting its keys on the server.
    Upload,
    /// Taking in what others sent, up to the last acknowledgement.
    Sync,
}

impl Stage {
    fn name(self) -> &'static str {
        match self {
            Self::Upload => "upload",
            Self::Sync => "sync",
        }
    }
}

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn log_changes(dir: &Path, changes: &E2eeChanges) {
    let mut log = must(
        OpenOptions::new()
            .create(true)
            .append(true)
            .open(dir.join(LOG)),
    );
    for event in &changes.to_device_events {
        if matches!(event, ProcessedToDeviceEvent::UnableToDecrypt { .. }) {
            must(writeln!(log, "{UNDECRYPTABLE}"));
        }
    }
    for key in &changes.room_keys {
        must(writeln!(log, "{ROOM_KEY} {}", key.session_id));
    }
}

/// What the child process runs. It does as the real runtime does: rounds, with
/// the outgoing requests they bring up sent in between.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "the workload of the crash tests, run by them in a child process"]
async fn crash_workload() {
    let Some(dir) = env::var_os(DIR).map(PathBuf::from) else {
        return;
    };
    let url = must(env::var(URL));
    let device = TestDevice::at(&dir, &url, ALICE, "ALICE", Holder::MainApp).await;
    must(device.outgoing.send_pending().await);
    if must(env::var(STAGE)) != Stage::Sync.name() {
        must(
            device
                .driver
                .bootstrap_cross_signing_if_needed(&device.net, &device.outgoing, None)
                .await,
        );
        return;
    }

    let mut sync = device.e2ee_sync().await;
    let last_token = format!("token-{EVENTS}");
    loop {
        let token = must(device.driver.machine().store().next_batch_token().await);
        let acknowledges_the_last = token.as_deref() == Some(last_token.as_str());
        let Round::Applied(changes) = must(sync.round().await) else {
            panic!("the round failed");
        };
        log_changes(&dir, &changes);
        must(device.outgoing.send_pending().await);
        if acknowledges_the_last {
            return;
        }
    }
}

fn child(dir: &Path, url: &str, stage: Stage) -> Command {
    let mut child = Command::new(must(env::current_exe()));
    child
        .args([
            "--exact",
            "crypto::crash_tests::crash_workload",
            "--ignored",
            "--nocapture",
        ])
        .env(DIR, dir)
        .env(URL, url)
        .env(STAGE, stage.name())
        .stdout(Stdio::null());
    child
}

async fn finished(mut command: Command) -> ExitStatus {
    must(must(
        tokio::task::spawn_blocking(move || command.status()).await,
    ))
}

#[derive(Clone, Debug)]
struct Kill {
    stage: Stage,
    point: String,
    passing: u32,
}

impl Kill {
    /// A defect of `matrix-sdk-crypto` that `main` has too: it saves a new
    /// inbound Olm session the moment it decrypted its pre-key message, ahead
    /// of the save that holds the room key and the to-device token. Dying in
    /// between leaves a session ratcheted past a message the server sends
    /// again, which can then never be decrypted. Being a session of seconds
    /// ago, it isn't replaced either: `-crypto` unwedges only sessions older
    /// than an hour. The two kills are the ones around that gap in the first
    /// round.
    fn interrupts_a_new_olm_session(&self) -> bool {
        self.stage == Stage::Sync
            && matches!(
                (self.point.as_str(), self.passing),
                ("crypto.save.after", 1) | ("crypto.save.before", 2)
            )
    }

    /// Whether the token moved on while the position did not.
    fn leaves_the_position_behind_the_token(&self) -> bool {
        self.point == "crypto.sync.pos.before" && self.passing as usize <= EVENTS
    }

    fn at(&self, stage: Stage) -> Option<String> {
        (self.stage == stage).then(|| format!("{}:{}", self.point, self.passing))
    }
}

/// Runs `stage` to its end, through the kill if it has one.
async fn run_stage(dir: &Path, url: &str, stage: Stage, kill: Option<&Kill>, trace: Option<&Path>) {
    if let Some(at) = kill.and_then(|kill| kill.at(stage)) {
        let mut killed = child(dir, url, stage);
        killed.env("METEOR_CRASH_AT", &at);
        let status = finished(killed).await;
        assert_eq!(status.signal(), Some(SIGKILL), "{at}: {status}");
    }
    let mut command = child(dir, url, stage);
    if let Some(trace) = trace {
        command.env("METEOR_CRASH_TRACE", trace);
    }
    let status = finished(command).await;
    assert!(status.success(), "{stage:?} after {kill:?}: {status}");
}

/// Where each run starts: Bob's device with its keys on the server, and for
/// kills while syncing, Alice's device as its upload left it. Every run starts
/// from copies of these, the same moment for the dry run and each kill,
/// instead of setting up anew, which would only repeat the same.
struct Start {
    server: TestServer,
    snapshot: ServerSnapshot,
    bob: ScratchDir,
    alice: ScratchDir,
    uploaded: bool,
}

impl Start {
    async fn new(stage: Stage, upload_trace: Option<&Path>) -> Self {
        let server = TestServer::start().await;
        let bob = scratch_dir("crypto-crash-bob");
        let device = TestDevice::at(&bob, &server.url, BOB, "BOB", Holder::MainApp).await;
        must(device.outgoing.send_pending().await);
        device.close().await;
        let alice = scratch_dir("crypto-crash-alice");
        let uploaded = stage == Stage::Sync;
        if uploaded {
            upload(&server, &alice, None, upload_trace).await;
        }
        let snapshot = server.snapshot();
        Self {
            server,
            snapshot,
            bob,
            alice,
            uploaded,
        }
    }

    /// The server back at the start, with copies of Bob's device and of
    /// Alice's in `dir`.
    async fn again(&mut self, dir: &Path) -> (&TestServer, TestDevice, ScratchDir) {
        self.server.restore(&self.snapshot).await;
        copy_tree(&self.alice, dir);
        move_server(dir, &self.snapshot.url, &self.server.url);
        let bob = scratch_dir("crypto-crash-bob");
        copy_tree(&self.bob, &bob);
        move_server(&bob, &self.snapshot.url, &self.server.url);
        let device = TestDevice::at(&bob, &self.server.url, BOB, "BOB", Holder::MainApp).await;
        (&self.server, device, bob)
    }
}

/// A new device putting its keys on the server, through the kill if there is
/// one: nothing of it may be lost or put there twice.
async fn upload(server: &TestServer, dir: &Path, kill: Option<&Kill>, trace: Option<&Path>) {
    let context = format!("{kill:?}");
    run_stage(dir, &server.url, Stage::Upload, kill, trace).await;
    assert_eq!(
        server.state().key_conflicts,
        Vec::<String>::new(),
        "{context}"
    );
    assert!(server.state().is_cross_signed(ALICE, "ALICE"), "{context}");
    assert_eq!(
        server.requests.count("/keys/device_signing/upload"),
        1,
        "{context}"
    );
}

/// One device's life from its first upload to having all of Bob's room keys.
async fn scenario(start: &mut Start, kill: Option<&Kill>, traces: (Option<&Path>, Option<&Path>)) {
    let context = format!("{kill:?}");
    let (upload_trace, sync_trace) = traces;
    let dir = scratch_dir("crypto-crash");
    let uploaded = start.uploaded;
    let (server, bob, _bob_dir) = start.again(&dir).await;

    if uploaded {
        assert!(
            kill.is_none_or(|kill| kill.stage == Stage::Sync),
            "{context}"
        );
    } else {
        upload(server, &dir, kill, upload_trace).await;
    }

    server.state().to_device_limit = Some(1);
    for room in 0..EVENTS {
        let room = must(RoomId::parse(format!("!room{room}:localhost")));
        bob.send_room_key(ALICE, &room).await;
    }
    run_stage(&dir, &server.url, Stage::Sync, kill, sync_trace).await;

    let log = fs::read_to_string(dir.join(LOG)).unwrap_or_default();
    let mut delivered: Vec<&str> = log.lines().collect();
    delivered.sort_unstable();
    let delivered_count = delivered.len();
    delivered.dedup();
    assert_eq!(delivered.len(), delivered_count, "{context}: {log}");

    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    if kill.is_some_and(Kill::interrupts_a_new_olm_session) {
        assert!(log.contains(UNDECRYPTABLE), "{context}: {log}");
        assert_eq!(alice.room_key_count().await, EVENTS - 1, "{context}");
    } else {
        assert!(!log.contains(UNDECRYPTABLE), "{context}: {log}");
        assert_eq!(alice.room_key_count().await, EVENTS, "{context}");
    }

    {
        let state = server.state();
        assert_eq!(state.unacknowledged(ALICE, "ALICE"), 0, "{context}");
        assert_eq!(state.key_conflicts, Vec::<String>::new(), "{context}");
        if kill.is_some_and(Kill::leaves_the_position_behind_the_token) {
            let same_pos_new_token = state
                .syncs
                .windows(2)
                .any(|seen| seen[0].pos == seen[1].pos && seen[0].since != seen[1].since);
            assert!(same_pos_new_token, "{context}: {:?}", state.syncs);
        }
    }
    alice.close().await;
    bob.close().await;
}

fn passings(trace: &Path) -> BTreeMap<String, u32> {
    let mut passings = BTreeMap::new();
    for point in must(fs::read_to_string(trace)).lines() {
        if point.starts_with("crypto.") {
            *passings.entry(point.to_owned()).or_insert(0) += 1;
        }
    }
    passings
}

/// A dry run's passings of `stage`, having checked that between them the two
/// stages reach every crypto point, and where each kill of it starts.
async fn dry_run(stage: Stage) -> (BTreeMap<String, u32>, Start) {
    let dir = scratch_dir("crypto-crash-trace");
    let upload = dir.join("upload");
    let sync = dir.join("sync");
    let mut start = Start::new(stage, Some(&upload)).await;
    scenario(&mut start, None, (Some(&upload), Some(&sync))).await;
    let upload = passings(&upload);
    let sync = passings(&sync);

    let mut reached: Vec<&str> = upload
        .keys()
        .chain(sync.keys())
        .map(String::as_str)
        .collect();
    reached.sort_unstable();
    reached.dedup();
    let mut declared: Vec<&str> = POINTS
        .iter()
        .copied()
        .filter(|point| point.starts_with("crypto."))
        .collect();
    declared.sort_unstable();
    assert_eq!(
        reached, declared,
        "the workload must reach every crypto point"
    );

    let passed = match stage {
        Stage::Upload => upload,
        Stage::Sync => sync,
    };
    (passed, start)
}

async fn every_kill_of(stage: Stage) {
    let (passed, mut start) = dry_run(stage).await;
    for (point, count) in passed {
        for passing in 1..=count {
            let kill = Kill {
                stage,
                point: point.clone(),
                passing,
            };
            scenario(&mut start, Some(&kill), (None, None)).await;
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_crash_while_uploading_keys_loses_nothing() {
    every_kill_of(Stage::Upload).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_crash_while_syncing_processes_each_event_exactly_once() {
    every_kill_of(Stage::Sync).await;
}
