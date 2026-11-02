//! One `playbin` per player, controlled from its own thread.
//!
//! Dart's commands and the pipeline's bus messages are queued to that
//! thread, which is the only one that changes the pipeline's state. Flutter's
//! threads therefore never wait on a state change, and a player's commands
//! and messages are handled in the order they happened.

use crate::events::{Event, emit};
use crate::failure::{self, Failure, MissingPlugin};
use crate::texture::{FrameSlot, Texture};
use gstreamer as gst;
use gstreamer::prelude::*;
use gstreamer_app as gst_app;
use gstreamer_video as gst_video;
use std::collections::HashMap;
use std::sync::atomic::{AtomicI64, AtomicU32, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Video,
    Audio,
}

enum Command {
    Open(String),
    Play,
    Pause,
    Seek(gst::ClockTime),
    Rate(f64),
    Looping(bool),
    Bus(gst::Message),
    Shutdown,
}

/// What the appsink's streaming thread shares with the rest of the player.
struct VideoOutput {
    slot: Arc<FrameSlot>,
    texture: Mutex<Option<Texture>>,
    width: AtomicU32,
    height: AtomicU32,
}

impl VideoOutput {
    fn show(&self, sample: &gst::Sample) {
        let (Some(buffer), Some(caps)) = (sample.buffer(), sample.caps()) else {
            return;
        };
        let Ok(info) = gst_video::VideoInfo::from_caps(caps) else {
            return;
        };
        let Ok(map) = buffer.map_readable() else {
            return;
        };
        let stride = info.stride().first().copied().unwrap_or(0).max(0) as usize;
        self.width.store(info.width(), Ordering::Relaxed);
        self.height.store(info.height(), Ordering::Relaxed);
        self.slot
            .put(map.as_slice(), info.width(), info.height(), stride);
        if let Some(texture) = self
            .texture
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .as_ref()
        {
            texture.frame_available();
        }
    }

    fn release_texture(&self) {
        self.texture
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
    }
}

pub struct Player {
    pub id: i64,
    pub texture_id: Option<i64>,
    playbin: gst::Element,
    commands: Sender<Command>,
}

static PLAYERS: Mutex<Option<HashMap<i64, Arc<Player>>>> = Mutex::new(None);
static NEXT_ID: AtomicI64 = AtomicI64::new(1);

fn players() -> std::sync::MutexGuard<'static, Option<HashMap<i64, Arc<Player>>>> {
    PLAYERS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub fn get(id: i64) -> Option<Arc<Player>> {
    players().as_ref()?.get(&id).cloned()
}

/// Stops and releases every player, as a hot restart left them behind.
pub fn dispose_all() {
    let all = players().take().unwrap_or_default();
    for player in all.into_values() {
        player.send(Command::Shutdown);
    }
}

pub fn dispose(id: i64) {
    let player = players().as_mut().and_then(|all| all.remove(&id));
    if let Some(player) = player {
        player.send(Command::Shutdown);
    }
}

impl Player {
    pub fn create(kind: Kind) -> Result<Arc<Self>, gst::glib::BoolError> {
        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        let playbin = gst::ElementFactory::make("playbin")
            .name(format!("meteor-player-{id}"))
            .build()?;
        let (commands, receiver) = channel();

        let output = match kind {
            Kind::Video => {
                playbin.set_property_from_str(
                    "flags",
                    "video+audio+soft-volume+deinterlace+soft-colorbalance",
                );
                let output = Arc::new(VideoOutput {
                    slot: Arc::default(),
                    texture: Mutex::new(None),
                    width: AtomicU32::new(0),
                    height: AtomicU32::new(0),
                });
                playbin.set_property("video-sink", video_sink(&output));
                if let Some(flip) = orientation_filter() {
                    playbin.set_property("video-filter", flip);
                }
                let texture = Texture::register(&output.slot);
                *output
                    .texture
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner()) = texture;
                Some(output)
            }
            Kind::Audio => {
                playbin.set_property_from_str("flags", "audio+soft-volume");
                if let Ok(scaletempo) = gst::ElementFactory::make("scaletempo").build() {
                    playbin.set_property("audio-filter", scaletempo);
                }
                None
            }
        };
        let texture_id = output.as_ref().and_then(|output| {
            output
                .texture
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .as_ref()
                .map(|texture| texture.id)
        });

        if let Some(bus) = playbin.bus() {
            let forward = commands.clone();
            bus.set_sync_handler(move |_, message| {
                let _ = forward.send(Command::Bus(message.clone()));
                gst::BusSyncReply::Drop
            });
        }

        let player = Arc::new(Self {
            id,
            texture_id,
            playbin: playbin.clone(),
            commands,
        });
        players()
            .get_or_insert_with(HashMap::new)
            .insert(id, player.clone());

