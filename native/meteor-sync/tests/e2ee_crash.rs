//! The e2ee connection across crashes, against a model that keeps apart what
//! is stored in different places: the position, the crypto store's to-device
//! token and the events still to be delivered. The stores of the real runtime
//! come with T8 and T12; this pins down what the engine owes them.

mod common;

use common::{Random, TestResult, e2ee_connection};
use meteor_sync::{
    Connection, Generation, Outgoing, Recovery, RequestInput, SyncBatch, SyncFailure,
    tape::{ReplayStep, Tape, TapeConnection, TapeEntry},
};
use ruma::{api::client::sync::sync_events::v5, events::AnyToDeviceEvent, serde::Raw};
use serde_json::json;

/// To-device events go by `since` alone and are deleted once a request
/// acknowledges them; the position plays no part in that.
#[derive(Default)]
struct Server {
    queued: Vec<u64>,
    last_event: u64,
    last_pos: u64,
    known_positions: Vec<String>,
}

impl Server {
    fn enqueue(&mut self) {
        self.last_event += 1;
        self.queued.push(self.last_event);
    }

    fn knows(&self, outgoing: &Outgoing) -> bool {
        outgoing
            .request
            .pos
            .as_ref()
            .is_none_or(|pos| self.known_positions.contains(pos))
    }

    fn answer(&mut self, outgoing: &Outgoing) -> Result<v5::Response, serde_json::Error> {
        let since = outgoing.request.extensions.to_device.since.as_deref();
        let acknowledged: u64 = since.and_then(|since| since.parse().ok()).unwrap_or(0);
        self.queued.retain(|event| *event > acknowledged);

        self.last_pos += 1;
        let pos = format!("pos-{}", self.last_pos);
        self.known_positions.push(pos.clone());
        let mut to_device = v5::response::ToDevice::default();
        to_device.next_batch = self
            .queued
            .last()
            .copied()
            .unwrap_or(acknowledged)
            .to_string();
        to_device.events = self
            .queued
            .iter()
            .map(|event| to_device_event(*event))
            .collect::<Result<_, _>>()?;

        let mut response = v5::Response::new(pos);
        response.extensions.to_device = Some(to_device);
        Ok(response)
    }
}

fn to_device_event(event: u64) -> Result<Raw<AnyToDeviceEvent>, serde_json::Error> {
    Ok(Raw::new(&json!({ "type": "m.dummy", "sender": "@a:b", "seq": event }))?.cast_unchecked())
}

/// What survives a crash.
#[derive(Default)]
struct Device {
    pos: Option<String>,
    since: Option<String>,
    /// Goes with `since`, in the same crypto store transaction.
    delivered: Vec<u64>,
    /// New sessions the device was told to mark its users dirty for.
    new_sessions: u32,
}

impl Device {
    fn input(&self) -> RequestInput {
        RequestInput {
            to_device_since: self.since.clone(),
            ..RequestInput::default()
        }
    }

