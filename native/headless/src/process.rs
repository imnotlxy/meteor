//! What a command turns into: reading them from stdin, the limits on how many
//! run, the one gate they all start through, and the end of what still runs.

use crate::lines::{self, Command};
use crate::output::Output;
use futures_util::FutureExt;
use futures_util::future::BoxFuture;
use hub::headless::{self, ErrorCode, HubError};
use serde_json::{Value, json};
use std::io::BufRead;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex, PoisonError};
use tokio::runtime::Handle;
use tokio::sync::{OwnedSemaphorePermit, Semaphore, oneshot, watch};
use tokio::task::JoinSet;

/// Commands running at once. Past this, the process stops reading stdin.
pub const MAX_COMMANDS_IN_FLIGHT: usize = 64;

/// Why the process ends, and the `shutdown` command to answer if one asked.
pub struct Exit {
    pub shutdown_command: Option<u64>,
}

/// Turns a command into the line that answers it.
pub type Runner = Arc<dyn Fn(Command) -> BoxFuture<'static, String> + Send + Sync>;

/// The commands running now, and whether any more may start.
pub struct InFlight {
    handle: Handle,
    /// `None` once the process is closing, so that nothing slips in behind
    /// [`InFlight::abandon`].
    tasks: Mutex<Option<JoinSet<()>>>,
    closing: watch::Sender<bool>,
}

impl InFlight {
    pub fn new(handle: Handle) -> Arc<Self> {
        Arc::new(Self {
            handle,
            tasks: Mutex::new(Some(JoinSet::new())),
            closing: watch::Sender::new(false),
        })
    }

    /// `false` once the process is closing, and `work` never runs.
    fn spawn(&self, work: impl Future<Output = ()> + Send + 'static) -> bool {
        let mut tasks = self.tasks.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(tasks) = tasks.as_mut() else {
            return false;
        };
        while tasks.try_join_next().is_some() {}
        tasks.spawn_on(work, &self.handle);
        true
    }

    /// Lets no command start any more, cancels the running ones and returns
    /// once they are gone, with how many there were. A command drops its
    /// locks with its future, so that stopping an account can't wait for one.
    pub async fn abandon(&self) -> usize {
        let tasks = self
            .tasks
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        self.closing.send_replace(true);
        let Some(mut tasks) = tasks else {
            return 0;
        };
        while tasks.try_join_next().is_some() {}
        let abandoned = tasks.len();
        tasks.shutdown().await;
        abandoned
    }

    async fn closing(&self) {
        // The sender is `self`.
        let _ = self.closing.subscribe().wait_for(|closing| *closing).await;
    }
}

/// Where work waits for room in the output. Everything that answers goes
/// through here, so that it is the one place where a full queue stops work.
#[derive(Default)]
struct Gate {
    waiting: AtomicUsize,
    passed: AtomicU64,
    saturation_logged: AtomicBool,
    resumption_logged: AtomicBool,
}

impl Gate {
    /// Logs the first saturation only, because stderr may be a pipe as well
    /// and this runs on the runtime, which never waits for one for long.
    async fn pass(&self, output: &Arc<Output>) {
        let mut room = output.room();
        if (&mut room).now_or_never().is_none() {
            let waiting = self.waiting.fetch_add(1, Ordering::SeqCst) + 1;
            if waiting == MAX_COMMANDS_IN_FLIGHT
                && !self.saturation_logged.swap(true, Ordering::SeqCst)
            {
                eprintln!(
                    "meteor-headless: saturated after {} commands",
                    self.passed()
                );
            }
            room.await;
            let waiting = self.waiting.fetch_sub(1, Ordering::SeqCst);
            if waiting == MAX_COMMANDS_IN_FLIGHT
                && !self.resumption_logged.swap(true, Ordering::SeqCst)
            {
                eprintln!("meteor-headless: resumed after {} commands", self.passed());
            }
        }
        self.passed.fetch_add(1, Ordering::SeqCst);
    }

    fn passed(&self) -> u64 {
        self.passed.load(Ordering::SeqCst)
    }
}

/// What a line asks for, once it is past the gate.
enum Work {
    Rejected(String),
    Command(Command),
}

