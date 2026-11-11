//! Events posted to Dart, one JSON object per message.

#[cfg(target_os = "linux")]
use crate::camera::{CameraFailure, CameraInfo};
use crate::dart_port::DartPort;
use crate::failure::Failure;
use crate::probe::VideoProbe;
use serde::Serialize;
use std::sync::Mutex;

static PORT: Mutex<Option<DartPort>> = Mutex::new(None);

/// Receives every event as its JSON, for tests that drive real pipelines.
#[cfg(test)]
pub static TEST_SINK: Mutex<Option<std::sync::mpsc::Sender<String>>> = Mutex::new(None);

#[derive(Debug, Serialize)]
#[serde(
    tag = "type",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum Event {
    /// The first frame, or first audio, is ready: playback can start.
    Initialized {
        player: i64,
        duration_ms: Option<u64>,
        width: u32,
        height: u32,
    },
    DurationChanged {
        player: i64,
        duration_ms: Option<u64>,
    },
    Playing {
        player: i64,
        playing: bool,
        position_ms: u64,
    },
    SeekDone {
        player: i64,
        position_ms: u64,
    },
    Completed {
        player: i64,
        position_ms: u64,
    },
    Failed {
        player: i64,
        failure: Failure,
    },
    Probed {
        request: i64,
        probe: Option<VideoProbe>,
        failure: Option<Failure>,
    },
    #[cfg(target_os = "linux")]
    Cameras {
        request: i64,
        cameras: Vec<CameraInfo>,
        failure: Option<CameraFailure>,
    },
    /// Whether there is a camera; false too when that could not be told.
    #[cfg(target_os = "linux")]
    CameraPresence {
        request: i64,
        present: bool,
    },
    /// The first frame is on its way to the preview.
    #[cfg(target_os = "linux")]
    CameraStarted {
        camera: i64,
        width: u32,
        height: u32,
    },
    #[cfg(target_os = "linux")]
    CameraFailed {
        camera: i64,
        failure: CameraFailure,
    },
}

pub fn set_port(port: DartPort) {
    PORT.lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .replace(port);
}

/// The port of the isolate listening now, for work that must answer that
/// isolate even after a hot restart replaced it.
pub fn current_port() -> Option<DartPort> {
    *PORT.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Dropped when Dart is not listening, as between a hot restart's teardown
/// and the new isolate's init.
pub fn emit(event: &Event) {
    emit_to(current_port(), event);
}

/// Posts to `port` only: a reply to a request of an isolate that hot restart
/// replaced goes to its closed port rather than to a request of the new
/// isolate that happens to have the same number.
pub fn emit_to(port: Option<DartPort>, event: &Event) {
    let Ok(json) = serde_json::to_string(event) else {
        return;
    };
    #[cfg(test)]
    if let Some(sink) = TEST_SINK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .as_ref()
    {
        let _ = sink.send(json.clone());
    }
    if let Some(port) = port {
        port.post(json);
    }
}
