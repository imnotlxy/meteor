//! Counts what the heap of a test process holds. Resident memory can't show
//! whether a file passed through a chunk at a time: it also moves with what the
//! allocator keeps of other threads' work, so it depends on how busy the machine
//! is. What is allocated only depends on what the code holds on to.

use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicUsize, Ordering};

static LIVE: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

struct CountingAllocator;

#[global_allocator]
static ALLOCATOR: CountingAllocator = CountingAllocator;

fn added(size: usize) {
    let live = LIVE.fetch_add(size, Ordering::Relaxed) + size;
    PEAK.fetch_max(live, Ordering::Relaxed);
}

fn removed(size: usize) {
    LIVE.fetch_sub(size, Ordering::Relaxed);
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

/// Starts a measurement: from here on, `peak_growth` counts from what the heap
/// holds now.
pub(crate) fn start_measuring() -> usize {
    let live = LIVE.load(Ordering::Relaxed);
    PEAK.store(live, Ordering::Relaxed);
    live
}

/// How far the heap went past `start`, the result of `start_measuring`.
pub(crate) fn peak_growth(start: usize) -> usize {
    PEAK.load(Ordering::Relaxed).saturating_sub(start)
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
        assert_near(start_measuring() - start, MEBIBYTE);
    }

    #[test]
    fn shrinking_a_block_adds_nothing_and_gives_back_the_difference() {
        let mut block = Vec::<u8>::with_capacity(4 * MEBIBYTE);
        let start = start_measuring();
        block.shrink_to(MEBIBYTE);
        assert_near(peak_growth(start), 0);
        assert_near(start - start_measuring(), 3 * MEBIBYTE);
    }
}
