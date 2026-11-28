//! Kills a real account at every crash point it passes while sending, picks it
//! up in a new process, and has another device read what the room got: all
//! that was accepted, each of it once. What to kill is enumerated from a dry
//! run, so a new point is covered once a run reaches it.

use super::{
    OutgoingMentions, OutgoingText, RoomMessages, SendOutcome, SendTarget, queue::SendQueue,
    request::QueuedRequest,
};
use crate::{
    accounts::{AccountManager, PasswordLogin, SyncPolicy},
    crypto::{
        Holder, Round,
        test_server::{ALICE, BOB, RoomEvent, ServerSnapshot, SyncSeen, TestDevice, TestServer},
    },
    ops::mark_room_as_read,
    runtime::{
        MatrixRuntime,
        testing::{Heards, SessionEnder, member, new_room},
    },
    testing::{ALL, ScratchDir, Share, copy_tree, move_server, nth_of, scratch_dir},
};
use matrix_sdk_crypto::{
    DecryptionSettings, TrustRequirement, types::events::room::encrypted::EncryptedEvent,
};
use meteor_faults::POINTS;
use meteor_store::SendStage;
use meteor_sync::ROOMS_CONNECTION;
use ruma::{RoomId, room_id, serde::Raw};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    env,
    fs::{self, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
    process::{Command, ExitStatus},
    sync::Arc,
};
use tokio::sync::broadcast::error::RecvError;

const DIR: &str = "METEOR_SEND_CRASH_DIR";
const URL: &str = "METEOR_SEND_CRASH_URL";
const STAGE: &str = "METEOR_SEND_CRASH_STAGE";
const ROOM: &str = "!room:localhost";
const WORKING: &str = "!working:localhost";
const RESUMED: &str = "!resumed:localhost";
const ACCEPTED: &str = "accepted.log";
const MESSAGES: [&str; 3] = ["one", "two", "three"];
const REACTION: &str = "reaction";
const REDACTION: &str = "redaction";
const WORK: &str = "work";
const OVERLAPPING_WORK: &str = "overlapping work";
const SETUP: &str = "setup";
const CHANGING_ITS_MIND: &str = "changing its mind";
const DRAIN: &str = "drain";
const LEFT_IN_QUEUE: &str = "left in queue.log";
const TAKEN_BACK: &str = "taken back";
const CANCELLED: &str = "cancelled";
const TOGGLED: &str = "🔁";
const WANTED_AGAIN: &str = "wanted again";
const READ: &str = "read";
const READ_RESUMED: &str = "read resumed";
const READ_PROGRESS: &str = "read progress";

fn room() -> &'static RoomId {
    room_id!("!room:localhost")
}

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn text(body: &str) -> OutgoingText {
    OutgoingText {
        body: body.to_owned(),
        formatted_body: None,
        mentions: OutgoingMentions::default(),
        is_emote: false,
    }
}

/// Says that the user saw this go in: from here on it may not get lost.
fn accepted(dir: &Path, what: &str) {
    let log = OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join(ACCEPTED));
    must(writeln!(must(log), "{what}"));
}

async fn sent(
    queue: &SendQueue,
    messages: &RoomMessages,
    dir: &Path,
    body: &str,
) -> ruma::OwnedEventId {
    let target = SendTarget::room(room().to_owned());
    let mut updates = queue.subscribe();
    let txn_id = must(messages.send_text(&target, text(body), None).await);
    accepted(dir, body);
    loop {
        match must(queue.outcome(&mut updates, &txn_id).await) {
            SendOutcome::Sent(event_id) => return event_id,
            SendOutcome::Waiting => {}
            other => panic!("{body}: {other:?}"),
        }
    }
}

/// Returns with every row at the server.
async fn drained(queue: &SendQueue) {
    let mut updates = queue.subscribe();
    loop {
        let rows = must(queue.store().read(|tx| tx.all_sends()).await);
        assert!(
            !rows.iter().any(|row| row.stage == SendStage::Failed),
            "{rows:?}"
        );
        if rows.iter().all(|row| row.stage == SendStage::Sent) {
            return;
        }
        match updates.recv().await {
            Ok(_) | Err(RecvError::Lagged(_)) => {}
            Err(RecvError::Closed) => panic!("the queue went away"),
        }
    }
}

