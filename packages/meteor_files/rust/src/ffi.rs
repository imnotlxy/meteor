//! The functions Dart binds to in `lib/src/native_clipboard.dart`.
//!
//! A copy takes two calls: the image is made ready on a thread of its own,
//! which answers on a port, and then put on the clipboard by a second call on
//! the platform thread, where the clipboard is to be used.

use std::ffi::{CStr, c_char, c_void};

use crate::clipboard::{Copied, ImageToCopy, Paste};
use crate::dart_port::{DartPort, PostCObject, Value};
use crate::handoff;
#[cfg(target_os = "macos")]
use crate::macos as platform;
#[cfg(windows)]
use crate::windows as platform;

fn text(text: &str) -> Value {
    Value::Text(text.to_owned())
}

/// A list whose first item names what the clipboard held.
fn paste_reply(paste: Paste) -> Value {
    Value::List(match paste {
        Paste::Nothing => vec![text("nothing")],
        Paste::Files(paths) => vec![
            text("files"),
            Value::List(paths.into_iter().map(Value::Text).collect()),
        ],
        Paste::Image { bytes, mime_type } => {
            vec![text("image"), text(mime_type), Value::Bytes(bytes)]
        }
        Paste::ImageError(error) => vec![text("imageError"), text(error.name())],
    })
}

/// Answers on `port` with what a paste should attach.
///
/// # Safety
///
/// Called on the platform thread; `post` is `NativeApi.postCObject`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_files_clipboard_paste(post: PostCObject, port: i64) {
    let port = DartPort::new(post, port);
    platform::paste(move |paste| {
        port.post(&paste_reply(paste));
    });
}

/// Answers on `port` with the prepared copy, as a byte list holding the
/// address to hand to [`meteor_files_clipboard_copy`] along with the list,
/// or with nothing when the PNG does not decode. The copy is freed with the
/// list unless [`meteor_files_clipboard_copy`] took it over.
///
/// # Safety
///
/// `png` and `original` point to as many bytes as their lengths say, or are
/// null with a length of zero; `original_mime_type` is null or a
/// NUL-terminated string; `post` is `NativeApi.postCObject`. All are read
/// before this returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_files_clipboard_prepare_copy(
    png: *const u8,
    png_length: usize,
    original: *const u8,
    original_length: usize,
    original_mime_type: *const c_char,
    post: PostCObject,
    port: i64,
) {
    // SAFETY: as the caller promises.
    let image = unsafe {
        ImageToCopy {
            png: bytes(png, png_length),
            original: bytes(original, original_length),
            original_mime_type: (!original_mime_type.is_null()).then(|| {
                CStr::from_ptr(original_mime_type)
                    .to_string_lossy()
                    .into_owned()
            }),
        }
    };
    let port = DartPort::new(post, port);
    std::thread::spawn(move || {
        match platform::prepare_copy(image) {
            Some(prepared) => handoff::post(&port, prepared),
            None => port.post(&Value::List(Vec::new())),
        };
    });
}

/// Puts a prepared copy on the clipboard, which takes it over: 0 when it is
/// there, 1 when another app held the clipboard, 2 when it failed or was
/// taken over before.
///
/// # Safety
///
/// Called on the platform thread with an address
/// [`meteor_files_clipboard_prepare_copy`] answered, while Dart passes the
/// list it came in as `_list`, which keeps the copy from being freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_files_clipboard_copy(
    prepared: *mut c_void,
    _list: *mut c_void,
) -> i32 {
    // SAFETY: as the caller promises.
    let Some(prepared) = (unsafe { handoff::take::<platform::PreparedCopy>(prepared) }) else {
        return 2;
    };
    match platform::copy(prepared) {
        Copied::Done => 0,
        #[cfg(windows)]
        Copied::Busy => 1,
        Copied::Failed => 2,
    }
}

/// Writes how many prepared copies are held for Dart, were posted, and could
/// not be posted, to `counts`.
///
/// # Safety
///
/// `counts` points to three writable numbers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_files_clipboard_prepared_counts(counts: *mut i64) {
    // SAFETY: as the caller promises.
    unsafe { std::slice::from_raw_parts_mut(counts, 3) }.copy_from_slice(&handoff::counts());
}

/// # Safety
///
/// `pointer` points to `length` bytes, or `length` is zero.
unsafe fn bytes(pointer: *const u8, length: usize) -> Vec<u8> {
    if pointer.is_null() || length == 0 {
        return Vec::new();
    }
    // SAFETY: as the caller promises.
    unsafe { std::slice::from_raw_parts(pointer, length) }.to_vec()
}
