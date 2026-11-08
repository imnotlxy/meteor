use crate::{GrayPlane, QrCode, decode_with};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};

/// Decodes the frames it is offered on a thread of its own, one at a time.
/// A frame offered while it is still busy with the last one is dropped
/// rather than queued: a camera keeps sending newer ones.
///
/// The thread ends once the decoder is dropped.
pub struct Decoder {
    shared: Arc<Shared>,
}

struct Shared {
    state: Mutex<State>,
    wake: Condvar,
}

#[derive(Default)]
struct State {
    frame: Option<Frame>,
    /// The buffer of the frame decoded last, to copy the next one into.
    spare: Vec<u8>,
    /// From when a frame is taken in until its code has been reported.
    busy: bool,
    closed: bool,
}

/// Rows packed without padding.
struct Frame {
    luma: Vec<u8>,
    width: u32,
    height: u32,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

impl Decoder {
    /// `on_code` is called on the decoder's thread with each code read,
    /// except one that is the same as the code read just before it, as a
    /// camera held still over a code sees it frame after frame.
    pub fn new(on_code: impl FnMut(QrCode) + Send + 'static) -> std::io::Result<Self> {
        let shared = Arc::new(Shared {
            state: Mutex::default(),
            wake: Condvar::new(),
        });
        let worker = shared.clone();
        std::thread::Builder::new()
            .name("meteor-qr".into())
            .spawn(move || run(&worker, on_code))?;
        Ok(Self { shared })
    }

    /// Copies `plane` in for the decoder's thread to read, unless that is
    /// still busy or `plane` is shorter than its dimensions say. Returns
    /// whether it was taken. Never waits for a decode.
    pub fn offer(&self, plane: &GrayPlane) -> bool {
        if !plane.is_complete() {
            return false;
        }
        let mut state = self.shared.lock();
        if state.busy || state.closed {
            return false;
        }
        let mut luma = std::mem::take(&mut state.spare);
        plane.pack_into(&mut luma);
        state.frame = Some(Frame {
            luma,
            width: plane.width,
            height: plane.height,
        });
        state.busy = true;
        self.shared.wake.notify_one();
        true
    }
}

impl Drop for Decoder {
    fn drop(&mut self) {
        self.shared.lock().closed = true;
        self.shared.wake.notify_one();
    }
}

fn run(shared: &Shared, mut on_code: impl FnMut(QrCode)) {
    let mut last: Option<QrCode> = None;
    let mut packed = Vec::new();
    loop {
        let frame = {
            let mut state = shared.lock();
            loop {
                if state.closed {
                    return;
                }
                if let Some(frame) = state.frame.take() {
                    break frame;
                }
                state = shared
                    .wake
                    .wait(state)
                    .unwrap_or_else(|poisoned| poisoned.into_inner());
            }
        };
        let plane = GrayPlane {
            data: &frame.luma,
            width: frame.width,
            height: frame.height,
            stride: frame.width as usize,
        };
        if let Some(code) = decode_with(&plane, &mut packed)
            && last.as_ref() != Some(&code)
        {
            last = Some(code.clone());
            on_code(code);
        }
        let mut state = shared.lock();
        state.spare = frame.luma;
        state.busy = false;
    }
}
