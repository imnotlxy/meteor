//! Handing a value over to Dart so that exactly one side frees it.
//!
//! The value goes into a slot that Dart gets as an external byte list holding
//! the slot's address. Whoever comes first takes the value out of the slot:
//! Dart when it hands the address back, or the list's finalizer when Dart
//! dropped the list without doing so, which the VM also runs when the port or
//! the isolate went away with the message still queued.

use std::ffi::c_void;
use std::sync::Mutex;
use std::sync::atomic::{AtomicI64, Ordering};

use crate::dart_port::{DartPort, Value};

struct Slot<T> {
    /// The slot's own address, as the bytes Dart reads.
    address: [u8; 8],
    value: Mutex<Option<T>>,
}

struct Counts {
    /// Values in slots nobody took them out of yet.
    held: AtomicI64,
    /// Slots Dart got.
    posted: AtomicI64,
    /// Slots that could not be posted.
    unposted: AtomicI64,
}

impl Counts {
    const fn new() -> Self {
        Self {
            held: AtomicI64::new(0),
            posted: AtomicI64::new(0),
            unposted: AtomicI64::new(0),
        }
    }
}

/// The counts of the process, which Dart's tests read.
#[cfg(not(test))]
fn counted() -> &'static Counts {
    static COUNTS: Counts = Counts::new();
    &COUNTS
}

/// The counts of the thread, as the tests here post, take and finalize on
/// their own thread beside each other in one process.
#[cfg(test)]
fn counted() -> &'static Counts {
    thread_local! {
        static COUNTS: &'static Counts = Box::leak(Box::new(Counts::new()));
    }
    COUNTS.with(|counts| *counts)
}

/// Values held, slots posted and slots that could not be posted, for tests
/// of who frees what.
pub fn counts() -> [i64; 3] {
    let counts = counted();
    [&counts.held, &counts.posted, &counts.unposted].map(|count| count.load(Ordering::SeqCst))
}

/// Posts `value` to `port` as a list holding its slot, to be taken out with
/// [`take`]. Drops it when the post fails.
pub fn post<T: Send>(port: &DartPort, value: T) -> bool {
    counted().held.fetch_add(1, Ordering::SeqCst);
    let slot = Box::into_raw(Box::new(Slot {
        address: [0; 8],
        value: Mutex::new(Some(value)),
    }));
    // SAFETY: `slot` was just allocated and nobody else has it yet.
    let data = unsafe {
        (*slot).address = (slot as usize as u64).to_ne_bytes();
        (*slot).address.as_mut_ptr()
    };
    let message = Value::List(vec![Value::External {
        data,
        length: 8,
        peer: slot.cast(),
        finalizer: finalize::<T>,
    }]);
    if port.post(&message) {
        counted().posted.fetch_add(1, Ordering::SeqCst);
        true
    } else {
        counted().unposted.fetch_add(1, Ordering::SeqCst);
        // SAFETY: a refused message leaves the slot with the caller.
        unsafe { free::<T>(slot.cast()) };
        false
    }
}

/// Takes the value out of the slot at `address`, or `None` when it was taken
/// before.
///
/// # Safety
///
/// `address` was posted by [`post`] with the same `T`, and the list holding
/// it is alive for the whole call, so its finalizer cannot run meanwhile.
pub unsafe fn take<T>(address: *mut c_void) -> Option<T> {
    // SAFETY: as the caller promises.
    let slot = unsafe { &*address.cast::<Slot<T>>() };
    let taken = slot
        .value
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .take();
    if taken.is_some() {
        counted().held.fetch_sub(1, Ordering::SeqCst);
    }
    taken
}

/// Frees a slot and, unless it was taken, its value.
///
/// # Safety
///
/// `slot` came from [`post`] with the same `T` and is freed only once.
unsafe fn free<T>(slot: *mut c_void) {
    // SAFETY: as the caller promises.
    let slot = unsafe { Box::from_raw(slot.cast::<Slot<T>>()) };
    let value = slot
        .value
        .into_inner()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if value.is_some() {
        counted().held.fetch_sub(1, Ordering::SeqCst);
    }
}