        let control = Control {
            id,
            kind,
            playbin,
            output,
            want_playing: false,
            rate: 1.0,
            looping: false,
            initialized: false,
            completed: false,
            failed: false,
            pending_seek: None,
            seeking: false,
            missing: Vec::new(),
        };
        let spawned = std::thread::Builder::new()
            .name(format!("meteor-gst-{id}"))
            .spawn(move || control.run(receiver));
        if spawned.is_err() {
            dispose(id);
            return Err(gst::glib::bool_error!("Could not start the player thread"));
        }
        Ok(player)
    }

    /// Waits for a disposed player's pipeline to stop, so a test does not
    /// end while its streaming threads still run.
    #[cfg(test)]
    pub fn wait_until_stopped(&self) {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while self.playbin.current_state() != gst::State::Null
            && std::time::Instant::now() < deadline
        {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
    }

    #[cfg(test)]
    pub fn state(&self) -> gst::State {
        self.playbin.current_state()
    }

    fn send(&self, command: Command) {
        let _ = self.commands.send(command);
    }

    pub fn open(&self, uri: String) {
        self.send(Command::Open(uri));
    }

    pub fn play(&self) {
        self.send(Command::Play);
    }

    pub fn pause(&self) {
        self.send(Command::Pause);
    }

    pub fn seek(&self, position_ms: u64) {
        self.send(Command::Seek(gst::ClockTime::from_mseconds(position_ms)));
    }

    pub fn set_rate(&self, rate: f64) {
        self.send(Command::Rate(rate));
    }

    pub fn set_looping(&self, looping: bool) {
        self.send(Command::Looping(looping));
    }

    /// Thread-safe in GStreamer, so set directly rather than queued.
    pub fn set_volume(&self, volume: f64) {
        self.playbin.set_property("volume", volume.clamp(0.0, 1.0));
    }

    pub fn position_ms(&self) -> u64 {
        position_ms(&self.playbin)
    }
}

fn position_ms(playbin: &gst::Element) -> u64 {
    playbin
        .query_position::<gst::ClockTime>()
        .map(gst::ClockTime::mseconds)
        .unwrap_or(0)
}

fn duration_ms(playbin: &gst::Element) -> Option<u64> {
    playbin
        .query_duration::<gst::ClockTime>()
        .map(gst::ClockTime::mseconds)
}

fn video_sink(output: &Arc<VideoOutput>) -> gst_app::AppSink {
    let caps = gst_video::VideoCapsBuilder::new()
        .format(gst_video::VideoFormat::Rgba)
        .build();
    let sink = gst_app::AppSink::builder()
        .caps(&caps)
        .max_buffers(1)
        .drop(true)
        .enable_last_sample(false)
        .build();
    let (on_sample, on_preroll) = (output.clone(), output.clone());
    sink.set_callbacks(
        gst_app::AppSinkCallbacks::builder()
            .new_sample(move |sink| {
                if let Ok(sample) = sink.pull_sample() {
                    on_sample.show(&sample);
                }
                Ok(gst::FlowSuccess::Ok)
            })
            // Shows the frame a paused player stopped or seeked at.
            .new_preroll(move |sink| {
                if let Ok(sample) = sink.pull_preroll() {
                    on_preroll.show(&sample);
                }
                Ok(gst::FlowSuccess::Ok)
            })
            .build(),
    );
    sink
}

/// Turns videos recorded in portrait on phones upright; optional, as it
/// comes with gst-plugins-good like most of what playback needs anyway.
fn orientation_filter() -> Option<gst::Element> {
    let flip = gst::ElementFactory::make("videoflip").build().ok()?;
    flip.set_property_from_str("video-direction", "auto");
    Some(flip)
}

struct Control {
    id: i64,
    kind: Kind,
    playbin: gst::Element,
    output: Option<Arc<VideoOutput>>,
    want_playing: bool,
    rate: f64,
    looping: bool,
    initialized: bool,
    /// At the end of the stream, where playing again starts over.
    completed: bool,
    failed: bool,
    /// Asked for before the pipeline could seek.
    pending_seek: Option<gst::ClockTime>,
    seeking: bool,
    missing: Vec<MissingPlugin>,
}

impl Control {
    fn run(mut self, commands: Receiver<Command>) {
        while let Ok(command) = commands.recv() {
            match command {
                Command::Shutdown => break,
                Command::Bus(message) => self.handle_message(&message),
                command => self.handle_command(command),
            }
        }
        if let Some(output) = &self.output {
            output.release_texture();
        }
        let _ = self.playbin.set_state(gst::State::Null);
        if let Some(bus) = self.playbin.bus() {
            bus.unset_sync_handler();
        }
    }

