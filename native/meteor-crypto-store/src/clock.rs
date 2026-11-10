//! The two clocks the rows of the lease table go by.
//!
//! A lease ends by the time of day, as it does with the SDK, whose stores
//! this one reads. That clock gets set, and a lease taken away over it costs
//! its holder a machine loaded anew and nothing else. A hold is there for
//! what does not survive that, so it ends by a clock nothing sets, which all
//! processes of a device share: the one `std::time::Instant` reads. That is
//! also how the SDK tells that a verification timed out, so the two never
//! disagree about how long a process has been away.

use std::fmt;

/// Milliseconds on each clock. Only tests have another one than
/// [`SystemClock`].
pub trait Clock: fmt::Debug + Send + Sync + 'static {
    /// Since the Unix epoch.
    fn wall(&self) -> u64;

    /// Since a moment that is the same for every process until the device
    /// restarts.
    fn uptime(&self) -> u64;
}

/// The clocks of the device.
#[derive(Debug, Default)]
pub struct SystemClock;

impl Clock for SystemClock {
    fn wall(&self) -> u64 {
        ruma::MilliSecondsSinceUnixEpoch::now().get().into()
    }

    fn uptime(&self) -> u64 {
        uptime()
    }
}

#[cfg(unix)]
fn uptime() -> u64 {
    #[cfg(target_vendor = "apple")]
    const SHARED_BY_PROCESSES: libc::clockid_t = libc::CLOCK_UPTIME_RAW;
    #[cfg(not(target_vendor = "apple"))]
    const SHARED_BY_PROCESSES: libc::clockid_t = libc::CLOCK_MONOTONIC;

    let mut time = std::mem::MaybeUninit::<libc::timespec>::uninit();
    // SAFETY: `time` is a place for one `timespec`, which is what the call
    // writes.
    let failed = unsafe { libc::clock_gettime(SHARED_BY_PROCESSES, time.as_mut_ptr()) } != 0;
    assert!(!failed, "the system has no monotonic clock");
    // SAFETY: the call succeeded, so it filled `time`.
    let time = unsafe { time.assume_init() };
    let seconds = u64::try_from(time.tv_sec).unwrap_or_default();
    let nanoseconds = u64::try_from(time.tv_nsec).unwrap_or_default();
    seconds
        .saturating_mul(1000)
        .saturating_add(nanoseconds / 1_000_000)
}

#[cfg(windows)]
fn uptime() -> u64 {
    use windows_sys::Win32::System::Performance::{
        QueryPerformanceCounter, QueryPerformanceFrequency,
    };

    let (mut ticks, mut ticks_per_second) = (0_i64, 0_i64);
    // SAFETY: each call writes one `i64` to the place it is given. Neither
    // fails on a system Rust runs on.
    unsafe {
        QueryPerformanceCounter(&mut ticks);
        QueryPerformanceFrequency(&mut ticks_per_second);
    }
    let milliseconds = i128::from(ticks) * 1000 / i128::from(ticks_per_second.max(1));
    u64::try_from(milliseconds).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::{Clock, SystemClock};
    use std::time::{Duration, Instant};

    #[test]
    fn uptime_moves_along_with_instants() {
        let (before, started) = (SystemClock.uptime(), Instant::now());
        while started.elapsed() < Duration::from_millis(20) {
            std::hint::spin_loop();
        }

        let moved = SystemClock.uptime() - before;
        assert!((19..1000).contains(&moved), "{moved}");
    }
}
