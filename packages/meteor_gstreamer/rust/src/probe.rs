//! A video's size, length and still frame, read before it is sent.
//!
//! Each step waits for what GStreamer always answers it with: a state change
//! or seek ends in ASYNC_DONE or an error, and once the sink prerolled its
//! frame is there to take. A file that makes the pipeline wait forever
//! instead is ended by whoever asked, through [`Cancel`].

use crate::failure::{self, Failure, MissingPlugin};
use gstreamer as gst;
use gstreamer::prelude::*;
use gstreamer_app as gst_app;
use gstreamer_video as gst_video;
use image::{ImageEncoder, RgbImage, codecs::jpeg::JpegEncoder, imageops::FilterType};
use serde::Serialize;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Names the message that wakes a cancelled probe.
const CANCEL: &str = "meteor-probe-cancel";
/// Where in the video the still frame is taken, unless it is shorter: the
/// very first frame is often black.
const STILL_AT: Duration = Duration::from_secs(1);
const MAX_THUMBNAIL_SIDE: u32 = 800;
const JPEG_QUALITY: u8 = 80;

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VideoProbe {
    pub width: u32,
    pub height: u32,
    pub duration_ms: Option<u64>,
    /// Written as JPEG to the path the probe was given.
    pub thumbnail_width: u32,
    pub thumbnail_height: u32,
}

/// Ends a probe from another thread, before or while it runs.
#[derive(Clone, Default)]
pub struct Cancel(Arc<Mutex<Cancelling>>);

#[derive(Default)]
struct Cancelling {
    cancelled: bool,
    /// The bus the probe waits on, once it has one.
    bus: Option<gst::Bus>,
}

impl Cancel {
    fn lock(&self) -> std::sync::MutexGuard<'_, Cancelling> {
        self.0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub fn cancel(&self) {
        let mut state = self.lock();
        state.cancelled = true;
        if let Some(bus) = &state.bus {
            let _ = bus.post(cancel_message());
        }
    }

    /// Lets a cancel wake whoever waits on `bus`; a message posted before
    /// they wait stays queued for them.
    fn watch(&self, bus: &gst::Bus) -> Result<(), Failure> {
        let mut state = self.lock();
        if state.cancelled {
            return Err(Failure::Cancelled);
        }
        state.bus = Some(bus.clone());
        Ok(())
    }
}

fn cancel_message() -> gst::Message {
    gst::message::Application::new(gst::Structure::new_empty(CANCEL))
}

/// Gives `answer` the result before the pipeline is stopped, which waits
/// for its streaming threads: a source blocked reading holds that up until
/// it reads again, which a cancelled probe must not wait for.
pub fn probe(
    uri: &str,
    thumbnail_path: &Path,
    cancel: &Cancel,
    answer: impl FnOnce(Result<VideoProbe, Failure>),
) {
    let Ok(playbin) = gst::ElementFactory::make("playbin").build() else {
        answer(Err(Failure::Unavailable));
        return;
    };
    answer(run(&playbin, uri, thumbnail_path, cancel));
    let _ = playbin.set_state(gst::State::Null);
}