/// What reading commands needs.
pub struct Commands {
    pub output: Arc<Output>,
    pub handle: Handle,
    pub exits: Sender<Exit>,
    pub in_flight: Arc<InFlight>,
    pub stdin_hung_up: watch::Receiver<bool>,
    pub runner: Runner,
}

impl Commands {
    /// Reads and starts commands until `shutdown`, the end of stdin or the
    /// end of the process. A saturated process waits here, before it reads
    /// the next line.
    pub fn run(self, mut input: impl BufRead) {
        let slots = Arc::new(Semaphore::new(MAX_COMMANDS_IN_FLIGHT));
        let gate = Arc::new(Gate::default());
        let handle = self.handle.clone();
        let mut line = Vec::new();
        loop {
            let Some(slot) = handle.block_on(self.next_slot(&slots)) else {
                return;
            };
            line.clear();
            match input.read_until(b'\n', &mut line) {
                Ok(0) | Err(_) => {
                    self.exit(None);
                    return;
                }
                Ok(_) => {}
            }
            let work = match lines::read_command(line.trim_ascii()) {
                Ok(command) if command.cmd == "shutdown" => {
                    self.exit(Some(command.id));
                    return;
                }
                Ok(command) => Work::Command(command),
                Err(rejection) => Work::Rejected(rejection),
            };
            if !self.start(work, slot, &gate) {
                return;
            }
        }
    }

    /// A free slot, or `None` if the process ends. Lines that are there get
    /// read as long as there are slots; only a process that could not read
    /// them anyway goes by the hang-up instead of the end of its input.
    async fn next_slot(&self, slots: &Arc<Semaphore>) -> Option<OwnedSemaphorePermit> {
        let in_flight = self.in_flight.clone();
        let mut stdin_hung_up = self.stdin_hung_up.clone();
        tokio::select! {
            biased;
            () = in_flight.closing() => None,
            slot = slots.clone().acquire_owned() => slot.ok(),
            Ok(_) = stdin_hung_up.wait_for(|hung_up| *hung_up) => {
                self.exit(None);
                None
            }
        }
    }

    fn start(&self, work: Work, slot: OwnedSemaphorePermit, gate: &Arc<Gate>) -> bool {
        let output = self.output.clone();
        let runner = self.runner.clone();
        let gate = gate.clone();
        self.in_flight.spawn(async move {
            gate.pass(&output).await;
            let line = match work {
                Work::Rejected(line) => line,
                Work::Command(command) => runner(command).await,
            };
            output.push(line);
            drop(slot);
        })
    }

    fn exit(&self, shutdown_command: Option<u64>) {
        let _ = self.exits.send(Exit { shutdown_command });
    }
}

/// What the process does with a command.
pub fn runner() -> Runner {
    Arc::new(|command| Box::pin(run(command)))
}

async fn run(command: Command) -> String {
    let Command {
        id,
        cmd,
        account,
        args,
        payload,
    } = command;
    match cmd.as_str() {
        "timeline_snapshot" => lines::value_response(id, timeline_snapshot(account, &args)),
        "room_list" => {
            lines::value_response(id, headless::room_list(account).and_then(lines::rows))
        }
        "access_token" => lines::value_response(
            id,
            headless::access_token(account).map(|token| json!({ "accessToken": token })),
        ),
        "fetch_notification" => {
            lines::value_response(id, off_the_runtime(move || fetch_notification(&args)).await)
        }
        "notification_action" => lines::value_response(
            id,
            off_the_runtime(move || notification_action(&args)).await,
        ),
        "start_sync" => {
            lines::value_response(id, headless::start_sync(account).map(|()| Value::Null))
        }
        "stop_sync" => {
            let stopped = headless::stop_sync(account).await;
            lines::value_response(id, stopped.map(|()| Value::Null))
        }
        "create_key_backup" => {
            let created = headless::create_key_backup(account).await;
            lines::value_response(id, created.map(|()| Value::Null))
        }
        "upload_room_keys" => {
            let uploaded = headless::upload_room_keys(account).await;
            lines::value_response(id, uploaded.map(|()| Value::Null))
        }
        "download_room_keys" => {
            let downloaded = match required(&args, "roomId") {
                Ok(room_id) => headless::download_room_keys(account, room_id)
                    .await
                    .map(|imported| json!(imported)),
                Err(error) => Err(error),
            };
            lines::value_response(id, downloaded)
        }
        "wait_for_backup_key_request" => {
            let requested = headless::wait_for_backup_key_request(account).await;
            lines::value_response(id, requested.map(|()| Value::Null))
        }
        "login" => {
            let result = headless::command(account, cmd, args.to_string(), payload).await;
            let result = match result {
                Ok(output) => headless::device_published().await.map(|()| output),
                failed => failed,
            };
            lines::response(Some(id), result)
        }
        "send_message" => {
            let accepted = "send_message_accepted".to_owned();
            let result = headless::command(account, accepted, args.to_string(), payload).await;
            lines::response(Some(id), result)
        }
        _ => {
            let result = headless::command(account, cmd, args.to_string(), payload).await;
            lines::response(Some(id), result)
        }
    }
}

