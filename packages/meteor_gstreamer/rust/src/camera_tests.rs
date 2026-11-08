//! Camera pipelines fed by a test source in place of a camera: an `appsrc`
//! showing a QR code, which only these tests ever build.

use crate::camera::{self, Camera, CameraFailure, FrameSink, Listing, OpenSource};
use crate::events::TEST_SINK;
use crate::ffi::{meteor_gst_camera_close, meteor_gst_camera_open, meteor_gst_cameras_release};
use crate::pipeline_tests::SERIAL;
use gio::prelude::*;
use gstreamer as gst;
use gstreamer::prelude::*;
use gstreamer_app as gst_app;
use gstreamer_video as gst_video;
use meteor_qr::{Decoder, QrCode};
use serde_json::Value;
use std::ffi::{CString, c_void};
use std::os::fd::OwnedFd;
use std::sync::MutexGuard;
use std::sync::Weak;
use std::sync::mpsc::{self, Receiver};
use std::time::{Duration, Instant};

const WAIT: Duration = Duration::from_secs(20);

struct Fixture {
    events: Receiver<String>,
    _serial: MutexGuard<'static, ()>,
}

impl Fixture {
    fn new() -> Self {
        let serial = SERIAL
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Err(error) = gst::init() {
            panic!("GStreamer did not initialize: {error}");
        }
        let (sender, events) = mpsc::channel();
        TEST_SINK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .replace(sender);
        Self {
            events,
            _serial: serial,
        }
    }

    /// The next event of `camera`, skipping those of others.
    fn next(&self, camera: i64) -> Value {
        let deadline = Instant::now() + WAIT;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            let Ok(json) = self.events.recv_timeout(left) else {
                panic!("camera {camera} reported nothing");
            };
            let event: Value = serde_json::from_str(&json).unwrap_or_default();
            if event["camera"] == camera {
                return event;
            }
        }
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        TEST_SINK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
    }
}

/// A QR code `width` pixels wide, in rows padded to four bytes as GStreamer
/// lays out GRAY8.
fn code_frame(content: &[u8], width: usize) -> (Vec<u8>, usize) {
    let code = match qrcode::QrCode::new(content) {
        Ok(code) => code,
        Err(error) => panic!("the test code could not be made: {error}"),
    };
    let modules = code.width();
    let colors = code.to_colors();
    let scale = width / (modules + 8);
    let margin = (width - modules * scale) / 2;
    let stride = width.div_ceil(4) * 4;
    let mut frame = vec![255u8; stride * width];
    for y in 0..modules * scale {
        for x in 0..modules * scale {
            if colors[(y / scale) * modules + x / scale] == qrcode::Color::Dark {
                frame[(y + margin) * stride + x + margin] = 0;
            }
        }
    }
    (frame, stride)
}

/// A live source showing `frame` over and over, about 30 times a second,
/// until it has shown it `count` times, if given.
fn showing(frame: Vec<u8>, width: usize, count: Option<usize>) -> gst::Element {
    let caps = gst_video::VideoCapsBuilder::new()
        .format(gst_video::VideoFormat::Gray8)
        .width(width as i32)
        .height(width as i32)
        .framerate(gst::Fraction::new(30, 1))
        .build();
    let source = gst_app::AppSrc::builder()
        .caps(&caps)
        .is_live(true)
        .format(gst::Format::Time)
        .do_timestamp(true)
        .build();
    let mut shown = 0;
    source.set_callbacks(
        gst_app::AppSrcCallbacks::builder()
            .need_data(move |source, _| {
                if count.is_some_and(|count| shown >= count) {
                    let _ = source.end_of_stream();
                    return;
                }
                shown += 1;
                std::thread::sleep(Duration::from_millis(33));
                let _ = source.push_buffer(gst::Buffer::from_slice(frame.clone()));
            })
            .build(),
    );
    source.upcast()
}

unsafe extern "C" fn offer(
    decoder: *const c_void,
    data: *const u8,
    len: usize,
    width: u32,
    height: u32,
    stride: usize,
) -> bool {
    unsafe { meteor_qr::ffi::offer(decoder.cast(), data, len, width, height, stride) }
}

unsafe extern "C" fn release(decoder: *const c_void) {
    unsafe { meteor_qr::ffi::release(decoder.cast()) }
}

