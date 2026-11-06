//! Glue between the Dart thread and the hub's tokio runtime: runtime lifetime,
//! task spawning from FFI entry points, and delivery through the Dart port.
//!
//! Wire format of every message posted to Dart (a Dart `List`):
//! - Command result: `[0, requestId, ok, error?, json?, bytes?, errorCode?]`
//! - Event:          `[1, name, json]`
//!
//! Mirrored in `lib/services/native/meteor_native.dart`.

use allo_isolate::{
    IntoDart, Isolate, ZeroCopyBuffer, ffi::DartCObject, ffi::DartPostCObjectFnType,
    store_dart_post_cobject,
};
use meteor_dto::{ErrorCode, HubError};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU32, Ordering};
use tokio::runtime::{Builder, Handle};

const TAG_COMMAND_RESULT: i32 = 0;
const TAG_EVENT: i32 = 1;

static RUNTIME: Mutex<Option<Handle>> = Mutex::new(None);
static DART_PORT: Mutex<Option<Isolate>> = Mutex::new(None);
static PORT_GENERATION: AtomicU32 = AtomicU32::new(0);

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

    pub fn bytes(bytes: Vec<u8>) -> Self {
        Self {
            json: None,
            bytes: Some(bytes),
        }
    }
}

/// Registers the Dart port and starts the tokio runtime on first use. Safe to
/// call again after a Flutter hot restart: the port is replaced and the
/// already-running runtime (with all client state) is kept.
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
    next_port_generation()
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

fn ensure_runtime() {
    let mut runtime = lock_ignoring_poison(&RUNTIME);
    if runtime.is_none() {
        *runtime = start_hub_runtime();
    }
}

/// Starts a current-thread runtime on its own hub thread, running until the
/// process ends.
pub(super) fn start_hub_runtime() -> Option<Handle> {
    let (handle_tx, handle_rx) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .name("meteor-hub".to_owned())
        .spawn(move || {
            let Ok(rt) = Builder::new_current_thread().enable_all().build() else {
                return;
            };
            let _ = handle_tx.send(rt.handle().clone());
            rt.block_on(std::future::pending::<()>());
        })
        .ok();
    handle_rx.recv().ok()
}

/// Handle of the hub runtime, if it has been started by `meteor_init`.
pub(crate) fn handle() -> Option<Handle> {
    lock_ignoring_poison(&RUNTIME).clone()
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
static POSTED_EVENTS: Mutex<Vec<(String, String)>> = Mutex::new(Vec::new());

/// The payloads of the `name` events posted so far.
#[cfg(test)]
pub(crate) fn posted_events_for_tests(name: &str) -> Vec<serde_json::Value> {
    lock_ignoring_poison(&POSTED_EVENTS)
        .iter()
        .filter(|(posted, _)| posted == name)
        .filter_map(|(_, json)| serde_json::from_str(json).ok())
        .collect()
}

pub(super) fn post_event(name: &str, json: String) {
    #[cfg(test)]
    lock_ignoring_poison(&POSTED_EVENTS).push((name.to_owned(), json.clone()));
    post(vec![
        TAG_EVENT.into_dart(),
        name.into_dart(),
        json.into_dart(),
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
    use std::sync::Arc;
    use std::sync::atomic::AtomicBool;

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
