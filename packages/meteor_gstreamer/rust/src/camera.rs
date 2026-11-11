//! Live camera frames for the QR scanner: one pipeline per open camera,
//! from the camera through a `tee` to a preview texture and, as grayscale,
//! to a QR decoder.
//!
//! Outside Flatpak the cameras are whatever GStreamer's device monitor
//! finds, V4L2 or PipeWire; inside it, the PipeWire remote the camera portal
//! opens. Each pipeline runs from its own control thread, like a player, so
//! no Flutter thread waits on a camera. Both branches drop frames rather
//! than queue them: the preview shows the newest, and the decoder takes one
//! only when it is done with the last.

use crate::events::{Event, emit};
use crate::portal;
use crate::texture::{FrameSlot, Texture};
use gio::prelude::*;
use gstreamer as gst;
use gstreamer::prelude::*;
use gstreamer_app as gst_app;
use gstreamer_video as gst_video;
use serde::Serialize;
use std::collections::HashMap;
use std::ffi::c_void;
use std::os::fd::{AsRawFd, OwnedFd};
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex, MutexGuard};

/// `meteor_qr_decoder_offer` of the hub library.
pub type OfferFrame = unsafe extern "C" fn(
    decoder: *const c_void,
    data: *const u8,
    len: usize,
    width: u32,
    height: u32,
    stride: usize,
) -> bool;

/// `meteor_qr_decoder_release` of the hub library.
pub type ReleaseDecoder = unsafe extern "C" fn(decoder: *const c_void);

/// A handle to a QR decoder in another library, which the camera owns and
/// gives up once its pipeline stopped.
pub struct FrameSink {
    decoder: *const c_void,
    offer: OfferFrame,
    release: ReleaseDecoder,
}

// The decoder's functions may be called from any thread.
unsafe impl Send for FrameSink {}
unsafe impl Sync for FrameSink {}

impl FrameSink {
    /// # Safety
    /// `decoder` must be a live handle the sink may own, for `offer` and
    /// `release` to be called with.
    pub unsafe fn new(decoder: *const c_void, offer: OfferFrame, release: ReleaseDecoder) -> Self {
        Self {
            decoder,
            offer,
            release,
        }
    }

    fn offer(&self, data: &[u8], width: u32, height: u32, stride: usize) {
        unsafe {
            (self.offer)(
                self.decoder,
                data.as_ptr(),
                data.len(),
                width,
                height,
                stride,
            )
        };
    }
}

impl Drop for FrameSink {
    fn drop(&mut self) {
        unsafe { (self.release)(self.decoder) };
    }
}

/// Why there is no picture, told apart by the portal's answer and the
/// domain of GStreamer's errors, never their text.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum CameraFailure {
    /// The user, or the portal on their behalf, refused camera access.
    PermissionDenied,
    NoCamera,
    /// Another application, such as a call, has the camera.
    Busy,
    /// GStreamer, or a plugin the camera needs, is missing.
    Unavailable,
    Other,
}

