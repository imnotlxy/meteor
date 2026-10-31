//! Posting strings to a Dart `ReceivePort` through `NativeApi.postCObject`.
//!
//! Written out rather than taken from allo-isolate: this library is loaded
//! with the plugin before Dart opens the hub, so every symbol it exports
//! shadows the hub's own. allo-isolate exports `store_dart_post_cobject`,
//! and with it here the hub's events would never have reached Dart.

use std::ffi::{CString, c_char};

pub type PostCObject = unsafe extern "C" fn(port: i64, message: *mut DartCObject) -> bool;

/// `Dart_CObject_kString` in `dart_native_api.h`.
const DART_COBJECT_STRING: i32 = 5;

/// `Dart_CObject` with only the variant used here. The padding covers the
/// largest member of its value union, five pointer-sized words.
#[repr(C)]
pub struct DartCObject {
    kind: i32,
    value: DartCObjectValue,
}

#[repr(C)]
union DartCObjectValue {
    as_string: *const c_char,
    _largest: [usize; 5],
}

#[derive(Clone, Copy)]
pub struct DartPort {
    post: PostCObject,
    port: i64,
}

impl DartPort {
    pub fn new(post: PostCObject, port: i64) -> Self {
        Self { post, port }
    }

    /// Dart copies the string before this returns. Dropped when it contains
    /// a NUL byte, which JSON escapes.
    pub fn post(&self, text: String) -> bool {
        let Ok(text) = CString::new(text) else {
            return false;
        };
        let mut object = DartCObject {
            kind: DART_COBJECT_STRING,
            value: DartCObjectValue {
                as_string: text.as_ptr(),
            },
        };
        // SAFETY: `post` is Dart's `NativeApi.postCObject`, which takes any
        // port and copies the message before returning.
        unsafe { (self.post)(self.port, &mut object) }
    }
}
