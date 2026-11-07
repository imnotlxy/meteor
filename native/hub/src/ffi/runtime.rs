//! Glue between the Dart thread and the hub's tokio runtime: runtime lifetime,
//! task spawning from FFI entry points, and delivery through the Dart port.
//!
//! Wire format of every message posted to Dart (a Dart `List`):
//! - Command result: `[0, requestId, ok, error?, json?, bytes?, errorCode?]`
//! - Event:          `[1, name, json, accountId?]`, without an account for an
//!   event of the whole app
//!
//! Mirrored in `lib/services/native/meteor_native.dart`.

use super::events::emit_command_trouble;
use allo_isolate::{
    IntoDart, Isolate, ZeroCopyBuffer, ffi::DartCObject, ffi::DartPostCObjectFnType,
    store_dart_post_cobject,
};
#[cfg(feature = "headless")]
use futures_util::future::BoxFuture;
use meteor_dto::{AccountId, ErrorCode, HubError};
use meteor_net::RetryWatch;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, Ordering};
#[cfg(feature = "headless")]
use std::sync::{Arc, OnceLock};
use std::sync::{LazyLock, Mutex};
use tokio::runtime::{Builder, Handle};
use tokio_util::sync::CancellationToken;

const TAG_COMMAND_RESULT: i32 = 0;
const TAG_EVENT: i32 = 1;

static RUNTIME: Mutex<Option<Handle>> = Mutex::new(None);
static DART_PORT: Mutex<Option<Isolate>> = Mutex::new(None);
static PORT_GENERATION: AtomicU32 = AtomicU32::new(0);
/// Takes the place of the Dart port in `meteor-headless`.
#[cfg(feature = "headless")]
static LISTENER: OnceLock<Arc<dyn super::headless::Listener>> = OnceLock::new();

/// Payload of a successful command: an optional JSON document plus optional
/// raw bytes (for media), handed to Dart without an extra copy.
#[derive(Default)]
pub struct CommandOutput {
    pub json: Option<String>,
    pub bytes: Option<Vec<u8>>,
}

#[allow(
    dead_code,
    reason = "the domains use these as their commands are ported"
)]
impl CommandOutput {
    pub fn json<T: serde::Serialize>(value: &T) -> Result<Self, HubError> {
        serde_json::to_string(value)
            .map(|json| Self {
                json: Some(json),
                bytes: None,
            })
            .map_err(|error| {
                HubError::new(
                    ErrorCode::Unknown,
                    format!("Failed to encode response: {error}"),
                )
            })
    }

    /// A result that is JSON already.
    pub fn encoded_json(json: String) -> Self {
        Self {
            json: Some(json),
            bytes: None,
        }
    }

    pub fn bytes(bytes: Vec<u8>) -> Self {
        Self {
            json: None,
            bytes: Some(bytes),
        }
    }
}

/// Registers the Dart port and starts the tokio runtime on first use. Safe to
/// call again after a Flutter hot restart: the port is replaced and the
/// already-running runtime (with all client state) is kept. Never waits for
/// that runtime, as this runs on Dart's thread while the hub thread may be busy.
///
/// Returns the generation of this registration. Commands still running from a
/// previous isolate post results to the new port, so Dart mixes the
/// generation into its request ids to keep those stale results from
/// completing its own requests.
///
/// # Safety
/// `post_cobject` must be `NativeApi.postCObject` obtained from Dart.
pub unsafe fn initialize(post_cobject: DartPostCObjectFnType, port: i64) -> u32 {
    unsafe { store_dart_post_cobject(post_cobject) };
    lock_ignoring_poison(&DART_PORT).replace(Isolate::new(port));
    ensure_runtime();
    let generation = next_port_generation();
    cancel_commands_owned_before(generation);
    generation
}

fn next_port_generation() -> u32 {
    PORT_GENERATION.fetch_add(1, Ordering::Relaxed) + 1
}

/// The generation of the isolate listening now. Read it synchronously where
/// a command is issued, like the session.
pub(super) fn port_generation() -> u32 {
    PORT_GENERATION.load(Ordering::Relaxed)
}

tokio::task_local! {
    static ISSUING_PORT: u32;
}

/// Runs `command` as issued by the isolate of port `generation`.
pub(super) async fn run_in_port_generation<F: Future>(generation: u32, command: F) -> F::Output {
    ISSUING_PORT.scope(generation, command).await
}

/// The port generation of the isolate that issued the running command,
/// `None` outside commands.
#[allow(dead_code, reason = "media leases are what read this")]
pub(crate) fn issuing_port_generation() -> Option<u32> {
    ISSUING_PORT.try_with(|generation| *generation).ok()
}