/// The VM calls this once the list is gone, on whatever thread it collects
/// or discards it on.
unsafe extern "C" fn finalize<T>(_isolate_callback_data: *mut c_void, peer: *mut c_void) {
    // SAFETY: the VM calls a list's finalizer once, with the peer it was
    // posted with.
    unsafe { free::<T>(peer) };
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::sync::Arc;
    use std::sync::atomic::AtomicUsize;

    use super::{counts, post, take};
    use crate::dart_port::inspect::{External, externals};
    use crate::dart_port::{DartCObject, DartPort};

    /// Counts its drops.
    struct Tracked(Arc<AtomicUsize>);

    impl Drop for Tracked {
        fn drop(&mut self) {
            self.0.fetch_add(1, super::Ordering::SeqCst);
        }
    }

    fn tracked() -> (Tracked, Arc<AtomicUsize>) {
        let drops = Arc::new(AtomicUsize::new(0));
        (Tracked(drops.clone()), drops)
    }

    thread_local! {
        static POSTED: RefCell<Vec<External>> = const { RefCell::new(Vec::new()) };
    }

    unsafe extern "C" fn enqueue(_port: i64, message: *mut DartCObject) -> bool {
        // SAFETY: `message` is what the port passed on.
        let posted = unsafe { externals(message) };
        POSTED.with_borrow_mut(|all| all.extend(posted));
        true
    }

    unsafe extern "C" fn refuse(_port: i64, _message: *mut DartCObject) -> bool {
        false
    }

    fn posted() -> External {
        POSTED.with_borrow_mut(|all| {
            assert_eq!(all.len(), 1, "one slot is posted");
            all.remove(0)
        })
    }

    fn finalize(external: &External) {
        // SAFETY: as the VM would, once.
        unsafe { (external.finalizer)(std::ptr::null_mut(), external.peer) };
    }

    #[test]
    fn a_refused_post_drops_the_value() {
        let (value, drops) = tracked();
        assert!(!post(&DartPort::new(refuse, 1), value));
        assert_eq!(drops.load(super::Ordering::SeqCst), 1);
        assert_eq!(counts(), [0, 0, 1]);
    }

    #[test]
    fn the_posted_bytes_are_the_slot_address() {
        let (value, _drops) = tracked();
        assert!(post(&DartPort::new(enqueue, 1), value));
        let external = posted();
        let address = u64::from_ne_bytes(
            external
                .data
                .as_slice()
                .try_into()
                .unwrap_or_else(|error| panic!("eight bytes: {error}")),
        );
        assert_eq!(address as usize, external.peer as usize);
        finalize(&external);
    }

    #[test]
    fn a_list_dropped_without_a_copy_drops_the_value_once() {
        let (value, drops) = tracked();
        assert!(post(&DartPort::new(enqueue, 1), value));
        assert_eq!(counts(), [1, 1, 0]);
        assert_eq!(drops.load(super::Ordering::SeqCst), 0);
        finalize(&posted());
        assert_eq!(drops.load(super::Ordering::SeqCst), 1);
        assert_eq!(counts(), [0, 1, 0]);
    }

    #[test]
    fn a_taken_value_is_left_alone_by_the_finalizer() {
        let (value, drops) = tracked();
        assert!(post(&DartPort::new(enqueue, 1), value));
        let external = posted();
        // SAFETY: the slot is alive until `finalize`.
        let taken = unsafe { take::<Tracked>(external.peer) };
        assert!(taken.is_some());
        // SAFETY: as above.
        assert!(unsafe { take::<Tracked>(external.peer) }.is_none());
        assert_eq!(counts(), [0, 1, 0]);
        drop(taken);
        finalize(&external);
        assert_eq!(drops.load(super::Ordering::SeqCst), 1);
        assert_eq!(counts(), [0, 1, 0]);
    }
}