/// One row on its way at a time says exactly what a kill leaves to send again.
/// Overlapping, the reaction's lane and the messages' lane can each be anywhere
/// when the other one gets killed.
async fn work(messages: &RoomMessages, dir: &Path, overlapping: bool) {
    let queue = messages.queue().clone();
    let target = SendTarget::room(room().to_owned());
    let first = sent(&queue, messages, dir, MESSAGES[0]).await;
    must(messages.toggle_reaction(&target, &first, "👍", None).await);
    accepted(dir, REACTION);
    if !overlapping {
        drained(&queue).await;
    }
    let second = sent(&queue, messages, dir, MESSAGES[1]).await;
    must(messages.delete_message(&target, &second).await);
    accepted(dir, REDACTION);
    sent(&queue, messages, dir, MESSAGES[2]).await;
}

/// Goes back on what it asked for in each way there is, so that a kill can
/// come between intent and what the store and the server know of it.
async fn change_its_mind(messages: &RoomMessages, dir: &Path) {
    let queue = messages.queue().clone();
    let target = SendTarget::room(room().to_owned());
    let first = sent(&queue, messages, dir, MESSAGES[0]).await;

    let mut updates = queue.subscribe();
    let taken_back = messages.send_text(&target, text(TAKEN_BACK), None).await;
    let taken_back = must(taken_back);
    while !matches!(
        must(queue.outcome(&mut updates, &taken_back).await),
        SendOutcome::Sent(_)
    ) {}
    must(messages.discard(&taken_back).await);
    accepted(dir, &format!("gone {TAKEN_BACK}"));

    must(
        messages
            .toggle_reaction(&target, &first, TOGGLED, None)
            .await,
    );
    drained(&queue).await;
    must(
        messages
            .toggle_reaction(&target, &first, TOGGLED, None)
            .await,
    );
    must(
        messages
            .toggle_reaction(&target, &first, TOGGLED, None)
            .await,
    );
    accepted(dir, WANTED_AGAIN);

    let cancelled = must(messages.send_text(&target, text(CANCELLED), None).await);
    must(messages.discard(&cancelled).await);
    accepted(dir, &format!("gone {CANCELLED}"));

    let deleted = sent(&queue, messages, dir, MESSAGES[1]).await;
    must(messages.delete_message(&target, &deleted).await);
    accepted(dir, &format!("gone {}", MESSAGES[1]));
    sent(&queue, messages, dir, MESSAGES[2]).await;
}

/// What the child process runs: the account as the app runs it.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "the workload of the crash tests, run by them in a child process"]
async fn send_crash_workload() {
    let Some(dir) = env::var_os(DIR).map(PathBuf::from) else {
        return;
    };
    let heard = Arc::new(Heards::default());
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let manager = AccountManager::new(heard.clone(), runtime, SyncPolicy::ForegroundOnly);
    manager.configure(dir.clone()).await;
    let account = match manager.foreground() {
        Some(account) => account,
        None => {
            let login = PasswordLogin {
                homeserver_url: must(env::var(URL)),
                username: "alice".to_owned(),
                password: "alice-pass".to_owned(),
                device_id: None,
                expected_user_id: None,
            };
            must(manager.password_login(&manager.issue(None), login).await);
            match manager.foreground() {
                Some(account) => account,
                None => panic!("no account is running"),
            }
        }
    };
    heard.until_listed(ROOM).await;
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let messages = RoomMessages::new(session.clone());
    let stage = must(env::var(STAGE));
    match stage.as_str() {
        WORK | OVERLAPPING_WORK | CHANGING_ITS_MIND => heard.until_listed(WORKING).await,
        DRAIN => heard.until_listed(RESUMED).await,
        _ => {}
    }
    match stage.as_str() {
        DRAIN | SETUP => {}
        READ => {
            let unread = || session.rooms.read_position(room().to_owned());
            while must(unread().await).unread_latest().is_none() {
                tokio::task::yield_now().await;
            }
            must(mark_room_as_read(&account, ROOM).await);
        }
        READ_PROGRESS => {
            let unread = || session.rooms.read_position(room().to_owned());
            let latest = loop {
                match must(unread().await).unread_latest() {
                    Some(latest) => break latest.clone(),
                    None => tokio::task::yield_now().await,
                }
            };
            must(
                session
                    .timelines
                    .mark_read_up_to(room(), latest, false, true)
                    .await,
            );
        }
        READ_RESUMED => {
            while !must(session.rooms.rooms_with_pending_reads().await).is_empty() {
                tokio::task::yield_now().await;
            }
        }
        CHANGING_ITS_MIND => change_its_mind(&messages, &dir).await,
        _ => work(&messages, &dir, stage == OVERLAPPING_WORK).await,
    }
    drained(&session.send).await;
    let rows = must(session.send.store().read(|tx| tx.all_sends()).await);
    let left = rows
        .iter()
        .filter_map(|row| QueuedRequest::of(row).ok()?.sent_as);
    let left: Vec<String> = left.map(|event_id| event_id.to_string()).collect();
    must(fs::write(dir.join(LEFT_IN_QUEUE), left.join("\n")));
    manager.shutdown().await;
}