/// Starts the runtime for a process without Dart, whose events go to
/// `listener`.
#[cfg(feature = "headless")]
pub(super) fn start_with_listener(listener: Arc<dyn super::headless::Listener>) -> Option<Handle> {
    LISTENER.set(listener).ok()?;
    ensure_runtime();
    handle()
}

/// Resolves once whoever reads the events can take more of them.
#[cfg(feature = "headless")]
pub(super) fn room_for_events() -> BoxFuture<'static, ()> {
    match LISTENER.get() {
        Some(listener) => listener.room(),
        None => Box::pin(std::future::ready(())),
    }
}

fn ensure_runtime() {
    let mut runtime = lock_ignoring_poison(&RUNTIME);
    if runtime.is_none() {
        *runtime = start_hub_runtime();
    }
}

/// Starts a current-thread runtime on its own hub thread, running until the
/// process ends.
fn start_hub_runtime() -> Option<Handle> {
    let runtime = Builder::new_current_thread().enable_all().build().ok()?;
    let handle = runtime.handle().clone();
    std::thread::Builder::new()
        .name("meteor-hub".to_owned())
        .spawn(move || runtime.block_on(std::future::pending::<()>()))
        .ok()?;
    Some(handle)
}

/// Handle of the hub runtime, if it has been started by `meteor_init`.
pub(crate) fn handle() -> Option<Handle> {
    lock_ignoring_poison(&RUNTIME).clone()
}

/// What Dart can reach of a running command, by the id of its request.
struct Reachable {
    cancelled: CancellationToken,
    retries: RetryWatch,
    /// The port generation of the isolate whose page owns the command, which
    /// is the only one that can end it.
    owning_port: Option<u32>,
}

static RUNNING_COMMANDS: LazyLock<Mutex<HashMap<u64, Reachable>>> = LazyLock::new(Mutex::default);

/// A command from being issued to being answered.
pub(super) struct RunningCommand {
    request_id: u64,
    cancelled: CancellationToken,
    retries: RetryWatch,
}

impl RunningCommand {
    /// With `ends_with_its_isolate`, a hot restart ends the command: nobody
    /// is left to do that when it goes on for as long as the server fails.
    pub(super) fn register(request_id: u64, ends_with_its_isolate: bool) -> Self {
        let cancelled = CancellationToken::new();
        let retries = RetryWatch::new(move |failure| {
            emit_command_trouble(request_id, failure.to_hub("Trying again"));
        });
        let reachable = Reachable {
            cancelled: cancelled.clone(),
            retries: retries.clone(),
            owning_port: ends_with_its_isolate.then(port_generation),
        };
        lock_ignoring_poison(&RUNNING_COMMANDS).insert(request_id, reachable);
        Self {
            request_id,
            cancelled,
            retries,
        }
    }

    pub(super) fn retries(&self) -> RetryWatch {
        self.retries.clone()
    }

    pub(super) async fn until_cancelled<T>(
        self,
        command: impl Future<Output = Result<T, HubError>>,
    ) -> Result<T, HubError> {
        self.cancelled
            .run_until_cancelled(command)
            .await
            .unwrap_or_else(|| {
                Err(HubError::new(
                    ErrorCode::Cancelled,
                    "The command was cancelled",
                ))
            })
    }
}

impl Drop for RunningCommand {
    fn drop(&mut self) {
        lock_ignoring_poison(&RUNNING_COMMANDS).remove(&self.request_id);
    }
}

pub(super) fn cancel_command(request_id: u64) {
    if let Some(command) = lock_ignoring_poison(&RUNNING_COMMANDS).get(&request_id) {
        command.cancelled.cancel();
    }
}

pub(super) fn retry_command_now(request_id: u64) {
    if let Some(command) = lock_ignoring_poison(&RUNNING_COMMANDS).get(&request_id) {
        command.retries.try_now();
    }
}

fn cancel_commands_owned_before(port: u32) {
    for command in lock_ignoring_poison(&RUNNING_COMMANDS).values() {
        if command.owning_port.is_some_and(|owner| owner < port) {
            command.cancelled.cancel();
        }
    }
}

/// Spawns a command on the hub runtime. Without a runtime the command fails
/// right away, so the Dart caller is not left waiting for a result that would
/// never be posted.
pub(super) fn spawn_command<F>(request_id: u64, future: F)
where
    F: Future<Output = ()> + Send + 'static,
{
    spawn_or_reject(handle(), future, |error| {
        post_command_result(request_id, Err(error));
    });
}

fn spawn_or_reject<F>(handle: Option<Handle>, future: F, reject: impl FnOnce(HubError))
where
    F: Future<Output = ()> + Send + 'static,
{
    match handle {
        Some(handle) => {
            handle.spawn(future);
        }
        None => reject(HubError::new(
            ErrorCode::Unknown,
            "Hub runtime is not running",
        )),
    }
}

