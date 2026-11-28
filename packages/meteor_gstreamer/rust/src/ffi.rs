//! The C ABI used by the Dart side and by the plugin's C glue.
//!
//! Every call returns without waiting on GStreamer: commands are queued to
//! the player's control thread and their outcome arrives as an event.

#[cfg(target_os = "linux")]
use crate::camera::{self, Camera, CameraFailure, FrameSink, OfferFrame, ReleaseDecoder};
use crate::dart_port::{DartPort, PostCObject};
#[cfg(target_os = "linux")]
use crate::events::emit;
use crate::events::{self, Event, emit_to};
use crate::failure::Failure;
use crate::player::{self, Kind, Player};
use crate::probe;
use crate::texture::{self, Frame, FrameSlot, TextureApi};
use gstreamer as gst;
#[cfg(target_os = "linux")]
use std::ffi::c_void;
use std::ffi::{CStr, c_char};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

static GST_READY: OnceLock<bool> = OnceLock::new();

/// Counts isolates, so a request of one is never taken for the same number
/// asked by the next.
static ISOLATE: AtomicU64 = AtomicU64::new(0);

struct Running {
    isolate: u64,
    request: i64,
    cancel: probe::Cancel,
}

static PROBES: Mutex<Vec<Running>> = Mutex::new(Vec::new());

fn probes() -> std::sync::MutexGuard<'static, Vec<Running>> {
    PROBES
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn gst_ready() -> bool {
    *GST_READY.get_or_init(|| {
        #[cfg(target_os = "windows")]
        let bundled = crate::bundled::prepare();
        let ready = gst::init().is_ok();
        #[cfg(target_os = "windows")]
        if ready && let Some(directory) = bundled {
            crate::bundled::load_plugins(&directory);
        }
        ready
    })
}

/// Registers the Dart port for events and releases the players a previous
/// isolate left behind on hot restart. Called as each isolate starts, so it
/// only starts loading GStreamer, which scans its plugins, in the background.
///
/// # Safety
/// `post_cobject` must be `NativeApi.postCObject` obtained from Dart.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_gst_init(post_cobject: PostCObject, port: i64) {
    events::set_port(DartPort::new(post_cobject, port));
    player::dispose_all();
    #[cfg(target_os = "linux")]
    camera::close_all();
    ISOLATE.fetch_add(1, Ordering::SeqCst);
    // Nobody waits for the probes of the isolate before any more.
    for running in probes().iter() {
        running.cancel.cancel();
    }
    if GST_READY.get().is_none() {
        let _ = std::thread::Builder::new()
            .name("meteor-gst-init".into())
            .spawn(gst_ready);
    }
}

/// Whether GStreamer is usable, waiting for it to finish loading.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_available() -> bool {
    gst_ready()
}

/// Called once by the C glue when Flutter registers the plugin.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_install_texture_api(api: TextureApi) {
    texture::install(api);
}

/// Creates a player for video (`kind` 0) or audio (`kind` 1). Returns its
/// id, or 0 when GStreamer is unusable. A video player's texture id is
/// written to `texture_id`, -1 when it has none.
///
/// # Safety
/// `texture_id` must be valid for writing.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_gst_create(kind: i32, texture_id: *mut i64) -> i64 {
    if !gst_ready() {
        return 0;
    }
    let kind = if kind == 0 { Kind::Video } else { Kind::Audio };
    match Player::create(kind) {
        Ok(player) => {
            if !texture_id.is_null() {
                unsafe { *texture_id = player.texture_id.unwrap_or(-1) };
            }
            player.id
        }
        Err(_) => 0,
    }
}

fn string(value: *const c_char) -> Option<String> {
    if value.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(value) }
        .to_str()
        .ok()
        .map(str::to_owned)
}