fn timeline_snapshot(account: Option<String>, args: &Value) -> Result<Value, HubError> {
    let key = required(args, "timelineKey")?;
    match headless::timeline_snapshot(account, key)? {
        Some(view) => lines::timeline(view),
        None => Ok(Value::Null),
    }
}

fn fetch_notification(args: &Value) -> Result<Value, HubError> {
    let notification = headless::fetch_notification(
        required(args, "dataDir")?,
        optional(args, "accountId"),
        required(args, "roomId")?,
        required(args, "eventId")?,
    )?;
    notification.map_or(Ok(Value::Null), |json| {
        serde_json::from_str(&json).map_err(|error| {
            HubError::new(
                ErrorCode::Unknown,
                format!("Unreadable notification: {error}"),
            )
        })
    })
}

fn notification_action(args: &Value) -> Result<Value, HubError> {
    let reply_sent = headless::notification_action(
        required(args, "dataDir")?,
        optional(args, "accountId"),
        required(args, "roomId")?,
        optional(args, "readUpTo"),
        optional(args, "reply"),
    )?;
    Ok(json!({ "replySent": reply_sent }))
}

fn required<'a>(args: &'a Value, name: &str) -> Result<&'a str, HubError> {
    optional(args, name).ok_or_else(|| HubError::invalid(format!("{name} is required")))
}

fn optional<'a>(args: &'a Value, name: &str) -> Option<&'a str> {
    args.get(name).and_then(Value::as_str)
}

/// Runs what blocks like a C entry point, so that other commands keep going
/// on the runtime meanwhile. Nothing can interrupt such a call: a command that
/// is abandoned leaves its thread behind, whose result goes nowhere, and the
/// thread ends with the process.
async fn off_the_runtime(
    work: impl FnOnce() -> Result<Value, HubError> + Send + 'static,
) -> Result<Value, HubError> {
    let (result, finished) = oneshot::channel();
    let started = std::thread::Builder::new()
        .name("headless-blocking".to_owned())
        .spawn(move || {
            let _ = result.send(work());
        });
    let abandoned = || HubError::new(ErrorCode::Unknown, "The blocking command died");
    match started {
        Ok(_) => finished.await.map_err(|_| abandoned())?,
        Err(_) => Err(abandoned()),
    }
}

#[cfg(test)]
mod tests {
    use super::{Commands, Exit, Gate, InFlight, MAX_COMMANDS_IN_FLIGHT, Runner, off_the_runtime};
    use crate::output::Output;
    use futures_util::FutureExt;
    use serde_json::Value;
    use std::io::Cursor;
    use std::sync::Arc;
    use std::sync::mpsc::{Receiver, channel};
    use tokio::runtime::Handle;
    use tokio::sync::{mpsc, watch};

    /// Commands that start, say so, and then never end by themselves. Each
    /// holds a clone of the `Arc`, which goes when the command is cancelled.
    fn hanging_runner() -> (Runner, mpsc::UnboundedReceiver<u64>, Arc<()>) {
        let (started, starts) = mpsc::unbounded_channel();
        let alive = Arc::new(());
        let held = alive.clone();
        let runner: Runner = Arc::new(move |command| {
            let started = started.clone();
            let held = held.clone();
            Box::pin(async move {
                let _ = started.send(command.id);
                let _held = held;
                std::future::pending::<String>().await
            })
        });
        (runner, starts, alive)
    }