pub(super) fn post_command_result(request_id: u64, result: Result<CommandOutput, HubError>) {
    let (ok, error, output) = match result {
        Ok(output) => (true, None, output),
        Err(error) => (false, Some(error), CommandOutput::default()),
    };
    let (error, error_code) = error.map_or((None, None), |error| {
        (Some(error.message), Some(error.code.wire_name()))
    });
    post(vec![
        TAG_COMMAND_RESULT.into_dart(),
        (request_id as i64).into_dart(),
        ok.into_dart(),
        error.into_dart(),
        output.json.into_dart(),
        output.bytes.map(ZeroCopyBuffer).into_dart(),
        error_code.into_dart(),
    ]);
}

/// Every event posted so far, for tests to see what Dart would be told.
#[cfg(test)]
static POSTED_EVENTS: Mutex<Vec<(String, String, Option<String>)>> = Mutex::new(Vec::new());

/// The accounts and payloads of the `name` events posted so far.
#[cfg(test)]
pub(crate) fn posted_events_for_tests(name: &str) -> Vec<(Option<String>, serde_json::Value)> {
    lock_ignoring_poison(&POSTED_EVENTS)
        .iter()
        .filter(|(posted, _, _)| posted == name)
        .filter_map(|(_, json, account)| Some((account.clone(), serde_json::from_str(json).ok()?)))
        .collect()
}

pub(super) fn post_event(name: &str, json: String, account: Option<&AccountId>) {
    let account = account.map(|account| account.as_str().to_owned());
    #[cfg(test)]
    lock_ignoring_poison(&POSTED_EVENTS).push((name.to_owned(), json.clone(), account.clone()));
    #[cfg(feature = "headless")]
    if let Some(listener) = LISTENER.get() {
        listener.event(name, json, account);
        return;
    }
    post(vec![
        TAG_EVENT.into_dart(),
        name.into_dart(),
        json.into_dart(),
        account.into_dart(),
    ]);
}

fn post(fields: Vec<DartCObject>) {
    let port = lock_ignoring_poison(&DART_PORT);
    if let Some(port) = port.as_ref() {
        port.post(fields);
    }
}

