//! Glue between the Dart thread and the hub's tokio runtime: runtime lifetime,
//! task spawning from FFI entry points, and delivery through the Dart port.
//!
//! Wire format of every message posted to Dart (a Dart `List`):
//! - Command result: `[0, requestId, ok, error?, json?, bytes?, errorCode?]`
//! - Event:          `[1, name, json]`
//!
//! Mirrored in `lib/services/native/meteor_native.dart`.

use crate::error::HubError;
use allo_isolate::{
    IntoDart, Isolate, ZeroCopyBuffer, ffi::DartCObject, ffi::DartPostCObjectFnType,
    store_dart_post_cobject,
};
use std::sync::Mutex;
use tokio::runtime::{Builder, Handle};

const TAG_COMMAND_RESULT: i32 = 0;
const TAG_EVENT: i32 = 1;

static RUNTIME: Mutex<Option<Handle>> = Mutex::new(None);
static DART_PORT: Mutex<Option<Isolate>> = Mutex::new(None);

/// Payload of a successful command: an optional JSON document plus optional
/// raw bytes (for media), handed to Dart without an extra copy.
#[derive(Default)]
pub struct CommandOutput {
    pub json: Option<String>,
    pub bytes: Option<Vec<u8>>,
}

impl CommandOutput {
    pub fn json<T: serde::Serialize>(value: &T) -> Result<Self, HubError> {
        serde_json::to_string(value)
            .map(|json| Self {
                json: Some(json),
                bytes: None,
            })
            .map_err(|error| HubError::sdk("Failed to encode response", &error))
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
/// # Safety
/// `post_cobject` must be `NativeApi.postCObject` obtained from Dart.
pub unsafe fn initialize(post_cobject: DartPostCObjectFnType, port: i64) {
    unsafe { store_dart_post_cobject(post_cobject) };
    lock_ignoring_poison(&DART_PORT).replace(Isolate::new(port));
    ensure_runtime();
}

fn ensure_runtime() {
    let mut runtime = lock_ignoring_poison(&RUNTIME);
    if runtime.is_some() {
        return;
    }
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
    if let Ok(handle) = handle_rx.recv() {
        runtime.replace(handle);
    }
}

/// Handle of the hub runtime, if it has been started by `meteor_init`.
pub(crate) fn handle() -> Option<Handle> {
    lock_ignoring_poison(&RUNTIME).clone()
}

pub(super) fn spawn<F>(future: F)
where
    F: Future<Output = ()> + Send + 'static,
{
    let handle = lock_ignoring_poison(&RUNTIME).clone();
    match handle {
        Some(handle) => {
            handle.spawn(future);
        }
        None => eprintln!("meteor: FFI command dropped, hub runtime not started"),
    }
}

pub(super) fn post_command_result(request_id: u64, result: Result<CommandOutput, HubError>) {
    let (ok, error, output) = match result {
        Ok(output) => (true, None, output),
        Err(error) => (false, Some(error), CommandOutput::default()),
    };
    let (error, error_code) = error.map_or((None, None), |error| {
        (Some(error.message), Some(error.code.as_str()))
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

pub(super) fn post_event(name: &str, json: String) {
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
