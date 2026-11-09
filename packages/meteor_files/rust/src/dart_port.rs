//! Posting replies to a Dart `ReceivePort` through `NativeApi.postCObject`,
//! as lists of strings, byte lists, external byte lists and lists.
//!
//! Written out rather than taken from allo-isolate, whose exported
//! `store_dart_post_cobject` would shadow the hub's own.

use std::ffi::{CString, c_char, c_void};

pub type PostCObject = unsafe extern "C" fn(port: i64, message: *mut DartCObject) -> bool;

/// `Dart_CObject_Type` in `dart_native_api.h`.
const DART_COBJECT_STRING: i32 = 5;
const DART_COBJECT_ARRAY: i32 = 6;
const DART_COBJECT_TYPED_DATA: i32 = 7;
const DART_COBJECT_EXTERNAL_TYPED_DATA: i32 = 8;
/// `Dart_TypedData_kUint8` in `dart_api.h`.
const DART_TYPED_DATA_UINT8: i32 = 2;

/// `Dart_CObject` with only the variants used here. The padding covers the
/// largest member of its value union, five pointer-sized words.
#[repr(C)]
pub struct DartCObject {
    kind: i32,
    value: DartCObjectValue,
}

#[repr(C)]
union DartCObjectValue {
    as_string: *const c_char,
    as_array: DartArray,
    as_typed_data: DartTypedData,
    as_external_typed_data: DartExternalTypedData,
    _largest: [usize; 5],
}

#[repr(C)]
#[derive(Clone, Copy)]
struct DartArray {
    length: isize,
    values: *mut *mut DartCObject,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct DartTypedData {
    kind: i32,
    length: isize,
    values: *const u8,
}

/// `Dart_HandleFinalizer` in `dart_api.h`.
pub type Finalizer = unsafe extern "C" fn(isolate_callback_data: *mut c_void, peer: *mut c_void);

#[repr(C)]
#[derive(Clone, Copy)]
struct DartExternalTypedData {
    kind: i32,
    length: isize,
    data: *mut u8,
    peer: *mut c_void,
    callback: Finalizer,
}

pub enum Value {
    Text(String),
    Bytes(Vec<u8>),
    /// Bytes Dart reads in place, until it calls `finalizer` with `peer`
    /// once the list is gone.
    External {
        data: *mut u8,
        length: usize,
        peer: *mut c_void,
        finalizer: Finalizer,
    },
    List(Vec<Value>),
}

/// A [`Value`] as `Dart_CObject`s, which point into the value and into each
/// other, so both stay alive and in place until the message is posted.
struct Encoded {
    object: Box<DartCObject>,
    _text: Option<CString>,
    _items: Vec<Encoded>,
    _pointers: Vec<*mut DartCObject>,
}

fn encode(value: &Value) -> Option<Encoded> {
    Some(match value {
        Value::Text(text) => {
            let text = CString::new(text.as_str()).ok()?;
            let object = DartCObject {
                kind: DART_COBJECT_STRING,
                value: DartCObjectValue {
                    as_string: text.as_ptr(),
                },
            };
            Encoded {
                object: Box::new(object),
                _text: Some(text),
                _items: Vec::new(),
                _pointers: Vec::new(),
            }
        }
        Value::Bytes(bytes) => Encoded {
            object: Box::new(DartCObject {
                kind: DART_COBJECT_TYPED_DATA,
                value: DartCObjectValue {
                    as_typed_data: DartTypedData {
                        kind: DART_TYPED_DATA_UINT8,
                        length: isize::try_from(bytes.len()).ok()?,
                        values: bytes.as_ptr(),
                    },
                },
            }),
            _text: None,
            _items: Vec::new(),
            _pointers: Vec::new(),
        },
        Value::External {
            data,
            length,
            peer,
            finalizer,
        } => Encoded {
            object: Box::new(DartCObject {
                kind: DART_COBJECT_EXTERNAL_TYPED_DATA,
                value: DartCObjectValue {
                    as_external_typed_data: DartExternalTypedData {
                        kind: DART_TYPED_DATA_UINT8,
                        length: isize::try_from(*length).ok()?,
                        data: *data,
                        peer: *peer,
                        callback: *finalizer,
                    },
                },
            }),
            _text: None,
            _items: Vec::new(),
            _pointers: Vec::new(),
        },
        Value::List(values) => {
            let mut items = values.iter().map(encode).collect::<Option<Vec<_>>>()?;
            let mut pointers: Vec<*mut DartCObject> = items
                .iter_mut()
                .map(|item| &mut *item.object as *mut DartCObject)
                .collect();
            let object = DartCObject {
                kind: DART_COBJECT_ARRAY,
                value: DartCObjectValue {
                    as_array: DartArray {
                        length: isize::try_from(pointers.len()).ok()?,
                        values: pointers.as_mut_ptr(),
                    },
                },
            };
            Encoded {
                object: Box::new(object),
                _text: None,
                _items: items,
                _pointers: pointers,
            }
        }
    })
}

#[derive(Clone, Copy)]
pub struct DartPort {
    post: PostCObject,
    port: i64,
}

// SAFETY: a port is a number, and `postCObject` takes any port from any
// thread.
unsafe impl Send for DartPort {}

impl DartPort {
    pub fn new(post: PostCObject, port: i64) -> Self {
        Self { post, port }
    }

    /// Dart copies the message before this returns, except for external
    /// bytes, which it owns from then on when this returns true. Dropped
    /// when a string contains a NUL byte.
    pub fn post(&self, value: &Value) -> bool {
        let Some(mut encoded) = encode(value) else {
            return false;
        };
        // SAFETY: `post` is Dart's `NativeApi.postCObject`, which takes any
        // port and copies the message before returning; `encoded` and
        // `value` keep everything it points to alive until then.
        unsafe { (self.post)(self.port, &mut *encoded.object) }
    }
}

/// What tests posting through a fake `postCObject` need to see of a message.
#[cfg(test)]
pub mod inspect {
    use super::{DART_COBJECT_ARRAY, DART_COBJECT_EXTERNAL_TYPED_DATA, DartCObject, Finalizer};
    use std::ffi::c_void;

    pub struct External {
        pub data: Vec<u8>,
        pub peer: *mut c_void,
        pub finalizer: Finalizer,
    }

    /// The external bytes in a message that is a list of them.
    ///
    /// # Safety
    ///
    /// `message` is what [`super::DartPort::post`] passed on.
    pub unsafe fn externals(message: *mut DartCObject) -> Vec<External> {
        // SAFETY: as the caller promises; the kinds say which union member
        // was written.
        unsafe {
            assert_eq!((*message).kind, DART_COBJECT_ARRAY);
            let array = (*message).value.as_array;
            (0..array.length)
                .map(|index| {
                    let item = *array.values.offset(index);
                    assert_eq!((*item).kind, DART_COBJECT_EXTERNAL_TYPED_DATA);
                    let external = (*item).value.as_external_typed_data;
                    External {
                        data: std::slice::from_raw_parts(
                            external.data,
                            external.length.unsigned_abs(),
                        )
                        .to_vec(),
                        peer: external.peer,
                        finalizer: external.callback,
                    }
                })
                .collect()
        }
    }
}
