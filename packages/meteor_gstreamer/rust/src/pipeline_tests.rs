//! Real pipelines on files encoded for the test: playback events, the
//! still frame, and what a missing decoder reports.

use crate::dart_port::DartCObject;
use crate::events::TEST_SINK;
use crate::failure::Failure;
use crate::ffi::{meteor_gst_init, meteor_gst_probe_video};
use crate::player::{self, Kind, Player};
use crate::probe::{Cancel, VideoProbe, probe};
use crate::scratch::{ScratchDir, scratch_dir};
use gstreamer as gst;
use gstreamer::prelude::*;
use serde_json::Value;
use std::ffi::CString;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant};

/// The event sink and the decoder ranks are process-wide.
pub(crate) static SERIAL: Mutex<()> = Mutex::new(());

const WAIT: Duration = Duration::from_secs(20);

struct Fixture {
    dir: ScratchDir,
    events: Receiver<String>,
    _serial: MutexGuard<'static, ()>,
}

impl Fixture {
    fn new(name: &str) -> Self {
        let serial = SERIAL
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        crate::test_init::init();
        let dir = scratch_dir(&format!("gst-{name}"));
        let (sender, events) = mpsc::channel();
        TEST_SINK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .replace(sender);
        Self {
            dir,
            events,
            _serial: serial,
        }
    }

    /// Two seconds of 320x180 VP8, the size the probe must report.
    fn vp8_video(&self) -> PathBuf {
        let path = self.dir.join("clip.webm");
        encode(
            "videotestsrc num-buffers=60 ! video/x-raw,width=320,height=180,framerate=30/1 \
             ! vp8enc deadline=1 ! webmmux",
            &path,
        );
        path
    }