impl CameraFailure {
    pub fn from_error(error: &gst::glib::Error) -> Self {
        if let Some(resource) = error.kind::<gst::ResourceError>() {
            return match resource {
                gst::ResourceError::Busy => Self::Busy,
                gst::ResourceError::NotAuthorized => Self::PermissionDenied,
                gst::ResourceError::NotFound => Self::NoCamera,
                _ => Self::Other,
            };
        }
        if error.matches(gst::CoreError::MissingPlugin)
            || error.matches(gst::StreamError::CodecNotFound)
        {
            return Self::Unavailable;
        }
        Self::Other
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CameraInfo {
    pub id: String,
    pub name: String,
}

/// Makes a source element for one camera.
pub(crate) type OpenSource = Box<dyn Fn() -> Result<gst::Element, CameraFailure> + Send + Sync>;

/// The cameras one listing found, which cameras are opened from until the
/// one who asked for it releases it.
pub(crate) struct Listing {
    devices: Vec<(CameraInfo, OpenSource)>,
    /// The portal's PipeWire remote the devices are on, inside Flatpak. Each
    /// camera opened from it keeps it too, for as long as it runs.
    remote: Option<Arc<OwnedFd>>,
}

impl Listing {
    pub(crate) fn new(devices: Vec<(String, OpenSource)>, remote: Option<OwnedFd>) -> Self {
        let devices = devices
            .into_iter()
            .map(|(name, open)| {
                let id = NEXT_DEVICE.fetch_add(1, Ordering::Relaxed).to_string();
                (CameraInfo { id, name }, open)
            })
            .collect();
        Self {
            devices,
            remote: remote.map(Arc::new),
        }
    }

    pub(crate) fn cameras(&self) -> Vec<CameraInfo> {
        self.devices.iter().map(|(info, _)| info.clone()).collect()
    }

    #[cfg(test)]
    pub(crate) fn remote(&self) -> Option<std::sync::Weak<OwnedFd>> {
        self.remote.as_ref().map(Arc::downgrade)
    }
}

/// A listing by its request: still looking, which cancelling stops, or
/// found.
enum Lookup {
    Pending(gio::Cancellable),
    Ready(Listing),
}

static LOOKUPS: Mutex<Option<HashMap<i64, Lookup>>> = Mutex::new(None);
static NEXT_DEVICE: AtomicI64 = AtomicI64::new(1);

fn lookups() -> MutexGuard<'static, Option<HashMap<i64, Lookup>>> {
    lock(&LOOKUPS)
}

/// Starts the listing `request`, which [`release`] cancels from then on.
pub(crate) fn begin(request: i64) -> gio::Cancellable {
    let cancel = gio::Cancellable::new();
    let replaced = lookups()
        .get_or_insert_with(HashMap::new)
        .insert(request, Lookup::Pending(cancel.clone()));
    cancel_lookup(replaced);
    cancel
}

/// Keeps what the listing `request` found and returns what to tell, unless
/// it was released while it looked: then what it found is dropped here.
pub(crate) fn finish(
    request: i64,
    found: Result<Listing, CameraFailure>,
) -> Option<Result<Vec<CameraInfo>, CameraFailure>> {
    let mut lookups = lookups();
    let all = lookups.as_mut()?;
    if !matches!(all.get(&request), Some(Lookup::Pending(_))) {
        return None;
    }
    match found {
        Ok(listing) => {
            let cameras = listing.cameras();
            all.insert(request, Lookup::Ready(listing));
            Some(Ok(cameras))
        }
        Err(failure) => {
            all.remove(&request);
            Some(Err(failure))
        }
    }
}

/// Lets go of the listing `request`: stops it looking, or drops what it
/// found. Cameras opened from it keep running.
pub fn release(request: i64) {
    let released = lookups().as_mut().and_then(|all| all.remove(&request));
    cancel_lookup(released);
}

fn release_all() {
    let all = lookups().take().unwrap_or_default();
    for lookup in all.into_values() {
        cancel_lookup(Some(lookup));
    }
}

/// Outside the lock, as cancelling runs the waiting side's handlers.
fn cancel_lookup(lookup: Option<Lookup>) {
    if let Some(Lookup::Pending(cancel)) = lookup {
        cancel.cancel();
    }
}

/// Looks for the cameras, asking the portal for access first inside
/// Flatpak, which waits for as long as the user takes to answer.
pub(crate) fn discover(cancel: &gio::Cancellable) -> Result<Listing, CameraFailure> {
    let (devices, remote) = if portal::in_flatpak() {
        let remote = portal::open_camera_remote(cancel)?;
        (portal_devices(&remote)?, Some(remote))
    } else {
        (monitored_devices()?, None)
    };
    let devices = devices
        .into_iter()
        .map(|device| {
            let name = device.display_name().to_string();
            let open: OpenSource = Box::new(move || {
                device
                    .create_element(None)
                    .map_err(|_| CameraFailure::Unavailable)
            });
            (name, open)
        })
        .collect();
    Ok(Listing::new(devices, remote))
}

/// Whether there is a camera to list, found without asking the user for
/// access, as the portal would.
pub(crate) fn is_present(cancel: &gio::Cancellable) -> Result<bool, CameraFailure> {
    if portal::in_flatpak() {
        portal::is_camera_present(cancel)
    } else {
        Ok(!monitored_devices()?.is_empty())
    }
}

fn monitored_devices() -> Result<Vec<gst::Device>, CameraFailure> {
    let monitor = gst::DeviceMonitor::new();
    monitor.add_filter(Some("Video/Source"), None);
    // Starting runs each provider's probe once; the devices are known after.
    monitor.start().map_err(|_| CameraFailure::Unavailable)?;
    let devices = monitor.devices().into_iter().collect();
    monitor.stop();
    Ok(devices)
}

fn portal_devices(remote: &OwnedFd) -> Result<Vec<gst::Device>, CameraFailure> {
    let provider = gst::DeviceProviderFactory::by_name("pipewiredeviceprovider")
        .ok_or(CameraFailure::Unavailable)?;
    provider.set_property("fd", remote.as_raw_fd());
    provider.start().map_err(|_| CameraFailure::Unavailable)?;
    let devices = provider
        .devices()
        .into_iter()
        .filter(|device| device.has_classes("Video/Source"))
        .collect();
    provider.stop();
    Ok(devices)
}

/// A source element for the camera `id` of the listing `request`, with the
/// remote it is on, which the camera has to keep.
pub fn source_for(
    request: i64,
    id: &str,
) -> Result<(gst::Element, Option<Arc<OwnedFd>>), CameraFailure> {
    let lookups = lookups();
    let Some(Lookup::Ready(listing)) = lookups.as_ref().and_then(|all| all.get(&request)) else {
        return Err(CameraFailure::NoCamera);
    };
    let (_, open) = listing
        .devices
        .iter()
        .find(|(info, _)| info.id == id)
        .ok_or(CameraFailure::NoCamera)?;
    let source = open()?;
    if let Some(remote) = &listing.remote
        && source.has_property("fd")
    {
        source.set_property("fd", remote.as_raw_fd());
    }
    Ok((source, listing.remote.clone()))
}

enum Command {
    Bus(gst::Message),
    Shutdown,
}

/// What the appsinks' streaming threads share with the control thread.
struct Outputs {
    camera: i64,
    slot: Arc<FrameSlot>,
    texture: Mutex<Option<Texture>>,
    started: AtomicBool,
    sink: Mutex<Option<FrameSink>>,
}

impl Outputs {
    fn show(&self, sample: &gst::Sample) {
        let Some((info, map)) = mapped(sample) else {
            return;
        };
        let stride = info.stride().first().copied().unwrap_or(0).max(0) as usize;
        self.slot
            .put(map.as_slice(), info.width(), info.height(), stride);
        if let Some(texture) = lock(&self.texture).as_ref() {
            texture.frame_available();
        }
        if !self.started.swap(true, Ordering::SeqCst) {
            emit(&Event::CameraStarted {
                camera: self.camera,
                width: info.width(),
                height: info.height(),
            });
        }
    }