/// A decoder handle for a camera to own, and what it reads. The receiver
/// disconnects once the decoder stopped, which it does with its last handle.
fn decoder() -> (*const c_void, Receiver<QrCode>) {
    let (codes, read) = mpsc::channel();
    let decoder = match Decoder::new(move |code| {
        let _ = codes.send(code);
    }) {
        Ok(decoder) => decoder,
        Err(error) => panic!("the decoder did not start: {error}"),
    };
    (meteor_qr::ffi::into_raw(decoder).cast(), read)
}

fn sink(decoder: *const c_void) -> FrameSink {
    unsafe { FrameSink::new(decoder, offer, release) }
}

fn open(source: gst::Element, sink: Option<FrameSink>) -> std::sync::Arc<Camera> {
    match Camera::open(source, None, sink) {
        Ok(camera) => camera,
        Err(failure) => panic!("the camera did not open: {failure:?}"),
    }
}

/// Waits for the decoder to stop, which drops the sender of its codes.
fn assert_released(codes: &Receiver<QrCode>) {
    let deadline = Instant::now() + WAIT;
    loop {
        match codes.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
            Ok(_) => continue,
            Err(mpsc::RecvTimeoutError::Disconnected) => return,
            Err(mpsc::RecvTimeoutError::Timeout) => panic!("the decoder was never released"),
        }
    }
}

const LINK: &[u8] = b"https://matrix.to/#/!room:example.org";

#[test]
fn a_code_in_front_of_the_camera_is_previewed_and_read() {
    let fixture = Fixture::new();
    // Not a multiple of four, so the grayscale rows the decoder gets are
    // padded.
    let width = 222;
    let (frame, _) = code_frame(LINK, width);
    let (handle, codes) = decoder();
    let camera = open(showing(frame, width, None), Some(sink(handle)));

    let started = fixture.next(camera.id);
    assert_eq!(started["type"], "cameraStarted");
    assert_eq!(
        (started["width"].as_u64(), started["height"].as_u64()),
        (Some(222), Some(222))
    );
    match codes.recv_timeout(WAIT) {
        Ok(code) => assert_eq!(code.bytes, LINK),
        Err(error) => panic!("no code was read: {error}"),
    }

    camera::close(camera.id);
    assert_released(&codes);
    assert_eq!(camera.pipeline().current_state(), gst::State::Null);
}

#[test]
fn a_busy_camera_fails_as_busy_and_gives_its_decoder_up_when_closed() {
    let fixture = Fixture::new();
    let (frame, _) = code_frame(LINK, 120);
    let source = showing(frame, 120, None);
    let (handle, codes) = decoder();
    let camera = open(source.clone(), Some(sink(handle)));
    // What v4l2src posts when another process streams from the device.
    let busy = gst::message::Error::builder(gst::ResourceError::Busy, "Device is busy")
        .src(&source)
        .build();
    let _ = source.post_message(busy);

    let mut event = fixture.next(camera.id);
    if event["type"] == "cameraStarted" {
        event = fixture.next(camera.id);
    }
    assert_eq!(event["type"], "cameraFailed");
    assert_eq!(event["failure"], "busy");

    camera::close(camera.id);
    assert_released(&codes);
}

#[test]
fn a_source_that_runs_out_fails_the_camera() {
    let fixture = Fixture::new();
    let (frame, _) = code_frame(LINK, 120);
    let camera = open(showing(frame, 120, Some(3)), None);
    assert_eq!(fixture.next(camera.id)["type"], "cameraStarted");
    let failed = fixture.next(camera.id);
    assert_eq!(failed["type"], "cameraFailed");
    assert_eq!(failed["failure"], "other");
    camera::close(camera.id);
}

#[test]
fn a_camera_not_in_the_listing_fails_as_missing_and_releases_its_decoder() {
    let fixture = Fixture::new();
    let (handle, codes) = decoder();
    let Ok(device) = CString::new("no such camera") else {
        panic!("the id contains NUL");
    };
    let mut texture_id = 0;
    let id = unsafe {
        meteor_gst_camera_open(
            0,
            device.as_ptr(),
            handle,
            Some(offer),
            Some(release),
            &mut texture_id,
        )
    };
    assert_eq!(texture_id, -1);
    let failed = fixture.next(id);
    assert_eq!(failed["type"], "cameraFailed");
    assert_eq!(failed["failure"], "noCamera");
    assert_released(&codes);
    meteor_gst_camera_close(id);
}