    struct Reader {
        in_flight: Arc<InFlight>,
        hang_up: watch::Sender<bool>,
        exits: Receiver<Exit>,
    }

    fn read_lines(count: u64, runner: Runner) -> Reader {
        let input: String = (1..=count)
            .map(|id| format!("{{\"id\":{id},\"cmd\":\"x\"}}\n"))
            .collect();
        let (exits, exit) = channel();
        let in_flight = InFlight::new(Handle::current());
        let hang_up = watch::Sender::new(false);
        let commands = Commands {
            output: Output::new(1024),
            handle: Handle::current(),
            exits,
            in_flight: in_flight.clone(),
            stdin_hung_up: hang_up.subscribe(),
            runner,
        };
        std::thread::spawn(move || commands.run(Cursor::new(input)));
        Reader {
            in_flight,
            hang_up,
            exits: exit,
        }
    }

    async fn all_slots_taken(starts: &mut mpsc::UnboundedReceiver<u64>) {
        for _ in 0..MAX_COMMANDS_IN_FLIGHT {
            assert!(starts.recv().await.is_some());
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn abandoning_cancels_what_runs_and_lets_nothing_start() {
        let (runner, mut starts, alive) = hanging_runner();
        let reader = read_lines(MAX_COMMANDS_IN_FLIGHT as u64 + 1, runner);
        all_slots_taken(&mut starts).await;

        assert_eq!(reader.in_flight.abandon().await, MAX_COMMANDS_IN_FLIGHT);

        assert!(Arc::strong_count(&alive) <= 2, "only the runner holds it");
        assert!(!reader.in_flight.spawn(async {}));
        assert!(starts.try_recv().is_err());
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_hang_up_ends_a_reader_that_found_no_slot() {
        let (runner, mut starts, _alive) = hanging_runner();
        let reader = read_lines(MAX_COMMANDS_IN_FLIGHT as u64 + 1, runner);
        all_slots_taken(&mut starts).await;

        reader.hang_up.send_replace(true);

        let exit = reader.exits.recv();
        assert!(exit.is_ok_and(|exit| exit.shutdown_command.is_none()));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn lines_that_are_there_are_read_after_a_hang_up_while_there_are_slots() {
        let (runner, mut starts, _alive) = hanging_runner();
        let (exits, exit) = channel();
        let in_flight = InFlight::new(Handle::current());
        let commands = Commands {
            output: Output::new(1024),
            handle: Handle::current(),
            exits,
            in_flight: in_flight.clone(),
            stdin_hung_up: watch::Sender::new(true).subscribe(),
            runner,
        };
        let input = "{\"id\":1,\"cmd\":\"x\"}\n{\"id\":2,\"cmd\":\"x\"}\n";
        std::thread::spawn(move || commands.run(Cursor::new(input)));

        let mut started = [starts.recv().await, starts.recv().await];
        started.sort();
        assert_eq!(started, [Some(1), Some(2)]);
        assert!(exit.recv().is_ok());
        in_flight.abandon().await;
    }

    #[tokio::test]
    async fn the_gate_stays_shut_until_the_queue_has_room() {
        let output = Output::new(1);
        output.push("waiting for the client".to_owned());
        let gate = Gate::default();
        let mut passing = Box::pin(gate.pass(&output));
        assert!((&mut passing).now_or_never().is_none());

        let writer = output.start_writer(Vec::new(), || {});
        assert!(writer.is_ok());

        passing.await;
        assert_eq!(gate.passed(), 1);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_blocking_command_does_not_hold_up_the_end() {
        let in_flight = InFlight::new(Handle::current());
        let (entered, blocked) = tokio::sync::oneshot::channel();
        let (release, stay) = channel::<()>();
        in_flight.spawn(async move {
            let _ = off_the_runtime(move || {
                let _ = entered.send(());
                let _ = stay.recv();
                Ok(Value::Null)
            })
            .await;
        });
        assert!(blocked.await.is_ok());

        assert_eq!(in_flight.abandon().await, 1);

        drop(release);
    }
}