    fn save_crypto(&mut self, batch: &SyncBatch) -> Result<(), serde_json::Error> {
        for event in &batch.encryption.to_device_events {
            if let Some(event) = event.get_field::<u64>("seq")? {
                self.delivered.push(event);
            }
        }
        self.since
            .clone_from(&batch.encryption.to_device_next_batch);
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Crash {
    Never,
    BeforeCryptoSave,
    BetweenCryptoAndPosition,
    BeforeCommit,
}

const CRASHES: [Crash; 4] = [
    Crash::Never,
    Crash::BeforeCryptoSave,
    Crash::BetweenCryptoAndPosition,
    Crash::BeforeCommit,
];

struct Run {
    server: Server,
    device: Device,
    connection: Connection,
    generation: Generation,
}

impl Run {
    fn new() -> Self {
        Self {
            server: Server::default(),
            device: Device::default(),
            connection: e2ee_connection(None),
            generation: Generation::default(),
        }
    }

    fn restart(&mut self) {
        self.generation = self.generation.next();
        self.connection = Connection::e2ee(self.device.pos.clone(), self.generation);
    }

    /// One exchange in the order the runtime stores things in.
    fn turn(&mut self, crash: Crash) -> TestResult {
        let outgoing = self.connection.next_request(self.device.input())?;
        assert_eq!(outgoing.request.pos, self.device.pos);
        assert_eq!(
            outgoing.request.extensions.to_device.since,
            self.device.since
        );
        if outgoing.starts_new_session() {
            self.device.new_sessions += 1;
        }

        if !self.server.knows(&outgoing) {
            let recovery = self
                .connection
                .on_failure(outgoing.token, SyncFailure::UnknownPos)?;
            assert_eq!(recovery, Recovery::ResetConnection);
            self.device.pos = None;
            return Ok(());
        }

        let response = self.server.answer(&outgoing)?;
        let batch = self.connection.on_response(outgoing.token, response)?;
        if crash == Crash::BeforeCryptoSave {
            self.restart();
            return Ok(());
        }
        self.device.save_crypto(&batch)?;
        if crash == Crash::BetweenCryptoAndPosition {
            self.restart();
            return Ok(());
        }
        self.device.pos = Some(batch.pos.clone());
        if crash == Crash::BeforeCommit {
            self.restart();
            return Ok(());
        }
        self.connection.commit(batch.id())?;
        Ok(())
    }

    fn drain(&mut self) -> TestResult {
        self.turn(Crash::Never)?;
        self.turn(Crash::Never)
    }

    fn assert_every_event_arrived_once(&self) {
        let every_event: Vec<u64> = (1..=self.server.last_event).collect();
        assert_eq!(self.device.delivered, every_event);
    }
}

#[test]
fn every_crash_point_delivers_each_event_exactly_once() -> TestResult {
    for crash in CRASHES {
        let mut run = Run::new();
        run.turn(Crash::Never)?;
        run.server.enqueue();
        run.server.enqueue();

        run.turn(crash)?;
        run.drain()?;

        run.assert_every_event_arrived_once();
    }
    Ok(())
}

#[test]
fn a_crash_before_the_crypto_save_gets_the_events_again() -> TestResult {
    let mut run = Run::new();
    run.server.enqueue();

    run.turn(Crash::BeforeCryptoSave)?;
    assert!(run.device.delivered.is_empty());
    assert_eq!(run.device.since, None);

    run.turn(Crash::Never)?;
    assert_eq!(run.device.delivered, [1]);
    Ok(())
}

#[test]
fn a_crash_after_the_crypto_save_repeats_the_position_but_not_the_events() -> TestResult {
    let mut run = Run::new();
    run.turn(Crash::Never)?;
    let old_pos = run.device.pos.clone();
    run.server.enqueue();

    run.turn(Crash::BetweenCryptoAndPosition)?;
    assert_eq!(run.device.pos, old_pos);
    assert_eq!(run.device.since.as_deref(), Some("1"));

    let outgoing = run.connection.next_request(run.device.input())?;
    assert_eq!(outgoing.request.pos, old_pos);
    assert_eq!(
        outgoing.request.extensions.to_device.since.as_deref(),
        Some("1")
    );
    let response = run.server.answer(&outgoing)?;
    let batch = run.connection.on_response(outgoing.token, response)?;
    assert!(batch.encryption.to_device_events.is_empty());
    Ok(())
}

#[test]
fn a_position_the_server_forgot_costs_no_events_and_restarts_the_session() -> TestResult {
    let mut run = Run::new();
    run.turn(Crash::Never)?;
    run.server.enqueue();
    run.turn(Crash::Never)?;
    run.server.enqueue();
    run.server.known_positions.clear();
    let sessions = run.device.new_sessions;

    run.drain()?;

    assert_eq!(run.device.new_sessions, sessions + 1);
    run.assert_every_event_arrived_once();
    Ok(())
}

#[test]
fn any_mix_of_crashes_and_forgotten_positions_delivers_each_event_exactly_once() -> TestResult {
    for seed in 0..300 {
        let mut random = Random::new(seed);
        let mut run = Run::new();
        for _ in 0..200 {
            for _ in 0..random.below(3) {
                run.server.enqueue();
            }
            if random.below(20) == 0 {
                run.server.known_positions.clear();
            }
            run.turn(CRASHES[random.below(CRASHES.len())])?;
        }
        run.drain()?;
        run.drain()?;

        run.assert_every_event_arrived_once();
    }
    Ok(())
}

/// The batches a recorded e2ee run cuts up, against values written by hand.
#[test]
fn a_tape_across_a_crash_splits_its_batches_as_expected() -> TestResult {
    let request = |since: Option<&str>| TapeEntry::Request {
        to_device_since: since.map(str::to_owned),
        quiet_for_ms: 0,
        sent: None,
    };
    let response = |pos: &str, next_batch: &str, events: serde_json::Value| TapeEntry::Response {
        body: json!({
            "pos": pos,
            "extensions": { "to_device": { "next_batch": next_batch, "events": events } },
        }),
    };
    let event = json!({ "type": "m.dummy", "sender": "@a:b", "content": {} });
    let mut tape = Tape::new(TapeConnection::E2ee, Some("1".to_owned()));
    tape.entries = vec![
        request(Some("5")),
        response("2", "6", json!([event])),
        TapeEntry::Restart {
            pos: Some("1".to_owned()),
        },
        request(Some("6")),
        response("3", "6", json!([])),
        TapeEntry::Commit,
    ];

    let steps = tape.replay()?;

    let mut requests = Vec::new();
    let mut batches = Vec::new();
    for step in steps {
        match step {
            ReplayStep::Request(request) => requests.push(request),
            ReplayStep::Batch(batch) => batches.push(batch),
            other => panic!("{other:?}"),
        }
    }
    let [first_request, second_request] = requests.as_slice() else {
        panic!("two requests");
    };
    assert!(first_request.query.contains("pos=1"));
    assert!(
        second_request.query.contains("pos=1"),
        "the position is repeated"
    );
    assert_eq!(first_request.body["extensions"]["to_device"]["since"], "5");
    assert_eq!(second_request.body["extensions"]["to_device"]["since"], "6");

    let [first, second] = batches.as_slice() else {
        panic!("two batches");
    };
    assert_eq!(first.pos, "2");
    assert_eq!(first.encryption.to_device_events.len(), 1);
    assert_eq!(first.encryption.to_device_next_batch.as_deref(), Some("6"));
    assert_eq!(second.pos, "3");
    assert!(second.encryption.to_device_events.is_empty());
    assert_eq!(second.encryption.to_device_next_batch.as_deref(), Some("6"));
    Ok(())
}