    fn scan(&self, sample: &gst::Sample) {
        let Some((info, map)) = mapped(sample) else {
            return;
        };
        let stride = info.stride().first().copied().unwrap_or(0).max(0) as usize;
        if let Some(sink) = lock(&self.sink).as_ref() {
            sink.offer(map.as_slice(), info.width(), info.height(), stride);
        }
    }
}

fn mapped(
    sample: &gst::Sample,
) -> Option<(
    gst_video::VideoInfo,
    gst::BufferMap<'_, gst::buffer::Readable>,
)> {
    let info = gst_video::VideoInfo::from_caps(sample.caps()?).ok()?;
    let map = sample.buffer()?.map_readable().ok()?;
    Some((info, map))
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub struct Camera {
    pub id: i64,
    pub texture_id: Option<i64>,
    commands: Sender<Command>,
    #[cfg(test)]
    pipeline: gst::Pipeline,
}

static CAMERAS: Mutex<Option<HashMap<i64, Arc<Camera>>>> = Mutex::new(None);
static NEXT_CAMERA: AtomicI64 = AtomicI64::new(1);

fn cameras() -> MutexGuard<'static, Option<HashMap<i64, Arc<Camera>>>> {
    lock(&CAMERAS)
}

/// Stops every camera and lets go of every listing, as a hot restart left
/// them behind.
pub fn close_all() {
    release_all();
    let all = cameras().take().unwrap_or_default();
    for camera in all.into_values() {
        let _ = camera.commands.send(Command::Shutdown);
    }
}

/// An id for a camera that could not be opened, for its failure.
pub fn reserve_id() -> i64 {
    NEXT_CAMERA.fetch_add(1, Ordering::Relaxed)
}

pub fn close(id: i64) {
    let camera = cameras().as_mut().and_then(|all| all.remove(&id));
    if let Some(camera) = camera {
        let _ = camera.commands.send(Command::Shutdown);
    }
}

impl Camera {
    /// Starts showing `source`, handing its frames to `sink` as well. The
    /// camera reports `cameraStarted` with its first frame, or
    /// `cameraFailed`.
    /// `remote` is what `source` reads from, kept until the pipeline stopped.
    pub fn open(
        source: gst::Element,
        remote: Option<Arc<OwnedFd>>,
        sink: Option<FrameSink>,
    ) -> Result<Arc<Self>, CameraFailure> {
        let id = NEXT_CAMERA.fetch_add(1, Ordering::Relaxed);
        let outputs = Arc::new(Outputs {
            camera: id,
            slot: Arc::default(),
            texture: Mutex::new(None),
            started: AtomicBool::new(false),
            sink: Mutex::new(sink),
        });
        let pipeline = build(id, source, &outputs).map_err(|_| CameraFailure::Unavailable)?;
        let texture = Texture::register(&outputs.slot);
        let texture_id = texture.as_ref().map(|texture| texture.id);
        *lock(&outputs.texture) = texture;

        let (commands, receiver) = channel();
        if let Some(bus) = pipeline.bus() {
            let forward = commands.clone();
            bus.set_sync_handler(move |_, message| {
                let _ = forward.send(Command::Bus(message.clone()));
                gst::BusSyncReply::Drop
            });
        }
        let camera = Arc::new(Self {
            id,
            texture_id,
            commands,
            #[cfg(test)]
            pipeline: pipeline.clone(),
        });
        cameras()
            .get_or_insert_with(HashMap::new)
            .insert(id, camera.clone());
        let control = Control {
            id,
            pipeline,
            outputs,
            remote,
            failed: false,
        };
        let spawned = std::thread::Builder::new()
            .name(format!("meteor-camera-{id}"))
            .spawn(move || control.run(receiver));
        if spawned.is_err() {
            close(id);
            return Err(CameraFailure::Other);
        }
        Ok(camera)
    }