    fn handle_command(&mut self, command: Command) {
        match command {
            Command::Open(uri) => {
                self.playbin.set_property("uri", uri);
                // A failure is posted on the bus, with what caused it.
                let _ = self.playbin.set_state(gst::State::Paused);
            }
            Command::Play => {
                self.want_playing = true;
                if self.initialized && !self.failed {
                    if self.completed {
                        self.completed = false;
                        self.seek_to(gst::ClockTime::ZERO);
                    }
                    let _ = self.playbin.set_state(gst::State::Playing);
                }
            }
            Command::Pause => {
                self.want_playing = false;
                if self.initialized && !self.failed {
                    let _ = self.playbin.set_state(gst::State::Paused);
                }
            }
            Command::Seek(position) => {
                let end = duration_ms(&self.playbin).map(gst::ClockTime::from_mseconds);
                if self.failed {
                    // A failed pipeline is stopped and never seeks, so
                    // nothing else would answer.
                    emit(&Event::SeekDone {
                        player: self.id,
                        position_ms: position.mseconds(),
                    });
                } else if self.completed && end.is_some_and(|end| position >= end) {
                    // Seeking a finished player to its end, as video_player
                    // does, would only end it again.
                    emit(&Event::SeekDone {
                        player: self.id,
                        position_ms: position.mseconds(),
                    });
                } else if self.initialized {
                    self.completed = false;
                    self.seek_to(position);
                } else {
                    self.pending_seek = Some(position);
                }
            }
            Command::Rate(rate) => {
                if rate > 0.0 && (rate - self.rate).abs() > f64::EPSILON {
                    self.rate = rate;
                    if self.initialized {
                        let position = self
                            .playbin
                            .query_position::<gst::ClockTime>()
                            .unwrap_or(gst::ClockTime::ZERO);
                        self.seek_to(position);
                    }
                }
            }
            Command::Looping(looping) => self.looping = looping,
            Command::Bus(_) | Command::Shutdown => {}
        }
    }

    fn seek_to(&mut self, position: gst::ClockTime) {
        let flags = gst::SeekFlags::FLUSH | gst::SeekFlags::ACCURATE;
        let sought = self.playbin.seek(
            self.rate,
            flags,
            gst::SeekType::Set,
            position,
            gst::SeekType::None,
            gst::ClockTime::NONE,
        );
        if sought.is_ok() {
            self.seeking = true;
        } else {
            emit(&Event::SeekDone {
                player: self.id,
                position_ms: position_ms(&self.playbin),
            });
        }
    }

    fn handle_message(&mut self, message: &gst::Message) {
        use gst::MessageView;
        let from_pipeline = message.src() == Some(self.playbin.upcast_ref::<gst::Object>());
        match message.view() {
            MessageView::Element(_) => {
                if let Some(plugin) = failure::missing_plugin(message) {
                    failure::remember(&mut self.missing, plugin);
                }
            }
            MessageView::Error(error) => {
                self.fail(Failure::from_error(&error.error(), &self.missing))
            }
            MessageView::AsyncDone(_) => self.handle_async_done(),
            MessageView::StateChanged(change) if from_pipeline => {
                let playing = change.current() == gst::State::Playing;
                let was_playing = change.old() == gst::State::Playing;
                if playing != was_playing {
                    emit(&Event::Playing {
                        player: self.id,
                        playing,
                        position_ms: position_ms(&self.playbin),
                    });
                }
            }
            MessageView::DurationChanged(_) if self.initialized => {
                emit(&Event::DurationChanged {
                    player: self.id,
                    duration_ms: duration_ms(&self.playbin),
                });
            }
            MessageView::Eos(_) => self.handle_end_of_stream(),
            _ => {}
        }
    }

    fn handle_async_done(&mut self) {
        if self.failed {
            return;
        }
        if !self.initialized {
            // A video whose picture cannot be decoded still prerolls on its
            // sound, which is no way to watch it.
            if self.kind == Kind::Video && !self.missing.is_empty() {
                self.fail(Failure::MissingPlugins {
                    plugins: self.missing.clone(),
                });
                return;
            }
            self.initialized = true;
            let (width, height) = self.output.as_ref().map_or((0, 0), |output| {
                (
                    output.width.load(Ordering::Relaxed),
                    output.height.load(Ordering::Relaxed),
                )
            });
            emit(&Event::Initialized {
                player: self.id,
                duration_ms: duration_ms(&self.playbin),
                width,
                height,
            });
            // Prerolling ran at the default rate, so a rate set before then
            // only takes hold through a seek.
            let pending_seek = self.pending_seek.take();
            if pending_seek.is_some() || (self.rate - 1.0).abs() > f64::EPSILON {
                self.seek_to(pending_seek.unwrap_or(gst::ClockTime::ZERO));
                return;
            }
            if self.want_playing {
                let _ = self.playbin.set_state(gst::State::Playing);
            }
            return;
        }
        if self.seeking {
            self.seeking = false;
            emit(&Event::SeekDone {
                player: self.id,
                position_ms: position_ms(&self.playbin),
            });
            if self.want_playing && !self.completed {
                let _ = self.playbin.set_state(gst::State::Playing);
            }
        }
    }

    fn handle_end_of_stream(&mut self) {
        if self.looping {
            self.seek_to(gst::ClockTime::ZERO);
            return;
        }
        self.completed = true;
        self.want_playing = false;
        let position = duration_ms(&self.playbin).unwrap_or_else(|| position_ms(&self.playbin));
        let _ = self.playbin.set_state(gst::State::Paused);
        emit(&Event::Completed {
            player: self.id,
            position_ms: position,
        });
    }

    fn fail(&mut self, failure: Failure) {
        if self.failed {
            return;
        }
        self.failed = true;
        self.want_playing = false;
        let _ = self.playbin.set_state(gst::State::Null);
        emit(&Event::Failed {
            player: self.id,
            failure,
        });
    }
}