fn child(dir: &Path, url: &str, stage: &str) -> Command {
    let mut child = Command::new(must(env::current_exe()));
    child
        .args([
            "--exact",
            "send::crash_tests::send_crash_workload",
            "--ignored",
            "--nocapture",
        ])
        .env(DIR, dir)
        .env(URL, url)
        .env(STAGE, stage);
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

fn room_arrives(server: &TestServer) {
    rooms_arrive(server, json!({}));
}

fn rooms_arrive(server: &TestServer, mut rooms: Value) {
    let members = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
    ];
    rooms[ROOM] = new_room(members.clone(), true);
    let mut state = server.state();
    state.members.insert(ROOM.to_owned(), members);
    state.room_responses.push_back(json!({ "rooms": rooms }));
}

fn only_alice_in() -> Value {
    new_room(vec![member(ALICE, "join", None)], false)
}

/// What the account that works gets from sync: an answer with nothing in it,
/// of which it keeps the position alone, and then its rooms. The workload
/// starts once the second room shows, so each run makes that commit once and
/// at the same place, for the kills at a commit to find. And one of them
/// comes before the commit of the rooms, where the position kept is all that
/// says the answer was ever taken in.
fn work_arrives(server: &TestServer) {
    server.state().room_responses.push_back(json!({}));
    rooms_arrive(server, json!({ WORKING: only_alice_in() }));
}

/// What the account gets that picks up the work: as its second room shows,
/// it has asked the rooms connection from where it stands.
fn the_resumed_arrives(server: &TestServer) {
    rooms_arrive(server, json!({ RESUMED: only_alice_in() }));
}

/// The positions the rooms connection asked from, in turn.
fn rooms_asked_from(syncs: &[SyncSeen]) -> impl Iterator<Item = Option<&str>> {
    let rooms = syncs.iter();
    let rooms = rooms.filter(|sync| sync.connection == ROOMS_CONNECTION);
    rooms.map(|sync| sync.pos.as_deref())
}

/// The server counts its positions up.
fn count_of(pos: &str) -> u64 {
    must(pos.trim_start_matches("pos-").parse())
}

/// How far the server's record of syncs goes, to tell the requests of the
/// next process from those before it.
fn syncs_so_far(server: &TestServer) -> usize {
    server.state().syncs.len()
}

/// The run that was not killed took the answer with nothing in it and asked
/// on from its position, which it does once that is committed: the commit is
/// among those the kills are counted from.
fn assert_kept_the_quiet_position(server: &TestServer, resumed_at: usize) {
    let state = server.state();
    let [quiet] = state.quiet_room_responses.as_slice() else {
        panic!("{:?}", state.quiet_room_responses);
    };
    let working = &state.syncs[..resumed_at];
    let asked_on = rooms_asked_from(working).filter(|pos| *pos == Some(quiet));
    assert_eq!(asked_on.count(), 1, "{working:?}");
}

/// A position asked from is a position kept: the process that picks up asks
/// from there or from further on, whatever the answer it stood for brought,
/// and be it nothing.
fn assert_resumed_where_it_stood(server: &TestServer, resumed_at: usize, kill: Option<&str>) {
    let syncs = server.state().syncs.clone();
    let (before, resumed) = syncs.split_at(resumed_at);
    let stood_at = rooms_asked_from(before).last().flatten();
    let Some(resumed_from) = rooms_asked_from(resumed).next() else {
        panic!("{kill:?}: the rooms connection did not ask");
    };
    assert!(
        resumed_from.map(count_of) >= stood_at.map(count_of),
        "{kill:?} resumed from {resumed_from:?} after {stood_at:?}"
    );
}