fn run(
    playbin: &gst::Element,
    uri: &str,
    thumbnail_path: &Path,
    cancel: &Cancel,
) -> Result<VideoProbe, Failure> {
    let caps = gst_video::VideoCapsBuilder::new()
        .format(gst_video::VideoFormat::Rgb)
        .build();
    let sink = gst_app::AppSink::builder()
        .caps(&caps)
        .max_buffers(1)
        .drop(true)
        .build();
    playbin.set_property_from_str("flags", "video");
    playbin.set_property("uri", uri);
    playbin.set_property("video-sink", &sink);
    if let Ok(flip) = gst::ElementFactory::make("videoflip").build() {
        flip.set_property_from_str("video-direction", "auto");
        playbin.set_property("video-filter", flip);
    }
    let bus = playbin.bus().ok_or(Failure::Other)?;
    cancel.watch(&bus)?;
    let mut missing = Vec::new();

    if playbin.set_state(gst::State::Paused).is_err() {
        return Err(posted_failure(&bus, &missing));
    }
    wait(&bus, &mut missing)?;
    if !missing.is_empty() {
        return Err(Failure::MissingPlugins { plugins: missing });
    }

    let duration = playbin.query_duration::<gst::ClockTime>();
    let still_at = match duration {
        Some(duration)
            if duration < gst::ClockTime::from_nseconds(STILL_AT.as_nanos() as u64 * 2) =>
        {
            duration / 3
        }
        _ => gst::ClockTime::from_nseconds(STILL_AT.as_nanos() as u64),
    };
    if playbin
        .seek_simple(gst::SeekFlags::FLUSH | gst::SeekFlags::ACCURATE, still_at)
        .is_ok()
    {
        wait(&bus, &mut missing)?;
    }

    // Prerolled by now, unless the stream ended before any frame, so this
    // only takes what is there.
    let sample = sink
        .try_pull_preroll(gst::ClockTime::ZERO)
        .ok_or(Failure::Unsupported)?;
    let (frame, width, height) = rgb_frame(&sample).ok_or(Failure::Unsupported)?;
    let thumbnail = shrink(frame);
    write_jpeg(&thumbnail, thumbnail_path).map_err(|_| Failure::Other)?;
    Ok(VideoProbe {
        width,
        height,
        duration_ms: duration.map(gst::ClockTime::mseconds),
        thumbnail_width: thumbnail.width(),
        thumbnail_height: thumbnail.height(),
    })
}

/// Waits for the pending state change or seek to finish, fail or be
/// cancelled.
fn wait(bus: &gst::Bus, missing: &mut Vec<MissingPlugin>) -> Result<(), Failure> {
    loop {
        let Some(message) = bus.timed_pop(gst::ClockTime::NONE) else {
            return Err(Failure::Other);
        };
        match message.view() {
            gst::MessageView::AsyncDone(_) => return Ok(()),
            gst::MessageView::Error(error) => {
                return Err(Failure::from_error(&error.error(), missing));
            }
            gst::MessageView::Eos(_) => return Err(Failure::Unsupported),
            gst::MessageView::Application(application)
                if application
                    .structure()
                    .is_some_and(|structure| structure.name() == CANCEL) =>
            {
                return Err(Failure::Cancelled);
            }
            gst::MessageView::Element(_) => {
                if let Some(plugin) = failure::missing_plugin(&message) {
                    failure::remember(missing, plugin);
                }
            }
            _ => {}
        }
    }
}

/// Why a state change failed right away, from the error the failing element
/// posted before it returned.
fn posted_failure(bus: &gst::Bus, missing: &[MissingPlugin]) -> Failure {
    while let Some(message) = bus.pop() {
        if let gst::MessageView::Error(error) = message.view() {
            return Failure::from_error(&error.error(), missing);
        }
    }
    Failure::Other
}

fn rgb_frame(sample: &gst::Sample) -> Option<(RgbImage, u32, u32)> {
    let info = gst_video::VideoInfo::from_caps(sample.caps()?).ok()?;
    let map = sample.buffer()?.map_readable().ok()?;
    let (width, height) = (info.width(), info.height());
    let stride = usize::try_from(*info.stride().first()?).ok()?;
    let row = width as usize * 3;
    let mut pixels = Vec::with_capacity(row * height as usize);
    for line in map.as_slice().chunks(stride).take(height as usize) {
        pixels.extend_from_slice(line.get(..row)?);
    }
    let frame = RgbImage::from_raw(width, height, pixels)?;
    Some((frame, width, height))
}

fn shrink(frame: RgbImage) -> RgbImage {
    let (width, height) = frame.dimensions();
    let longest = width.max(height);
    if longest <= MAX_THUMBNAIL_SIDE {
        return frame;
    }
    let scale = f64::from(MAX_THUMBNAIL_SIDE) / f64::from(longest);
    let target_width = ((f64::from(width) * scale).round() as u32).max(1);
    let target_height = ((f64::from(height) * scale).round() as u32).max(1);
    image::imageops::resize(&frame, target_width, target_height, FilterType::Triangle)
}

fn write_jpeg(frame: &RgbImage, path: &Path) -> image::ImageResult<()> {
    let file = std::fs::File::create(path)?;
    let mut writer = std::io::BufWriter::new(file);
    JpegEncoder::new_with_quality(&mut writer, JPEG_QUALITY).write_image(
        frame.as_raw(),
        frame.width(),
        frame.height(),
        image::ExtendedColorType::Rgb8,
    )
}
