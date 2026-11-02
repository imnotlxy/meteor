//! Heap counters for the memory scenarios in `tool/perf/mem_test.dart`,
//! compiled only with the `memdebug` feature.
//!
//! glibc's `mallinfo2` reports the whole process. Counting the Rust heap in
//! the global allocator and reading SQLite's own counter splits that total
//! into the hub's share and everything else (engine, GTK, GStreamer).

use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicIsize, Ordering};

static RUST_HEAP_BYTES: AtomicIsize = AtomicIsize::new(0);

struct CountingAllocator;

// SAFETY: every method forwards to `System` unchanged and only adjusts a
// counter afterwards.
unsafe impl GlobalAlloc for CountingAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // SAFETY: the caller upholds `GlobalAlloc::alloc`'s contract.
        let pointer = unsafe { System.alloc(layout) };
        if !pointer.is_null() {
            RUST_HEAP_BYTES.fetch_add(layout.size() as isize, Ordering::Relaxed);
        }
        pointer
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        // SAFETY: the caller upholds `GlobalAlloc::alloc_zeroed`'s contract.
        let pointer = unsafe { System.alloc_zeroed(layout) };
        if !pointer.is_null() {
            RUST_HEAP_BYTES.fetch_add(layout.size() as isize, Ordering::Relaxed);
        }
        pointer
    }

    unsafe fn dealloc(&self, pointer: *mut u8, layout: Layout) {
        // SAFETY: the caller upholds `GlobalAlloc::dealloc`'s contract.
        unsafe { System.dealloc(pointer, layout) };
        RUST_HEAP_BYTES.fetch_sub(layout.size() as isize, Ordering::Relaxed);
    }

    unsafe fn realloc(&self, pointer: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        // SAFETY: the caller upholds `GlobalAlloc::realloc`'s contract.
        let new_pointer = unsafe { System.realloc(pointer, layout, new_size) };
        if !new_pointer.is_null() {
            RUST_HEAP_BYTES.fetch_add(
                new_size as isize - layout.size() as isize,
                Ordering::Relaxed,
            );
        }
        new_pointer
    }
}

#[global_allocator]
static ALLOCATOR: CountingAllocator = CountingAllocator;

/// Bytes currently allocated by Rust code in the process.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_debug_rust_heap_bytes() -> i64 {
    RUST_HEAP_BYTES.load(Ordering::Relaxed) as i64
}

/// Bytes currently allocated by the bundled SQLite (every store's connections).
#[unsafe(no_mangle)]
pub extern "C" fn meteor_debug_sqlite_heap_bytes() -> i64 {
    // SAFETY: `sqlite3_memory_used` only reads SQLite's global statistics.
    unsafe { libsqlite3_sys::sqlite3_memory_used() }
}

#[cfg(test)]
mod tests {
    use super::meteor_debug_rust_heap_bytes;

    // nextest runs every test in its own process, so no other test allocates
    // or frees in between.
    #[test]
    fn counts_live_rust_allocations() {
        let before = meteor_debug_rust_heap_bytes();
        let buffer = vec![1u8; 4 << 20];
        let during = meteor_debug_rust_heap_bytes();
        drop(buffer);
        let after = meteor_debug_rust_heap_bytes();
        assert!(during - before >= 4 << 20, "{before} -> {during}");
        assert!(during - after >= 4 << 20, "{during} -> {after}");
    }
}