fn lock_ignoring_poison<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;
    use allo_isolate::ffi::{DartCObjectType, DartPort};
    use meteor_net::NetError;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicI64};

    fn is_registered(request_id: u64) -> bool {
        lock_ignoring_poison(&RUNNING_COMMANDS).contains_key(&request_id)
    }

    fn is_cancelled(running: &RunningCommand) -> bool {
        running.cancelled.is_cancelled()
    }

    #[test]
    fn a_new_isolate_ends_what_the_pages_of_the_old_one_left_running() {
        let owned_by_page = RunningCommand::register(81, true);
        let owned_by_account = RunningCommand::register(82, false);

        unsafe { initialize(record_port, 1) };

        assert!(is_cancelled(&owned_by_page));
        assert!(!is_cancelled(&owned_by_account));
    }

    #[test]
    fn a_new_isolate_leaves_alone_what_it_issued_itself() {
        let generation = next_port_generation();
        let issued_by_new_isolate = RunningCommand::register(83, true);

        cancel_commands_owned_before(generation);

        assert!(!is_cancelled(&issued_by_new_isolate));
    }

    #[test]
    fn a_failure_a_command_goes_on_from_reaches_dart_under_its_id() {
        let running = RunningCommand::register(85, false);

        running.retries().report(&NetError::NotSignedIn);

        let troubles = posted_events_for_tests("command_trouble");
        assert_eq!(troubles.len(), 1);
        assert!(
            troubles
                .iter()
                .all(|(_, trouble)| trouble["requestId"] == 85)
        );
    }

    #[tokio::test]
    async fn a_command_cancelled_as_it_finishes_answers_once_and_is_forgotten() {
        let running = RunningCommand::register(84, true);

        let answer = running
            .until_cancelled(async {
                cancel_command(84);
                Ok::<_, HubError>(7)
            })
            .await;

        assert_eq!(answer, Ok(7));
        assert!(!is_registered(84));
        cancel_command(84);
        retry_command_now(84);
    }

    #[tokio::test]
    async fn a_command_can_be_told_to_try_now_by_its_id() {
        let running = RunningCommand::register(85, false);
        let retries = running.retries();

        retry_command_now(85);

        retries.next_attempt_wanted().await;
    }

    #[tokio::test]
    async fn a_cancelled_command_ends_and_says_so() {
        let running = RunningCommand::register(71, false);

        cancel_command(71);

        let answer = running
            .until_cancelled(std::future::pending::<Result<(), HubError>>())
            .await;
        assert_eq!(
            answer.map_err(|error| error.code),
            Err(ErrorCode::Cancelled)
        );
    }

    #[tokio::test]
    async fn a_finished_command_is_forgotten() {
        let running = RunningCommand::register(72, false);

        let answer = running
            .until_cancelled(async { Ok::<_, HubError>(()) })
            .await;

        assert!(answer.is_ok());
        assert!(!lock_ignoring_poison(&RUNNING_COMMANDS).contains_key(&72));
        cancel_command(72);
    }

    #[test]
    fn a_command_that_never_ran_is_forgotten() {
        drop(RunningCommand::register(73, false));

        assert!(!lock_ignoring_poison(&RUNNING_COMMANDS).contains_key(&73));
    }

    static LAST_PORT_POSTED_TO: AtomicI64 = AtomicI64::new(0);
    static LAST_ACCOUNT_FIELD: Mutex<Option<Option<String>>> = Mutex::new(None);

    unsafe extern "C" fn record_port(port: DartPort, message: *mut DartCObject) -> bool {
        LAST_PORT_POSTED_TO.store(port, Ordering::SeqCst);
        *lock_ignoring_poison(&LAST_ACCOUNT_FIELD) = unsafe { account_field(message) };
        true
    }

    /// The fourth field of a message: `None` if it has none, `Some(None)` if
    /// that field is null.
    unsafe fn account_field(message: *mut DartCObject) -> Option<Option<String>> {
        let fields = unsafe { (*message).value.as_array };
        if fields.length < 4 {
            return None;
        }
        let field = unsafe { &**fields.values.add(3) };
        Some(match field.ty {
            DartCObjectType::DartString => {
                let text = unsafe { std::ffi::CStr::from_ptr(field.value.as_string) };
                Some(text.to_string_lossy().into_owned())
            }
            _ => None,
        })
    }

    #[test]
    fn an_event_carries_its_account_as_the_fourth_field_on_the_wire() {
        unsafe { initialize(record_port, 1) };

        post_event("sync_state", "{}".to_owned(), Some(&AccountId::new("k3j9")));
        assert_eq!(
            *lock_ignoring_poison(&LAST_ACCOUNT_FIELD),
            Some(Some("k3j9".to_owned()))
        );

        post_event("session_restored", "true".to_owned(), None);
        assert_eq!(*lock_ignoring_poison(&LAST_ACCOUNT_FIELD), Some(None));
    }

    #[test]
    fn a_hot_restart_registers_its_port_while_the_hub_thread_is_busy() {
        let first = unsafe { initialize(record_port, 1) };
        let (entered, hub_is_busy) = std::sync::mpsc::channel();
        let (release, released) = std::sync::mpsc::channel::<()>();
        spawn_command(1, async move {
            let _ = entered.send(());
            let _ = released.recv();
        });
        assert!(hub_is_busy.recv().is_ok());

        let second = unsafe { initialize(record_port, 2) };

        assert!(second > first);
        post_event("session_restored", "true".to_owned(), None);
        assert_eq!(LAST_PORT_POSTED_TO.load(Ordering::SeqCst), 2);
        assert!(release.send(()).is_ok());
    }

    #[test]
    fn a_hot_restart_keeps_the_runtime_and_what_runs_on_it() {
        unsafe { initialize(record_port, 1) };
        let (finish, finished) = tokio::sync::oneshot::channel::<()>();
        let (outcome, command_outcome) = std::sync::mpsc::channel();
        spawn_command(1, async move {
            let _ = outcome.send(finished.await.is_ok());
        });

        unsafe { initialize(record_port, 2) };

        assert!(finish.send(()).is_ok());
        assert_eq!(command_outcome.recv().ok(), Some(true));
    }

    #[test]
    fn each_port_registration_gets_a_new_generation() {
        let first = next_port_generation();
        let second = next_port_generation();
        assert!(second > first);
    }

    #[test]
    fn command_without_runtime_is_rejected_instead_of_dropped() {
        let ran = Arc::new(AtomicBool::new(false));
        let ran_in_task = ran.clone();
        let mut rejection = None;
        spawn_or_reject(
            None,
            async move { ran_in_task.store(true, Ordering::SeqCst) },
            |error| rejection = Some(error),
        );
        assert!(!ran.load(Ordering::SeqCst));
        assert_eq!(rejection.map(|error| error.code), Some(ErrorCode::Unknown));
    }

    #[test]
    fn command_with_runtime_is_spawned() -> std::io::Result<()> {
        let runtime = Builder::new_current_thread().build()?;
        let (done_tx, done_rx) = tokio::sync::oneshot::channel();
        let mut rejected = false;
        spawn_or_reject(
            Some(runtime.handle().clone()),
            async move {
                let _ = done_tx.send(());
            },
            |_| rejected = true,
        );
        assert!(!rejected);
        assert!(runtime.block_on(done_rx).is_ok());
        Ok(())
    }
}