    #[cfg(test)]
    pub fn pipeline(&self) -> &gst::Pipeline {
        &self.pipeline
    }
}

fn make(factory: &str) -> Result<gst::Element, gst::glib::BoolError> {
    gst::ElementFactory::make(factory).build()
}

/// Keeps the newest frame only, so a branch that falls behind never holds
/// the camera or the other branch back.
fn leaky_queue() -> Result<gst::Element, gst::glib::BoolError> {
    let queue = make("queue")?;
    queue.set_property("max-size-buffers", 1u32);
    queue.set_property("max-size-bytes", 0u32);
    queue.set_property("max-size-time", 0u64);
    queue.set_property_from_str("leaky", "downstream");
    Ok(queue)
}

fn frame_sink(
    format: gst_video::VideoFormat,
    on_sample: impl Fn(&gst::Sample) + Send + Sync + 'static,
) -> gst_app::AppSink {
    let sink = gst_app::AppSink::builder()
        .caps(&gst_video::VideoCapsBuilder::new().format(format).build())
        .max_buffers(1)
        .drop(true)
        .sync(false)
        .enable_last_sample(false)
        .build();
    sink.set_callbacks(
        gst_app::AppSinkCallbacks::builder()
            .new_sample(move |sink| {
                if let Ok(sample) = sink.pull_sample() {
                    on_sample(&sample);
                }
                Ok(gst::FlowSuccess::Ok)
            })
            .build(),
    );
    sink
}

/// `source ! capsfilter ! decodebin ! videoconvert ! tee`, then from the tee
/// RGBA to the preview and GRAY8 to the decoder. `decodebin` passes raw
/// video through and decodes what webcams send compressed, such as MJPEG.
/// The caps keep the frames in system memory: left to itself, `v4l2src`
/// offers DMA buffers, which `videoconvert` cannot read.
fn build(
    id: i64,
    source: gst::Element,
    outputs: &Arc<Outputs>,
) -> Result<gst::Pipeline, gst::glib::BoolError> {
    let pipeline = gst::Pipeline::with_name(&format!("meteor-camera-{id}"));
    let in_memory = make("capsfilter")?;
    let mut caps = gst::Caps::builder("video/x-raw").build();
    caps.merge(gst::Caps::builder("image/jpeg").build());
    in_memory.set_property("caps", caps);
    let decode = make("decodebin")?;
    let convert = make("videoconvert")?;
    let tee = make("tee")?;
    let (preview_queue, preview_convert) = (leaky_queue()?, make("videoconvert")?);
    let (scan_queue, scan_convert) = (leaky_queue()?, make("videoconvert")?);
    let (shown, scanned) = (outputs.clone(), outputs.clone());
    let preview = frame_sink(gst_video::VideoFormat::Rgba, move |sample| {
        shown.show(sample)
    });
    let scan = frame_sink(gst_video::VideoFormat::Gray8, move |sample| {
        scanned.scan(sample)
    });
    pipeline.add_many([
        &source,
        &in_memory,
        &decode,
        &convert,
        &tee,
        &preview_queue,
        &preview_convert,
        preview.upcast_ref(),
        &scan_queue,
        &scan_convert,
        scan.upcast_ref(),
    ])?;
    gst::Element::link_many([&source, &in_memory, &decode])?;
    gst::Element::link_many([&convert, &tee])?;
    gst::Element::link_many([&tee, &preview_queue, &preview_convert, preview.upcast_ref()])?;
    gst::Element::link_many([&tee, &scan_queue, &scan_convert, scan.upcast_ref()])?;
    let convert_input = convert.static_pad("sink");
    decode.connect_pad_added(move |_, pad| {
        if let Some(input) = &convert_input
            && !input.is_linked()
        {
            let _ = pad.link(input);
        }
    });
    Ok(pipeline)
}

struct Control {
    id: i64,
    pipeline: gst::Pipeline,
    outputs: Arc<Outputs>,
    remote: Option<Arc<OwnedFd>>,
    failed: bool,
}

impl Control {
    fn run(mut self, commands: Receiver<Command>) {
        // A camera that cannot start posts why on the bus.
        let _ = self.pipeline.set_state(gst::State::Playing);
        while let Ok(command) = commands.recv() {
            match command {
                Command::Shutdown => break,
                Command::Bus(message) => self.handle_message(&message),
            }
        }
        lock(&self.outputs.texture).take();
        let _ = self.pipeline.set_state(gst::State::Null);
        self.remote.take();
        // The streaming threads have stopped, so nothing offers frames any
        // more: the decoder can go.
        lock(&self.outputs.sink).take();
        if let Some(bus) = self.pipeline.bus() {
            bus.unset_sync_handler();
        }
    }

    fn handle_message(&mut self, message: &gst::Message) {
        use gst::MessageView;
        match message.view() {
            MessageView::Error(error) => self.fail(CameraFailure::from_error(&error.error())),
            // A camera does not end; one that was unplugged, or a source that
            // ran out, has stopped for good.
            MessageView::Eos(_) => self.fail(CameraFailure::Other),
            _ => {}
        }
    }

    fn fail(&mut self, failure: CameraFailure) {
        if self.failed {
            return;
        }
        self.failed = true;
        let _ = self.pipeline.set_state(gst::State::Null);
        emit(&Event::CameraFailed {
            camera: self.id,
            failure,
        });
    }
}