#[test]
fn errors_are_classified_by_domain() {
    let _fixture = Fixture::new();
    let failure = |error: gst::glib::Error| CameraFailure::from_error(&error);
    assert_eq!(
        failure(gst::glib::Error::new(gst::ResourceError::Busy, "any text")),
        CameraFailure::Busy
    );
    assert_eq!(
        failure(gst::glib::Error::new(
            gst::ResourceError::NotAuthorized,
            "busy"
        )),
        CameraFailure::PermissionDenied
    );
    assert_eq!(
        failure(gst::glib::Error::new(gst::ResourceError::NotFound, "busy")),
        CameraFailure::NoCamera
    );
    assert_eq!(
        failure(gst::glib::Error::new(gst::CoreError::MissingPlugin, "busy")),
        CameraFailure::Unavailable
    );
    assert_eq!(
        failure(gst::glib::Error::new(gst::StreamError::Failed, "busy")),
        CameraFailure::Other
    );
}

/// A listing of one camera showing a code, on a remote standing in for the
/// portal's, which `/dev/null` does as nothing reads it.
fn listing_of(name: &str, with_remote: bool) -> (Listing, String, Option<Weak<OwnedFd>>) {
    let (frame, _) = code_frame(LINK, 120);
    let open: OpenSource = Box::new(move || Ok(showing(frame.clone(), 120, None)));
    let remote = with_remote.then(|| match std::fs::File::open("/dev/null") {
        Ok(file) => OwnedFd::from(file),
        Err(error) => panic!("no stand-in remote: {error}"),
    });
    let listing = Listing::new(vec![(name.to_owned(), open)], remote);
    let id = listing.cameras()[0].id.clone();
    let remote = listing.remote();
    (listing, id, remote)
}

fn kept(request: i64, listing: Listing) {
    match camera::finish(request, Ok(listing)) {
        Some(Ok(_)) => {}
        other => panic!("listing {request} was not kept: {other:?}"),
    }
}

fn opens(request: i64, id: &str) -> bool {
    camera::source_for(request, id).is_ok()
}

#[test]
fn a_listing_finishing_late_leaves_the_others_alone() {
    let _fixture = Fixture::new();
    camera::begin(101);
    camera::begin(102);
    let (current, current_id, _) = listing_of("current", false);
    kept(102, current);
    let (late, late_id, _) = listing_of("late", false);
    kept(101, late);

    assert!(opens(102, &current_id));
    assert!(!opens(102, &late_id), "ids belong to their own listing");
    assert!(opens(101, &late_id));
    camera::release(101);
    assert!(opens(102, &current_id));
    camera::release(102);
    assert!(!opens(102, &current_id));
}

#[test]
fn a_listing_released_while_it_looks_is_cancelled_and_dropped_when_done() {
    let _fixture = Fixture::new();
    let cancel = camera::begin(111);
    meteor_gst_cameras_release(111);
    assert!(cancel.is_cancelled());

    let (found, id, remote) = listing_of("found", true);
    assert!(camera::finish(111, Ok(found)).is_none(), "nobody is told");
    assert!(!opens(111, &id));
    assert!(remote.is_some_and(|remote| remote.upgrade().is_none()));
    assert!(camera::finish(111, Err(CameraFailure::PermissionDenied)).is_none());
}

#[test]
fn a_camera_keeps_the_remote_of_its_released_listing_until_it_stops() {
    let fixture = Fixture::new();
    camera::begin(121);
    let (listing, id, remote) = listing_of("camera", true);
    let Some(remote) = remote else {
        panic!("the listing has no remote");
    };
    kept(121, listing);
    let (handle, codes) = decoder();
    let Ok(device) = CString::new(id) else {
        panic!("the id contains NUL");
    };
    let mut texture_id = 0;
    let camera = unsafe {
        meteor_gst_camera_open(
            121,
            device.as_ptr(),
            handle,
            Some(offer),
            Some(release),
            &mut texture_id,
        )
    };
    meteor_gst_cameras_release(121);
    assert_eq!(fixture.next(camera)["type"], "cameraStarted");
    assert!(
        remote.upgrade().is_some(),
        "the running camera still has it"
    );

    meteor_gst_camera_close(camera);
    // The remote goes before the decoder.
    assert_released(&codes);
    assert!(remote.upgrade().is_none());
}

#[test]
fn closing_everything_lets_go_of_every_listing() {
    let _fixture = Fixture::new();
    let looking = camera::begin(131);
    camera::begin(132);
    let (listing, id, remote) = listing_of("kept", true);
    kept(132, listing);

    camera::close_all();

    assert!(looking.is_cancelled());
    assert!(!opens(132, &id));
    assert!(remote.is_some_and(|remote| remote.upgrade().is_none()));
}
