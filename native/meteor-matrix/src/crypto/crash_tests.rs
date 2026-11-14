//! Kills a process at every crash point it passes while a real crypto store
//! takes in real Olm messages, and checks that each to-device event was
//! processed exactly once: no room key lost, none seen twice. What to kill is
//! enumerated from a dry run, so a new point is covered once a run reaches it.
//!
//! Each event here is the pre-key message of a new Olm session, which
//! `matrix-sdk-crypto` saves on its own ahead of the save with the room key
//! and the to-device token. Dying in between would leave a session ratcheted
//! past a message the server sends again, see
//! [`OlmStore::hold_sync_saves`](meteor_crypto_store::OlmStore::hold_sync_saves).

use super::{
    E2eeChanges, Holder, Round,
    test_server::{ALICE, BOB, ServerSnapshot, TestDevice, TestServer},
};
use crate::testing::{ScratchDir, Share, copy_tree, move_server, nth_of, scratch_dir};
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
    process::{Command, ExitStatus},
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
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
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
        .env(STAGE, stage.name());
    child
}

async fn finished(command: Command) -> ExitStatus {
    let mut child = must(crate::testing::spawn(
        command,
        crate::testing::Streams::quiet(),
    ));
    must(must(
        tokio::task::spawn_blocking(move || child.wait()).await,
    ))
}

#[derive(Clone, Debug)]
struct Kill {
    stage: Stage,
    point: String,
    passing: u32,
}

impl Kill {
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
/// kills while syncing, Alice's device as its upload left it and the server
/// with Bob's room keys for her. Every run starts from copies of these, the
/// same moment for the dry run and each kill, instead of setting up anew,
/// which would only repeat the same.
struct Start {
    server: TestServer,
    snapshot: ServerSnapshot,
    bob: ScratchDir,
    alice: ScratchDir,
    stage: Stage,
}

impl Start {
    async fn new(stage: Stage, upload_trace: Option<&Path>) -> Self {
        let server = TestServer::start().await;
        let bob = scratch_dir("crypto-crash-bob");
        let device = TestDevice::at(&bob, &server.url, BOB, "BOB", Holder::MainApp).await;
        must(device.outgoing.send_pending().await);
        let alice = scratch_dir("crypto-crash-alice");
        if stage == Stage::Sync {
            upload(&server, &alice, None, upload_trace).await;
            send_room_keys(&server, &device).await;
        }
        device.close().await;
        let snapshot = server.snapshot();
        Self {
            server,
            snapshot,
            bob,
            alice,
            stage,
        }
    }

    /// The server back at the start, with a copy of Alice's device in `dir`.
    async fn again(&mut self, dir: &Path) {
        self.server.restore(&self.snapshot).await;
        copy_tree(&self.alice, dir);
        move_server(dir, &self.snapshot.url, &self.server.url);
    }

    /// A copy of Bob's device, for the server [`Self::again`] left.
    async fn bob(&self) -> (TestDevice, ScratchDir) {
        let bob = scratch_dir("crypto-crash-bob");
        copy_tree(&self.bob, &bob);
        move_server(&bob, &self.snapshot.url, &self.server.url);
        let device = TestDevice::at(&bob, &self.server.url, BOB, "BOB", Holder::MainApp).await;
        (device, bob)
    }
}

/// Bob's room keys for Alice, which the server gives her one at a time.
async fn send_room_keys(server: &TestServer, bob: &TestDevice) {
    server.state().to_device_limit = Some(1);
    for room in 0..EVENTS {
        let room = must(RoomId::parse(format!("!room{room}:localhost")));
        bob.send_room_key(ALICE, &room).await;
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
    start.again(&dir).await;
    let server = &start.server;

    match start.stage {
        Stage::Sync => assert!(
            kill.is_none_or(|kill| kill.stage == Stage::Sync),
            "{context}"
        ),
        Stage::Upload => {
            upload(server, &dir, kill, upload_trace).await;
            let (bob, _bob_dir) = start.bob().await;
            send_room_keys(server, &bob).await;
            bob.close().await;
        }
    }
    run_stage(&dir, &server.url, Stage::Sync, kill, sync_trace).await;

    let log = fs::read_to_string(dir.join(LOG)).unwrap_or_default();
    let mut delivered: Vec<&str> = log.lines().collect();
    delivered.sort_unstable();
    let delivered_count = delivered.len();
    delivered.dedup();
    assert_eq!(delivered.len(), delivered_count, "{context}: {log}");

    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    assert!(!log.contains(UNDECRYPTABLE), "{context}: {log}");
    assert_eq!(alice.room_key_count().await, EVENTS, "{context}");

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

/// Its share of the kills of `stage`: every passing of every point.
async fn every_kill_of(stage: Stage, share: Share) {
    let (passed, mut start) = dry_run(stage).await;
    let kills = passed.into_iter().flat_map(|(point, count)| {
        (1..=count).map(move |passing| Kill {
            stage,
            point: point.clone(),
            passing,
        })
    });
    let mut kills = share.of(kills).peekable();
    assert!(
        kills.peek().is_some(),
        "{stage:?} has no kill for this share"
    );
    for kill in kills {
        scenario(&mut start, Some(&kill), (None, None)).await;
    }
}

macro_rules! every_kill_of {
    ($($name:ident: $stage:expr, $share:expr;)+) => {
        $(
            #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
            async fn $name() {
                every_kill_of($stage, $share).await;
            }
        )+
    };
}

every_kill_of! {
    a_crash_while_uploading_keys_loses_nothing_1_of_2: Stage::Upload, nth_of(1, 2);
    a_crash_while_uploading_keys_loses_nothing_2_of_2: Stage::Upload, nth_of(2, 2);
    a_crash_while_syncing_processes_each_event_exactly_once_1_of_4: Stage::Sync, nth_of(1, 4);
    a_crash_while_syncing_processes_each_event_exactly_once_2_of_4: Stage::Sync, nth_of(2, 4);
    a_crash_while_syncing_processes_each_event_exactly_once_3_of_4: Stage::Sync, nth_of(3, 4);
    a_crash_while_syncing_processes_each_event_exactly_once_4_of_4: Stage::Sync, nth_of(4, 4);
}