async fn read_as(bob: &TestDevice, event: &RoomEvent) -> Value {
    let raw = must(Raw::new(&event.as_synced())).cast_unchecked::<EncryptedEvent>();
    let settings = DecryptionSettings {
        sender_device_trust_requirement: TrustRequirement::Untrusted,
    };
    let machine = bob.driver.machine();
    let decrypted = machine.decrypt_room_event(&raw, room(), &settings).await;
    must(must(decrypted).event.deserialize_as_unchecked())
}

/// One round of Bob's with the account gone. The server answers it at once:
/// with nothing sent to him, it would hold his round as it held the
/// account's.
async fn takes_in_what_came(server: &TestServer, bob: &TestDevice) {
    server.state().sync_waits_as_asked = false;
    let mut sync = bob.e2ee_sync().await;
    let Round::Applied(_) = must(sync.round().await) else {
        panic!("the round failed");
    };
}

/// Counts what the room got, by what the user would call it.
async fn what_bob_sees(server: &TestServer, bob: &TestDevice) -> BTreeMap<String, usize> {
    takes_in_what_came(server, bob).await;
    let events = server.state().room_events.clone();
    let mut seen = BTreeMap::new();
    for event in events {
        let name = match event.event_type.as_str() {
            "m.room.encrypted" => {
                let read = read_as(bob, &event).await;
                read["content"]["body"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned()
            }
            "m.reaction" => REACTION.to_owned(),
            "m.room.redaction" => REDACTION.to_owned(),
            other => panic!("{other} went out: {event:?}"),
        };
        *seen.entry(name).or_insert(0) += 1;
    }
    seen
}

/// `kill` is `<point>:<passing>`. Returns the transactions that came twice.
async fn scenario(stage: &str, kill: Option<&str>, trace: Option<&Path>) -> usize {
    let server = TestServer::start().await;
    server.state().sync_waits_as_asked = true;
    let dir = scratch_dir("send-crash");
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    must(bob.outgoing.send_pending().await);

    work_arrives(&server);
    let mut working = child(&dir, &server.url, stage);
    if let Some(trace) = trace {
        working.env("METEOR_CRASH_TRACE", trace);
    }
    if let Some(kill) = kill {
        working.env("METEOR_CRASH_AT", kill);
    }
    let status = finished(working).await;
    if kill.is_some() {
        assert!(
            crate::testing::died_at_crash_point(status),
            "{kill:?}: {status}"
        );
    } else {
        assert!(status.success(), "{status}");
    }

    let resumed_at = syncs_so_far(&server);
    the_resumed_arrives(&server);
    let status = finished(child(&dir, &server.url, DRAIN)).await;
    assert!(status.success(), "after {kill:?}: {status}");
    if kill.is_none() {
        assert_kept_the_quiet_position(&server, resumed_at);
    }
    assert_resumed_where_it_stood(&server, resumed_at, kill);

    let seen = what_bob_sees(&server, &bob).await;
    let log = fs::read_to_string(dir.join(ACCEPTED)).unwrap_or_default();
    for what in log.lines() {
        assert!(seen.contains_key(what), "{kill:?} lost {what}: {seen:?}");
    }
    assert!(seen.values().all(|count| *count == 1), "{kill:?}: {seen:?}");

    let order: Vec<String> = {
        let events = server.state().room_events.clone();
        let mut bodies = Vec::new();
        for event in events.iter().filter(|e| e.event_type == "m.room.encrypted") {
            let read = read_as(&bob, event).await;
            bodies.push(
                read["content"]["body"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned(),
            );
        }
        bodies
    };
    let expected: Vec<String> = MESSAGES
        .iter()
        .filter(|body| seen.contains_key(**body))
        .map(|body| (*body).to_owned())
        .collect();
    assert_eq!(order, expected, "{kill:?}");

    let puts = server.requests.count("/send/") + server.requests.count("/redact/");
    puts - server.state().room_events.len()
}

/// The messages of the room as Bob reads them, in order.
async fn messages_on_server(server: &TestServer, bob: &TestDevice) -> Vec<(String, RoomEvent)> {
    let events = server.state().room_events.clone();
    let mut messages = Vec::new();
    for event in events {
        if event.event_type == "m.room.encrypted" {
            let read = read_as(bob, &event).await;
            let body = read["content"]["body"].as_str().unwrap_or_default();
            messages.push((body.to_owned(), event));
        }
    }
    messages
}

async fn event_of(server: &TestServer, bob: &TestDevice, body: &str) -> Option<RoomEvent> {
    let messages = messages_on_server(server, bob).await.into_iter();
    messages
        .into_iter()
        .find(|(read, _)| read == body)
        .map(|(_, event)| event)
}

fn redacted(server: &TestServer, event_id: &str) -> bool {
    let events = server.state().room_events.clone();
    events
        .iter()
        .any(|event| event.content["redacts"] == event_id)
}

/// A message on the server is still the queue's, or has its redaction: what
/// took it out of the queue can't have lost that.
async fn assert_taken_back(
    server: &TestServer,
    bob: &TestDevice,
    dir: &Path,
    body: &str,
    kill: Option<&str>,
) {
    let log = fs::read_to_string(dir.join(ACCEPTED)).unwrap_or_default();
    let left = must(fs::read_to_string(dir.join(LEFT_IN_QUEUE)));
    let Some(event) = event_of(server, bob, body).await else {
        return;
    };
    let is_gone = redacted(server, &event.event_id);
    let is_left = left.lines().any(|line| line == event.event_id);
    assert!(is_gone || is_left, "{kill:?}: {body}");
    let was_promised = log.lines().any(|line| line == format!("gone {body}"));
    assert!(is_gone || !was_promised, "{kill:?}: {body}");
}

/// How many reactions of the key are on the server and not redacted.
fn live_reactions(server: &TestServer, key: &str) -> usize {
    let events = server.state().room_events.clone();
    let reactions = events.iter().filter(|event| {
        event.event_type == "m.reaction" && event.content["m.relates_to"]["key"] == key
    });
    reactions
        .filter(|event| !redacted(server, &event.event_id))
        .count()
}

/// Where each run of a change of mind starts: Bob's device and the server
/// with his keys, and Alice's account as signing in left it, if it did. Every
/// run starts from copies of these, the same moment for the dry run and each
/// kill, instead of setting up anew, which would only repeat the same.
struct Start {
    server: TestServer,
    snapshot: ServerSnapshot,
    bob: ScratchDir,
    alice: ScratchDir,
}

impl Start {
    async fn new(after_setup: bool) -> Self {
        let server = TestServer::start().await;
        server.state().sync_waits_as_asked = true;
        let bob = scratch_dir("send-crash-mind-bob");
        let device = TestDevice::at(&bob, &server.url, BOB, "BOB", Holder::MainApp).await;
        must(device.outgoing.send_pending().await);
        device.close().await;
        let alice = scratch_dir("send-crash-mind-alice");
        if after_setup {
            room_arrives(&server);
            let status = finished(child(&alice, &server.url, SETUP)).await;
            assert!(status.success(), "{status}");
        }
        let snapshot = server.snapshot();
        Self {
            server,
            snapshot,
            bob,
            alice,
        }
    }

    /// The server back at the start, with copies of Bob's device and of
    /// Alice's account in `dir`.
    async fn again(&mut self, dir: &Path) -> (&TestServer, TestDevice, ScratchDir) {
        self.server.restore(&self.snapshot).await;
        copy_tree(&self.alice, dir);
        move_server(dir, &self.snapshot.url, &self.server.url);
        let bob = scratch_dir("send-crash-mind-bob");
        copy_tree(&self.bob, &bob);
        move_server(&bob, &self.snapshot.url, &self.server.url);
        let device = TestDevice::at(&bob, &self.server.url, BOB, "BOB", Holder::MainApp).await;
        (&self.server, device, bob)
    }
}

/// Whatever gets killed: nothing asked for is lost, and nothing taken back is
/// left behind. A child that finishes before its `kill` is fine: how often a
/// point is passed depends on what sync does.
async fn changing_its_mind_survives(start: &mut Start, kill: Option<&str>, trace: Option<&Path>) {
    let dir = scratch_dir("send-crash-mind");
    let (server, bob, _bob_dir) = start.again(&dir).await;

    work_arrives(server);
    let mut working = child(&dir, &server.url, CHANGING_ITS_MIND);
    if let Some(trace) = trace {
        working.env("METEOR_CRASH_TRACE", trace);
    }
    if let Some(kill) = kill {
        working.env("METEOR_CRASH_AT", kill);
    }
    let status = finished(working).await;
    assert!(
        status.success() || crate::testing::died_at_crash_point(status),
        "{kill:?}: {status}"
    );

    let resumed_at = syncs_so_far(server);
    the_resumed_arrives(server);
    let status = finished(child(&dir, &server.url, DRAIN)).await;
    assert!(status.success(), "after {kill:?}: {status}");
    if kill.is_none() {
        assert_kept_the_quiet_position(server, resumed_at);
    }
    assert_resumed_where_it_stood(server, resumed_at, kill);

    takes_in_what_came(server, &bob).await;
    let log = fs::read_to_string(dir.join(ACCEPTED)).unwrap_or_default();
    let bodies: Vec<String> = messages_on_server(server, &bob)
        .await
        .into_iter()
        .map(|(body, _)| body)
        .collect();
    let unique: BTreeSet<&String> = bodies.iter().collect();
    assert_eq!(unique.len(), bodies.len(), "{kill:?}: {bodies:?}");
    for body in MESSAGES.iter().chain([&TAKEN_BACK]) {
        let was_accepted = log.lines().any(|line| line == *body);
        assert!(
            !was_accepted || bodies.iter().any(|read| read == body),
            "{kill:?} lost {body}"
        );
    }
    let in_order: Vec<&&str> = MESSAGES
        .iter()
        .filter(|m| bodies.iter().any(|b| b == **m))
        .collect();
    let on_server: Vec<&String> = bodies
        .iter()
        .filter(|b| MESSAGES.contains(&b.as_str()))
        .collect();
    assert_eq!(on_server.len(), in_order.len(), "{kill:?}");
    assert!(
        on_server
            .iter()
            .zip(&in_order)
            .all(|(read, wanted)| read.as_str() == **wanted),
        "{kill:?}: {bodies:?}"
    );
    assert_taken_back(server, &bob, &dir, TAKEN_BACK, kill).await;
    assert_taken_back(server, &bob, &dir, CANCELLED, kill).await;
    assert_taken_back(server, &bob, &dir, MESSAGES[1], kill).await;
    if log.lines().any(|line| line == WANTED_AGAIN) {
        assert_eq!(live_reactions(server, TOGGLED), 1, "{kill:?}");
    }
    assert!(live_reactions(server, TOGGLED) <= 1, "{kill:?}");
    bob.close().await;
}

/// Its share of the passings of `point`, with the account signed in or
/// signing in.
async fn every_kill_of_a_change_of_mind(point: &str, after_setup: bool, share: Share) {
    let mut start = Start::new(after_setup).await;
    let dir = scratch_dir("send-crash-mind-trace");
    let trace = dir.join("trace");
    changing_its_mind_survives(&mut start, None, Some(&trace)).await;
    let count = passings(&trace, point);
    let mut kills = share.of(1..=count).peekable();
    assert!(
        kills.peek().is_some(),
        "the workload must reach {point} often enough for this share: {count}"
    );
    for passing in kills {
        let kill = format!("{point}:{passing}");
        changing_its_mind_survives(&mut start, Some(&kill), None).await;
    }
}

fn passings(trace: &Path, point: &str) -> u32 {
    let lines = must(fs::read_to_string(trace));
    let count = lines.lines().filter(|line| *line == point).count();
    must(u32::try_from(count))
}

/// Every passing of `point`, and how many transactions went out again.
async fn every_kill_at(point: &str) -> usize {
    every_kill_during(WORK, point).await
}

async fn every_kill_during(stage: &str, point: &str) -> usize {
    let dir = scratch_dir("send-crash-trace");
    let trace = dir.join("trace");
    assert_eq!(scenario(stage, None, Some(&trace)).await, 0);
    let count = passings(&trace, point);
    assert!(count > 0, "the workload must reach {point}");
    let mut sent_again = 0;
    for passing in 1..=count {
        let kill = format!("{point}:{passing}");
        sent_again += scenario(stage, Some(&kill), None).await;
    }
    sent_again
}

#[test]
fn each_send_point_has_its_test() {
    let covered = [
        "send.enqueue.after",
        "send.key_share.after",
        "send.put.before",
        "send.put.after",
        "send.sent.before",
        "send.sent.after",
        "send.discard.after",
    ];
    let declared: Vec<&str> = POINTS
        .iter()
        .copied()
        .filter(|point| point.starts_with("send."))
        .collect();
    assert_eq!(declared, covered);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_before_the_receipt_sends_it_on_the_next_start() {
    let server = TestServer::start().await;
    server.state().sync_waits_as_asked = true;
    let dir = scratch_dir("read-crash");
    let message = json!({
        "type": "m.room.message",
        "sender": BOB,
        "event_id": "$read",
        "origin_server_ts": 10,
        "content": { "msgtype": "m.text", "body": "read this" },
    });
    let joined = new_room(vec![member(ALICE, "join", None)], false);
    let more = json!({ "timeline": [message] });
    {
        let mut state = server.state();
        let responses = &mut state.room_responses;
        responses.push_back(json!({ "rooms": { ROOM: joined } }));
        responses.push_back(json!({ "rooms": { ROOM: more } }));
    }

    let mut reading = child(&dir, &server.url, READ);
    reading.env("METEOR_CRASH_AT", "read.receipt.before:1");
    let status = finished(reading).await;

    assert!(crate::testing::died_at_crash_point(status), "{status}");
    assert_eq!(server.requests.count("/receipt/"), 0);

    room_arrives(&server);
    let status = finished(child(&dir, &server.url, READ_RESUMED)).await;

    assert!(status.success(), "{status}");
    assert_eq!(server.requests.count("/receipt/m.read/"), 1);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_before_read_progress_goes_out_sends_it_on_the_next_start() {
    let server = TestServer::start().await;
    server.state().sync_waits_as_asked = true;
    let dir = scratch_dir("read-progress-crash");
    let message = json!({
        "type": "m.room.message",
        "sender": BOB,
        "event_id": "$read",
        "origin_server_ts": 10,
        "content": { "msgtype": "m.text", "body": "read this" },
    });
    let joined = new_room(vec![member(ALICE, "join", None)], false);
    let more = json!({ "timeline": [message] });
    {
        let mut state = server.state();
        let responses = &mut state.room_responses;
        responses.push_back(json!({ "rooms": { ROOM: joined } }));
        responses.push_back(json!({ "rooms": { ROOM: more } }));
    }

    let mut reading = child(&dir, &server.url, READ_PROGRESS);
    reading.env("METEOR_CRASH_AT", "read.progress.before:1");
    let status = finished(reading).await;

    assert!(crate::testing::died_at_crash_point(status), "{status}");
    assert_eq!(server.requests.count("/receipt/"), 0);

    room_arrives(&server);
    let status = finished(child(&dir, &server.url, READ_RESUMED)).await;

    assert!(status.success(), "{status}");
    assert_eq!(server.requests.count("/receipt/m.fully_read/"), 1);
    assert_eq!(server.requests.count("/receipt/m.read/"), 1);
}

/// The server took it all in, and the store says it has yet to hear: what the
/// next sync echoes is what tells them apart.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_after_read_progress_went_out_sends_nothing_again() {
    let server = TestServer::start().await;
    server.state().sync_waits_as_asked = true;
    let dir = scratch_dir("read-progress-sent-crash");
    let message = json!({
        "type": "m.room.message",
        "sender": BOB,
        "event_id": "$read",
        "origin_server_ts": 10,
        "content": { "msgtype": "m.text", "body": "read this" },
    });
    let joined = new_room(vec![member(ALICE, "join", None)], false);
    let more = json!({ "timeline": [message] });
    {
        let mut state = server.state();
        let responses = &mut state.room_responses;
        responses.push_back(json!({ "rooms": { ROOM: joined } }));
        responses.push_back(json!({ "rooms": { ROOM: more } }));
    }

    let mut reading = child(&dir, &server.url, READ_PROGRESS);
    reading.env("METEOR_CRASH_AT", "read.progress.after:1");
    let status = finished(reading).await;

    assert!(crate::testing::died_at_crash_point(status), "{status}");
    assert_eq!(server.requests.count("/receipt/m.fully_read/"), 1);
    assert_eq!(server.requests.count("/receipt/m.read/"), 1);

    let echo = json!({
        "receipts": { "rooms": { ROOM: {
            "type": "m.receipt",
            "content": { "$read": { "m.read": { ALICE: { "ts": 1, "thread_id": "main" } } } },
        } } },
        "account_data": { "rooms": { ROOM: [
            { "type": "m.fully_read", "content": { "event_id": "$read" } },
        ] } },
    });
    server
        .state()
        .room_responses
        .push_back(json!({ "rooms": { ROOM: { "timeline": [] } }, "extensions": echo }));
    let status = finished(child(&dir, &server.url, READ_RESUMED)).await;

    assert!(status.success(), "{status}");
    assert_eq!(server.requests.count("/receipt/m.fully_read/"), 1);
    assert_eq!(server.requests.count("/receipt/m.read/"), 1);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_after_queueing_loses_nothing() {
    every_kill_at("send.enqueue.after").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_after_sharing_a_key_leaves_every_message_readable() {
    every_kill_at("send.key_share.after").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_before_the_put_sends_once() {
    assert_eq!(every_kill_at("send.put.before").await, 0);
}

/// The transaction goes out again here, encrypted anew for the message, and
/// the server's answer for the first one has to be enough.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_after_the_put_sends_the_same_transaction_again() {
    assert!(every_kill_at("send.put.after").await > 0);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_before_marking_sends_the_same_transaction_again() {
    assert!(every_kill_at("send.sent.before").await > 0);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_after_marking_sends_nothing_again() {
    assert_eq!(every_kill_at("send.sent.after").await, 0);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_before_the_put_with_both_lanes_at_work_loses_and_doubles_nothing() {
    every_kill_during(OVERLAPPING_WORK, "send.put.before").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_after_the_put_with_both_lanes_at_work_loses_and_doubles_nothing() {
    every_kill_during(OVERLAPPING_WORK, "send.put.after").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_crash_after_marking_with_both_lanes_at_work_loses_and_doubles_nothing() {
    every_kill_during(OVERLAPPING_WORK, "send.sent.after").await;
}

macro_rules! every_kill_of_a_change_of_mind {
    ($($name:ident: $point:literal, $after_setup:literal, $share:expr;)+) => {
        $(
            #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
            async fn $name() {
                every_kill_of_a_change_of_mind($point, $after_setup, $share).await;
            }
        )+
    };
}

every_kill_of_a_change_of_mind! {
    change_of_mind_killed_after_queueing: "send.enqueue.after", true, ALL;
    change_of_mind_killed_after_a_key_share: "send.key_share.after", true, ALL;
    change_of_mind_killed_before_a_put: "send.put.before", true, ALL;
    change_of_mind_killed_after_a_put: "send.put.after", true, ALL;
    change_of_mind_killed_before_marking: "send.sent.before", true, ALL;
    change_of_mind_killed_after_marking: "send.sent.after", true, ALL;
    change_of_mind_killed_after_a_discard: "send.discard.after", true, ALL;
    change_of_mind_killed_before_a_commit_1_of_3: "store.commit.before", true, nth_of(1, 3);
    change_of_mind_killed_before_a_commit_2_of_3: "store.commit.before", true, nth_of(2, 3);
    change_of_mind_killed_before_a_commit_3_of_3: "store.commit.before", true, nth_of(3, 3);
    change_of_mind_killed_after_a_commit_1_of_3: "store.commit.after", true, nth_of(1, 3);
    change_of_mind_killed_after_a_commit_2_of_3: "store.commit.after", true, nth_of(2, 3);
    change_of_mind_killed_after_a_commit_3_of_3: "store.commit.after", true, nth_of(3, 3);
    change_of_mind_killed_before_a_crypto_save_1_of_2: "crypto.save.before", true, nth_of(1, 2);
    change_of_mind_killed_before_a_crypto_save_2_of_2: "crypto.save.before", true, nth_of(2, 2);
    change_of_mind_killed_after_a_crypto_save_1_of_2: "crypto.save.after", true, nth_of(1, 2);
    change_of_mind_killed_after_a_crypto_save_2_of_2: "crypto.save.after", true, nth_of(2, 2);
    change_of_mind_killed_before_saving_the_account: "crypto.account.save.before", true, ALL;
    change_of_mind_killed_after_saving_the_account: "crypto.account.save.after", true, ALL;
    change_of_mind_killed_before_writing_the_session: "net.session.write.before", false, ALL;
    change_of_mind_killed_after_writing_the_session: "net.session.write.after", false, ALL;
}