    /// The failure `player` reports, skipping its other events.
    fn next_failure(&self, player: i64) -> Value {
        let deadline = Instant::now() + WAIT;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            let Ok(json) = self.events.recv_timeout(left) else {
                panic!("player {player} never failed");
            };
            let event: Value = serde_json::from_str(&json).unwrap_or_default();
            if event["player"] == player && event["type"] == "failed" {
                return event;
            }
        }
    }

    /// The next event of `player` of the given type, skipping the others.
    fn next(&self, player: i64, kind: &str) -> Value {
        let deadline = Instant::now() + WAIT;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            let json = match self.events.recv_timeout(left) {
                Ok(json) => json,
                Err(_) => panic!("no {kind} event for player {player}"),
            };
            let event: Value = serde_json::from_str(&json).unwrap_or_default();
            if event["player"] == player && event["type"] == kind {
                return event;
            }
            if event["player"] == player && event["type"] == "failed" {
                panic!("player {player} failed: {event}");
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

/// Runs `elements` into a file at `path`. The location is set on the sink
/// rather than written into the description, whose syntax takes the
/// backslashes of a Windows path for escapes.
fn encode(elements: &str, path: &Path) {
    let pipeline = match gst::parse::launch(&format!("{elements} ! filesink name=sink")) {
        Ok(pipeline) => pipeline,
        Err(error) => panic!("building the encoder failed: {error}"),
    };
    let sink = pipeline
        .downcast_ref::<gst::Bin>()
        .and_then(|bin| bin.by_name("sink"));
    let Some(sink) = sink else {
        panic!("the encoder has no sink");
    };
    sink.set_property("location", path);
    if pipeline.set_state(gst::State::Playing).is_err() {
        panic!("the encoder did not start");
    }
    let Some(bus) = pipeline.bus() else {
        panic!("the encoder has no bus");
    };
    let message = bus.timed_pop_filtered(
        gst::ClockTime::from_seconds(20),
        &[gst::MessageType::Eos, gst::MessageType::Error],
    );
    let _ = pipeline.set_state(gst::State::Null);
    match message.as_ref().map(|message| message.type_()) {
        Some(gst::MessageType::Eos) => {}
        other => panic!("encoding ended with {other:?}"),
    }
}

fn uri(path: &Path) -> String {
    match gst::glib::filename_to_uri(path, None) {
        Ok(uri) => uri.to_string(),
        Err(error) => panic!("no URI for {path:?}: {error}"),
    }
}

/// Hides every decoder that takes VP8 from autoplugging until dropped, as
/// on a system without them.
struct WithoutVp8Decoders(Vec<(gst::PluginFeature, gst::Rank)>);

impl WithoutVp8Decoders {
    fn hide() -> Self {
        let vp8 = gst::Caps::builder("video/x-vp8").build();
        let decoders = gst::ElementFactory::factories_with_type(
            gst::ElementFactoryType::DECODER,
            gst::Rank::NONE,
        );
        let hidden = decoders
            .into_iter()
            .filter(|factory| factory.can_sink_any_caps(&vp8))
            .map(|factory| {
                let feature = factory.upcast::<gst::PluginFeature>();
                let rank = feature.rank();
                feature.set_rank(gst::Rank::NONE);
                (feature, rank)
            })
            .collect::<Vec<_>>();
        assert!(!hidden.is_empty(), "no VP8 decoder to hide");
        Self(hidden)
    }
}

impl Drop for WithoutVp8Decoders {
    fn drop(&mut self) {
        for (feature, rank) in &self.0 {
            feature.set_rank(*rank);
        }
    }
}

#[test]
fn a_video_plays_seeks_completes_and_is_released() {
    let fixture = Fixture::new("play");
    let path = fixture.vp8_video();
    let player = match Player::create(Kind::Video) {
        Ok(player) => player,
        Err(error) => panic!("creating the player failed: {error}"),
    };
    let id = player.id;
    player.open(uri(&path));

    let initialized = fixture.next(id, "initialized");
    assert_eq!(initialized["width"], 320);
    assert_eq!(initialized["height"], 180);
    let duration = initialized["durationMs"].as_u64().unwrap_or_default();
    assert!((1900..=2100).contains(&duration), "duration {duration}");

    player.play();
    assert_eq!(fixture.next(id, "playing")["playing"], true);
    player.seek(1500);
    let seek = fixture.next(id, "seekDone");
    assert!(seek["positionMs"].as_u64().unwrap_or_default() >= 1400);
    fixture.next(id, "completed");

    // video_player seeks to the end after it completes, which must not
    // start it over.
    player.seek(duration);
    fixture.next(id, "seekDone");
    player.play();
    assert_eq!(fixture.next(id, "playing")["playing"], true);
    fixture.next(id, "completed");

    player::dispose(id);
    player.wait_until_stopped();
    assert!(player::get(id).is_none());
}

#[test]
fn a_rate_set_before_the_player_is_ready_applies_once_it_plays() {
    let fixture = Fixture::new("early-rate");
    let path = fixture.dir.join("tone.wav");
    encode(
        "audiotestsrc num-buffers=3 samplesperbuffer=44100 ! audio/x-raw,rate=44100 ! wavenc",
        &path,
    );
    let player = match Player::create(Kind::Audio) {
        Ok(player) => player,
        Err(error) => panic!("creating the player failed: {error}"),
    };
    let id = player.id;
    player.set_rate(1.5);
    player.open(uri(&path));
    fixture.next(id, "initialized");

    player.play();
    assert_eq!(fixture.next(id, "playing")["playing"], true);
    let started = Instant::now();
    let completed = fixture.next(id, "completed");
    let elapsed = started.elapsed();
    // Three seconds of audio take two at 1.5× and three at the default rate.
    assert!(
        elapsed < Duration::from_millis(2500),
        "playing took {elapsed:?}"
    );
    assert_eq!(completed["positionMs"], 3000);

    player::dispose(id);
    player.wait_until_stopped();
}

fn probe_now(uri: &str, thumbnail: &Path, cancel: &Cancel) -> Result<VideoProbe, Failure> {
    let mut answered = Err(Failure::Other);
    probe(uri, thumbnail, cancel, |result| answered = result);
    answered
}

#[test]
fn a_seek_on_a_player_that_failed_is_answered_right_away() {
    let fixture = Fixture::new("seek-failed");
    let path = fixture.dir.join("broken.ogg");
    if let Err(error) = std::fs::write(&path, b"not audio at all") {
        panic!("writing {path:?} failed: {error}");
    }
    let player = match Player::create(Kind::Audio) {
        Ok(player) => player,
        Err(error) => panic!("creating the player failed: {error}"),
    };
    let id = player.id;
    player.open(uri(&path));
    fixture.next_failure(id);

    player.seek(500);
    assert_eq!(fixture.next(id, "seekDone")["positionMs"], 500);
    player::dispose(id);
    player.wait_until_stopped();
}

#[test]
fn a_probe_reads_the_size_length_and_a_still_frame() {
    let fixture = Fixture::new("probe");
    let path = fixture.vp8_video();
    let thumbnail = fixture.dir.join("still.jpg");

    let probed = match probe_now(&uri(&path), &thumbnail, &Cancel::default()) {
        Ok(probed) => probed,
        Err(failure) => panic!("probing failed: {failure:?}"),
    };
    assert_eq!((probed.width, probed.height), (320, 180));
    let duration = probed.duration_ms.unwrap_or_default();
    assert!((1900..=2100).contains(&duration), "duration {duration}");
    assert_eq!(
        (probed.thumbnail_width, probed.thumbnail_height),
        (320, 180)
    );
    let still = std::fs::read(&thumbnail).unwrap_or_default();
    assert_eq!(still.get(..2), Some(&[0xff, 0xd8][..]), "not a JPEG");
}

/// A file whose first bytes arrive and nothing after, while it stays open,
/// as a reader that never gets to the end. The pipeline waits on it for as
/// long as it is held. A named pipe, which Windows has none of where a file
/// URI could point.
#[cfg(unix)]
struct StalledFile {
    path: PathBuf,
    release: mpsc::Sender<()>,
}

#[cfg(unix)]
impl StalledFile {
    fn new(fixture: &Fixture, name: &str, start: &[u8]) -> Self {
        let path = fixture.dir.join(name);
        let made = std::process::Command::new("mkfifo").arg(&path).status();
        if !made.as_ref().is_ok_and(|status| status.success()) {
            panic!("mkfifo failed: {made:?}");
        }
        let (release, held) = mpsc::channel::<()>();
        let (writer_path, start) = (path.clone(), start.to_vec());
        std::thread::spawn(move || {
            use std::io::Write;
            // Opening blocks until the probe opens the other end.
            if let Ok(mut file) = std::fs::OpenOptions::new().write(true).open(&writer_path) {
                let _ = file.write_all(&start);
                let _ = held.recv();
            }
        });
        Self { path, release }
    }
}

#[cfg(unix)]
impl Drop for StalledFile {
    fn drop(&mut self) {
        let _ = self.release.send(());
    }
}

#[cfg(unix)]
#[test]
fn cancelling_ends_a_probe_the_pipeline_never_answers() {
    let fixture = Fixture::new("probe-cancel");
    let video = std::fs::read(fixture.vp8_video()).unwrap_or_default();
    let stalled = StalledFile::new(&fixture, "stalled.webm", &video[..64.min(video.len())]);
    let cancel = Cancel::default();
    let (done, result) = mpsc::channel();
    let (target, thumbnail) = (uri(&stalled.path), fixture.dir.join("still.jpg"));
    let probing = cancel.clone();
    std::thread::spawn(move || {
        probe(&target, &thumbnail, &probing, |result| {
            let _ = done.send(result);
        });
    });
    assert!(
        result.recv_timeout(Duration::from_millis(500)).is_err(),
        "the probe ended without being cancelled"
    );

    cancel.cancel();
    match result.recv_timeout(WAIT) {
        Ok(probed) => assert_eq!(probed.err(), Some(Failure::Cancelled)),
        Err(_) => panic!("cancelling did not end the probe"),
    }
    drop(stalled);
}

#[test]
fn a_probe_cancelled_before_it_starts_ends_at_once() {
    let fixture = Fixture::new("probe-cancel-early");
    let path = fixture.vp8_video();
    let cancel = Cancel::default();
    cancel.cancel();
    let probed = probe_now(&uri(&path), &fixture.dir.join("still.jpg"), &cancel);
    assert_eq!(probed.err(), Some(Failure::Cancelled));
}

#[test]
fn a_missing_decoder_is_named_by_player_and_probe() {
    let fixture = Fixture::new("missing");
    let path = fixture.vp8_video();
    let _hidden = WithoutVp8Decoders::hide();

    let player = match Player::create(Kind::Video) {
        Ok(player) => player,
        Err(error) => panic!("creating the player failed: {error}"),
    };
    let id = player.id;
    player.open(uri(&path));
    let deadline = Instant::now() + WAIT;
    let failed = loop {
        let left = deadline.saturating_duration_since(Instant::now());
        let Ok(json) = fixture.events.recv_timeout(left) else {
            panic!("the player never failed");
        };
        let event: Value = serde_json::from_str(&json).unwrap_or_default();
        assert_ne!(event["type"], "initialized", "played without a decoder");
        if event["player"] == id && event["type"] == "failed" {
            break event;
        }
    };
    assert_eq!(failed["failure"]["kind"], "missingPlugins");
    let plugins = failed["failure"]["plugins"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    assert!(
        plugins.iter().any(|plugin| plugin["installerDetail"]
            .as_str()
            .is_some_and(|detail| detail.contains("video/x-vp8"))),
        "{plugins:?}"
    );
    player::dispose(id);
    player.wait_until_stopped();

    let probed = probe_now(
        &uri(&path),
        &fixture.dir.join("still.jpg"),
        &Cancel::default(),
    );
    assert!(
        matches!(probed, Err(Failure::MissingPlugins { ref plugins }) if !plugins.is_empty()),
        "{probed:?}"
    );
}

/// The ports events were posted to, through a stand-in for
/// `NativeApi.postCObject`.
static POSTED_TO: Mutex<Vec<i64>> = Mutex::new(Vec::new());

unsafe extern "C" fn record_post(port: i64, _message: *mut DartCObject) -> bool {
    POSTED_TO
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .push(port);
    true
}

fn posted_to() -> Vec<i64> {
    POSTED_TO
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone()
}

/// A hot restart starts a new isolate with a new port, while a probe of the
/// old one may still be running.
fn hot_restart(port: i64) {
    unsafe { meteor_gst_init(record_post, port) };
}

#[test]
fn a_probe_answers_the_isolate_that_asked_even_after_a_hot_restart() {
    let fixture = Fixture::new("probe-port");
    let path = fixture.vp8_video();
    hot_restart(1);
    let (Ok(uri), Ok(thumbnail)) = (
        CString::new(uri(&path)),
        CString::new(fixture.dir.join("still.jpg").to_string_lossy().into_owned()),
    ) else {
        panic!("the paths contain NUL");
    };
    POSTED_TO
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clear();
    unsafe { meteor_gst_probe_video(1, uri.as_ptr(), thumbnail.as_ptr()) };
    hot_restart(2);

    let deadline = Instant::now() + WAIT;
    while posted_to().is_empty() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(posted_to(), vec![1]);
}

#[test]
fn starting_an_isolate_releases_the_players_of_the_one_before() {
    let fixture = Fixture::new("restart");
    let path = fixture.vp8_video();
    hot_restart(1);
    let player = match Player::create(Kind::Video) {
        Ok(player) => player,
        Err(error) => panic!("creating the player failed: {error}"),
    };
    let id = player.id;
    player.open(uri(&path));
    fixture.next(id, "initialized");
    player.play();
    fixture.next(id, "playing");

    hot_restart(2);
    assert!(player::get(id).is_none());
    player.wait_until_stopped();
    assert_eq!(player.state(), gst::State::Null);
}

/// The failure the probe answered `request` with.
#[cfg(unix)]
fn probe_failure(fixture: &Fixture, request: i64) -> Value {
    let deadline = Instant::now() + WAIT;
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        let Ok(json) = fixture.events.recv_timeout(left) else {
            panic!("probe {request} never answered");
        };
        let event: Value = serde_json::from_str(&json).unwrap_or_default();
        if event["type"] == "probed" && event["request"] == request {
            return event["failure"].clone();
        }
    }
}

#[cfg(unix)]
fn start_probe(request: i64, path: &Path, thumbnail: &Path) {
    let (Ok(uri), Ok(thumbnail)) = (
        CString::new(uri(path)),
        CString::new(thumbnail.to_string_lossy().into_owned()),
    ) else {
        panic!("the paths contain NUL");
    };
    unsafe { meteor_gst_probe_video(request, uri.as_ptr(), thumbnail.as_ptr()) };
}

#[cfg(unix)]
#[test]
fn a_stuck_probe_ends_when_dart_cancels_it_or_its_isolate_goes() {
    let fixture = Fixture::new("probe-cancel-ffi");
    let video = std::fs::read(fixture.vp8_video()).unwrap_or_default();
    let thumbnail = fixture.dir.join("still.jpg");
    hot_restart(1);

    let start = &video[..64.min(video.len())];
    let first = StalledFile::new(&fixture, "first.webm", start);
    start_probe(1, &first.path, &thumbnail);
    crate::ffi::meteor_gst_cancel_probe(1);
    assert_eq!(probe_failure(&fixture, 1)["kind"], "cancelled");

    let second = StalledFile::new(&fixture, "second.webm", start);
    start_probe(2, &second.path, &thumbnail);
    hot_restart(2);
    assert_eq!(probe_failure(&fixture, 2)["kind"], "cancelled");
}
