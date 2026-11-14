//! Counts what the heap of a test process holds. Resident memory can't show
//! whether a file passed through a chunk at a time: it also moves with what the
//! allocator keeps of other threads' work, so it depends on how busy the machine
//! is. What is allocated only depends on what the code holds on to.
//!
//! The allocator is the process's, but what it counts goes to the counts of
//! the thread that allocates, which are those of the test's scope (see
//! `testing::scope`), so a test only counts what its own runtime holds.

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::sync::atomic::{AtomicIsize, Ordering};

/// Signed, as a block allocated before a thread was in a scope may be freed
/// after.
#[derive(Default)]
struct Tally {
    live: AtomicIsize,
    peak: AtomicIsize,
}

/// The counts of a scope. They live as long as the process, as threads of a
/// runtime may still free blocks after the test that ran them ended.
#[derive(Clone, Copy)]
pub(crate) struct Counts(&'static Tally);

impl Default for Counts {
    fn default() -> Self {
        Self(Box::leak(Box::default()))
    }
}

thread_local! {
    static COUNTED_IN: Cell<Option<Counts>> = const { Cell::new(None) };
}

pub(crate) fn count_on_this_thread(counts: Counts) {
    COUNTED_IN.set(Some(counts));
}

struct CountingAllocator;

#[global_allocator]
static ALLOCATOR: CountingAllocator = CountingAllocator;

/// What the allocator counts toward, if anything: a thread that is in no
/// scope, or is ending, counts nothing.
fn tally() -> Option<&'static Tally> {
    COUNTED_IN
        .try_with(Cell::get)
        .ok()
        .flatten()
        .map(|counts| counts.0)
}

fn added(size: usize) {
    if let Some(tally) = tally() {
        let size = size.cast_signed();
        let live = tally.live.fetch_add(size, Ordering::Relaxed) + size;
        tally.peak.fetch_max(live, Ordering::Relaxed);
    }
}

fn removed(size: usize) {
    if let Some(tally) = tally() {
        tally.live.fetch_sub(size.cast_signed(), Ordering::Relaxed);
    }
}

/// What outlives the call is the new block alone, whether or not it moved.
fn resized(old_size: usize, new_size: usize) {
    if new_size >= old_size {
        added(new_size - old_size);
    } else {
        removed(old_size - new_size);
    }
}

// SAFETY: every call goes to `System` with what it was given; the counters
// don't touch the memory.
unsafe impl GlobalAlloc for CountingAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let block = unsafe { System.alloc(layout) };
        if !block.is_null() {
            added(layout.size());
        }
        block
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        let block = unsafe { System.alloc_zeroed(layout) };
        if !block.is_null() {
            added(layout.size());
        }
        block
    }

    unsafe fn dealloc(&self, block: *mut u8, layout: Layout) {
        unsafe { System.dealloc(block, layout) };
        removed(layout.size());
    }

    unsafe fn realloc(&self, block: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        let moved = unsafe { System.realloc(block, layout, new_size) };
        if !moved.is_null() {
            resized(layout.size(), new_size);
        }
        moved
    }
}

fn this_scopes_tally() -> &'static Tally {
    if let Some(tally) = tally() {
        return tally;
    }
    crate::testing::scope::count_here().0
}

/// Starts a measurement: from here on, `peak_growth` counts from what the
/// test's heap holds now.
pub(crate) fn start_measuring() -> isize {
    let tally = this_scopes_tally();
    let live = tally.live.load(Ordering::Relaxed);
    tally.peak.store(live, Ordering::Relaxed);
    live
}

/// How far the test's heap went past `start`, the result of
/// `start_measuring`.
pub(crate) fn peak_growth(start: isize) -> usize {
    let peak = this_scopes_tally().peak.load(Ordering::Relaxed);
    peak.saturating_sub(start).try_into().unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::{peak_growth, start_measuring};

    const MEBIBYTE: usize = 1 << 20;
    // What the test harness allocates on its own meanwhile.
    const NOISE: usize = MEBIBYTE / 16;

    fn assert_near(measured: usize, expected: usize) {
        assert!(
            measured.abs_diff(expected) < NOISE,
            "measured {measured}, expected {expected}"
        );
    }

    #[test]
    fn growing_a_block_counts_what_it_grew_by() {
        let mut block = Vec::<u8>::with_capacity(4 * MEBIBYTE);
        let start = start_measuring();
        block.reserve_exact(5 * MEBIBYTE);
        assert_near(peak_growth(start), MEBIBYTE);
        assert_near((start_measuring() - start).unsigned_abs(), MEBIBYTE);
    }

    #[test]
    fn shrinking_a_block_adds_nothing_and_gives_back_the_difference() {
        let mut block = Vec::<u8>::with_capacity(4 * MEBIBYTE);
        let start = start_measuring();
        block.shrink_to(MEBIBYTE);
        assert_near(peak_growth(start), 0);
        assert_near((start - start_measuring()).unsigned_abs(), 3 * MEBIBYTE);
    }
}
