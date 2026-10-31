//! Video frames on their way to a Flutter texture.
//!
//! The appsink's streaming thread puts the newest frame into a [`FrameSlot`]
//! and tells Flutter one is available. Flutter's raster thread later takes
//! it out through the C glue, whose texture then owns it: Flutter reads the
//! buffer only after the copy callback returned, so the texture keeps it
//! until its next copy, on that same thread, replaces it.

use std::ffi::c_void;
use std::sync::{Arc, Mutex, OnceLock};

/// Implemented by the plugin's C glue on top of `FlTextureRegistrar`. Any
/// thread may call it: the glue does its registrar work on Flutter's
/// platform thread.
#[repr(C)]
pub struct TextureApi {
    /// Registers a texture that reads from `slot`, which it keeps a reference
    /// to until it is destroyed. Returns the texture, or null, and writes its
    /// Flutter id to `id`.
    pub create: unsafe extern "C" fn(slot: *const FrameSlot, id: *mut i64) -> *mut c_void,
    pub frame_available: unsafe extern "C" fn(texture: *mut c_void),
    /// Unregisters the texture and gives up the caller's handle to it. The
    /// texture lets go of the slot, but lives on for a later player: Flutter's
    /// raster thread may still be copying from it.
    pub destroy: unsafe extern "C" fn(texture: *mut c_void),
}

static API: OnceLock<TextureApi> = OnceLock::new();

pub fn install(api: TextureApi) {
    let _ = API.set(api);
}

pub struct Frame {
    pub data: Vec<u8>,
    pub width: u32,
    pub height: u32,
}

#[derive(Default)]
struct Frames {
    pending: Option<Box<Frame>>,
    /// The buffer of a frame Flutter is done with, to write the next one in.
    spare: Option<Vec<u8>>,
}

#[derive(Default)]
pub struct FrameSlot {
    frames: Mutex<Frames>,
}

impl FrameSlot {
    fn lock(&self) -> std::sync::MutexGuard<'_, Frames> {
        self.frames
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Writes a tightly packed RGBA frame from rows `stride` bytes apart.
    pub fn put(&self, source: &[u8], width: u32, height: u32, stride: usize) {
        let row = width as usize * 4;
        let mut data = self.lock().spare.take().unwrap_or_default();
        data.clear();
        data.reserve(row * height as usize);
        if stride == row {
            let end = (row * height as usize).min(source.len());
            data.extend_from_slice(&source[..end]);
        } else {
            for line in source.chunks(stride).take(height as usize) {
                data.extend_from_slice(&line[..row.min(line.len())]);
            }
        }
        if data.len() != row * height as usize {
            return;
        }
        let mut frames = self.lock();
        if let Some(dropped) = frames.pending.replace(Box::new(Frame {
            data,
            width,
            height,
        })) {
            frames.spare = Some(dropped.data);
        }
    }

    /// The frame put since the last call, for the caller to own.
    pub fn take(&self) -> Option<Box<Frame>> {
        self.lock().pending.take()
    }

    /// Takes back a frame's buffer to write a later frame in.
    pub fn recycle(&self, frame: Frame) {
        self.lock().spare = Some(frame.data);
    }
}

/// A registered Flutter texture, unregistered on drop.
pub struct Texture {
    handle: *mut c_void,
    pub id: i64,
}

// The C glue moves every use of the handle to Flutter's platform thread, so
// it may be passed to it from any thread.
unsafe impl Send for Texture {}
unsafe impl Sync for Texture {}

impl Texture {
    pub fn register(slot: &Arc<FrameSlot>) -> Option<Self> {
        let api = API.get()?;
        let mut id = 0i64;
        let raw = Arc::into_raw(slot.clone());
        let handle = unsafe { (api.create)(raw, &mut id) };
        if handle.is_null() {
            // The glue took no reference, so this one is still ours.
            drop(unsafe { Arc::from_raw(raw) });
            return None;
        }
        Some(Self { handle, id })
    }

    pub fn frame_available(&self) {
        if let Some(api) = API.get() {
            unsafe { (api.frame_available)(self.handle) };
        }
    }
}

impl Drop for Texture {
    fn drop(&mut self) {
        if let Some(api) = API.get() {
            unsafe { (api.destroy)(self.handle) };
        }
    }
}

/// Gives the C glue's reference to a slot back.
///
/// # Safety
/// `slot` must come from [`Texture::register`] and be released once.
pub unsafe fn release(slot: *const FrameSlot) {
    if !slot.is_null() {
        drop(unsafe { Arc::from_raw(slot) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn padded_rows_are_packed() {
        let slot = FrameSlot::default();
        let mut source = Vec::new();
        for row in 0..2u8 {
            source.extend_from_slice(&[row; 8]);
            source.extend_from_slice(&[0xff; 4]);
        }
        slot.put(&source, 2, 2, 12);
        let Some(frame) = slot.take() else {
            panic!("no frame to show");
        };
        assert_eq!((frame.width, frame.height), (2, 2));
        assert_eq!(frame.data, [[0u8; 8], [1u8; 8]].concat());
    }

    #[test]
    fn a_frame_taken_outlives_its_slot() {
        let slot = Arc::new(FrameSlot::default());
        slot.put(&[7; 4], 1, 1, 4);
        let frame = slot.take();
        drop(slot);
        assert_eq!(frame.map(|frame| frame.data), Some(vec![7; 4]));
    }

    #[test]
    fn only_the_newest_frame_is_taken_once() {
        let slot = FrameSlot::default();
        slot.put(&[1; 4], 1, 1, 4);
        slot.put(&[2; 4], 1, 1, 4);
        assert_eq!(slot.take().map(|frame| frame.data), Some(vec![2; 4]));
        assert!(slot.take().is_none(), "the texture keeps showing its own");
    }

    #[test]
    fn a_recycled_buffer_takes_the_next_frame() {
        let slot = FrameSlot::default();
        slot.put(&[1; 4], 1, 1, 4);
        let Some(frame) = slot.take() else {
            panic!("no frame to show");
        };
        let buffer = frame.data.as_ptr();
        slot.recycle(*frame);
        slot.put(&[2; 4], 1, 1, 4);
        assert_eq!(slot.take().map(|frame| frame.data.as_ptr()), Some(buffer));
    }

    #[test]
    fn a_truncated_frame_is_dropped() {
        let slot = FrameSlot::default();
        slot.put(&[1; 4], 2, 2, 8);
        assert!(slot.take().is_none());
    }
}