/// # Safety
/// `uri` must be a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_gst_open(id: i64, uri: *const c_char) {
    if let (Some(player), Some(uri)) = (player::get(id), string(uri)) {
        player.open(uri);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_play(id: i64) {
    if let Some(player) = player::get(id) {
        player.play();
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_pause(id: i64) {
    if let Some(player) = player::get(id) {
        player.pause();
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_seek(id: i64, position_ms: i64) {
    if let Some(player) = player::get(id) {
        player.seek(position_ms.max(0) as u64);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_set_volume(id: i64, volume: f64) {
    if let Some(player) = player::get(id) {
        player.set_volume(volume);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_set_rate(id: i64, rate: f64) {
    if let Some(player) = player::get(id) {
        player.set_rate(rate);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_set_looping(id: i64, looping: bool) {
    if let Some(player) = player::get(id) {
        player.set_looping(looping);
    }
}

/// Cheap enough for Dart to poll: a position query, no state change.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_position(id: i64) -> i64 {
    player::get(id).map_or(0, |player| player.position_ms() as i64)
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_dispose(id: i64) {
    player::dispose(id);
}

/// Reads a video's size, length and still frame on a background thread and
/// posts a `probed` event for `request`. The still frame is written as JPEG
/// to `thumbnail_path`.
///
/// # Safety
/// Both strings must be NUL-terminated.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_gst_probe_video(
    request: i64,
    uri: *const c_char,
    thumbnail_path: *const c_char,
) {
    let port = events::current_port();
    let (Some(uri), Some(thumbnail_path)) = (string(uri), string(thumbnail_path)) else {
        emit_to(
            port,
            &Event::Probed {
                request,
                probe: None,
                failure: Some(Failure::Other),
            },
        );
        return;
    };
    let isolate = ISOLATE.load(Ordering::SeqCst);
    let cancel = probe::Cancel::default();
    probes().push(Running {
        isolate,
        request,
        cancel: cancel.clone(),
    });
    let spawned = std::thread::Builder::new()
        .name("meteor-gst-probe".into())
        .spawn(move || {
            let answer = |result: Result<probe::VideoProbe, Failure>| {
                finish_probe(isolate, request);
                let (probe, failure) = match result {
                    Ok(probe) => (Some(probe), None),
                    Err(failure) => (None, Some(failure)),
                };
                emit_to(
                    port,
                    &Event::Probed {
                        request,
                        probe,
                        failure,
                    },
                );
            };
            if gst_ready() {
                probe::probe(&uri, &PathBuf::from(thumbnail_path), &cancel, answer);
            } else {
                answer(Err(Failure::Unavailable));
            }
        });
    if spawned.is_err() {
        finish_probe(isolate, request);
        emit_to(
            port,
            &Event::Probed {
                request,
                probe: None,
                failure: Some(Failure::Other),
            },
        );
    }
}

fn finish_probe(isolate: u64, request: i64) {
    probes().retain(|running| (running.isolate, running.request) != (isolate, request));
}

/// Ends a probe this isolate started, which then answers with a
/// `cancelled` failure; a probe that already answered is left alone.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_cancel_probe(request: i64) {
    let isolate = ISOLATE.load(Ordering::SeqCst);
    for running in probes().iter() {
        if (running.isolate, running.request) == (isolate, request) {
            running.cancel.cancel();
        }
    }
}

/// Takes the frame put since the last call out of `slot`, for the texture
/// to own until [`meteor_gst_frame_release`]; null when none came.
///
/// # Safety
/// `slot` must be a live slot from [`texture::Texture::register`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_gst_frame_slot_take(slot: *const FrameSlot) -> *mut Frame {
    unsafe { slot.as_ref() }
        .and_then(FrameSlot::take)
        .map_or(std::ptr::null_mut(), Box::into_raw)
}

/// # Safety
/// `frame` must be a frame from [`meteor_gst_frame_slot_take`] not yet
/// released, and the out pointers valid for writing.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_gst_frame_pixels(
    frame: *const Frame,
    buffer: *mut *const u8,
    width: *mut u32,
    height: *mut u32,
) {
    if let Some(frame) = unsafe { frame.as_ref() } {
        unsafe {
            *buffer = frame.data.as_ptr();
            *width = frame.width;
            *height = frame.height;
        }
    }
}

/// Frees a frame the texture is done with, giving its buffer back to `slot`
/// for a later frame unless `slot` is null.
///
/// # Safety
/// `frame` must come from [`meteor_gst_frame_slot_take`], released once, and
/// `slot` be null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_gst_frame_release(slot: *const FrameSlot, frame: *mut Frame) {
    if frame.is_null() {
        return;
    }
    let frame = unsafe { Box::from_raw(frame) };
    if let Some(slot) = unsafe { slot.as_ref() } {
        slot.recycle(*frame);
    }
}

/// Called when the texture lets go of its player.
///
/// # Safety
/// `slot` must come from [`texture::Texture::register`], released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_gst_frame_slot_release(slot: *const FrameSlot) {
    unsafe { texture::release(slot) };
}

/// Lists the cameras on a background thread and posts a `cameras` event for
/// `request`, which cameras are then opened from until
/// [`meteor_gst_cameras_release`]. Inside Flatpak this asks the camera
/// portal for access first, which may wait on the user; releasing the
/// request before it is answered takes the question back.
#[cfg(target_os = "linux")]
#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_list_cameras(request: i64) {
    let port = events::current_port();
    let answer = move |result: Result<Vec<camera::CameraInfo>, CameraFailure>| {
        let (cameras, failure) = match result {
            Ok(cameras) => (cameras, None),
            Err(failure) => (Vec::new(), Some(failure)),
        };
        emit_to(
            port,
            &Event::Cameras {
                request,
                cameras,
                failure,
            },
        );
    };
    // Begun before returning, so a release that follows finds it.
    let cancel = camera::begin(request);
    let spawned = std::thread::Builder::new()
        .name("meteor-gst-cameras".into())
        .spawn(move || {
            let found = if gst_ready() {
                camera::discover(&cancel)
            } else {
                Err(CameraFailure::Unavailable)
            };
            if let Some(result) = camera::finish(request, found) {
                answer(result);
            }
        });
    if spawned.is_err()
        && let Some(result) = camera::finish(request, Err(CameraFailure::Other))
    {
        answer(result);
    }
}

/// Looks on a background thread whether there is a camera, without asking
/// the user for access, and posts a `cameraPresence` event for `request`.
#[cfg(target_os = "linux")]
#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_camera_present(request: i64) {
    let port = events::current_port();
    let answer = move |present: bool| emit_to(port, &Event::CameraPresence { request, present });
    let spawned = std::thread::Builder::new()
        .name("meteor-gst-camera-present".into())
        .spawn(move || {
            let present =
                gst_ready() && camera::is_present(&gio::Cancellable::new()).unwrap_or(false);
            answer(present);
        });
    if spawned.is_err() {
        answer(false);
    }
}

/// Lets go of the listing `request`, or stops it looking. Cameras opened
/// from it keep running.
#[cfg(target_os = "linux")]
#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_cameras_release(request: i64) {
    camera::release(request);
}

/// Opens the camera `device` of the listing `listing` and returns its id; it
/// then reports `cameraStarted` or `cameraFailed`. Its preview's texture id
/// is written to `texture_id`, -1 when it has none. The camera owns
/// `decoder`, a handle `release` gives up, and offers it every frame it can
/// take through `offer`; with any of the three null it previews only.
///
/// # Safety
/// `device` must be a NUL-terminated string, `texture_id` valid for
/// writing, and `decoder` null or a handle `offer` and `release` take.
#[cfg(target_os = "linux")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_gst_camera_open(
    listing: i64,
    device: *const c_char,
    decoder: *const c_void,
    offer: Option<OfferFrame>,
    release: Option<ReleaseDecoder>,
    texture_id: *mut i64,
) -> i64 {
    let sink = match (decoder.is_null(), offer, release) {
        (false, Some(offer), Some(release)) => {
            Some(unsafe { FrameSink::new(decoder, offer, release) })
        }
        _ => None,
    };
    if !texture_id.is_null() {
        unsafe { *texture_id = -1 };
    }
    let opened = if gst_ready() {
        string(device)
            .ok_or(CameraFailure::NoCamera)
            .and_then(|device| camera::source_for(listing, &device))
            .and_then(|(source, remote)| Camera::open(source, remote, sink))
    } else {
        Err(CameraFailure::Unavailable)
    };
    match opened {
        Ok(camera) => {
            if !texture_id.is_null() {
                unsafe { *texture_id = camera.texture_id.unwrap_or(-1) };
            }
            camera.id
        }
        Err(failure) => {
            let id = camera::reserve_id();
            emit(&Event::CameraFailed {
                camera: id,
                failure,
            });
            id
        }
    }
}

/// Stops a camera and releases it and its decoder handle.
#[cfg(target_os = "linux")]
#[unsafe(no_mangle)]
pub extern "C" fn meteor_gst_camera_close(id: i64) {
    camera::close(id);
}
