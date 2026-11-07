//! The runtime half of `crash_point!`, compiled only with `crash-points`.

use crate::is_declared;
use std::{
    env,
    fs::{File, OpenOptions},
    io::Write,
    sync::{
        LazyLock, Mutex, PoisonError,
        atomic::{AtomicU64, Ordering},
    },
};

const CRASH_AT: &str = "METEOR_CRASH_AT";
const CRASH_TRACE: &str = "METEOR_CRASH_TRACE";

struct Target {
    point: String,
    passings_left: AtomicU64,
}

struct Plan {
    target: Option<Target>,
    trace: Option<Mutex<File>>,
}

static PLAN: LazyLock<Plan> = LazyLock::new(|| Plan {
    target: env::var(CRASH_AT).ok().map(|spec| parse_target(&spec)),
    trace: env::var_os(CRASH_TRACE).map(|path| {
        match OpenOptions::new().create(true).append(true).open(&path) {
            Ok(file) => Mutex::new(file),
            Err(error) => panic!("{CRASH_TRACE} can't be opened: {error}"),
        }
    }),
});

/// A plan that can't fire must stop the test here: otherwise the workload
/// finishes, and the crash that never happened looks like a pass.
fn parse_target(spec: &str) -> Target {
    let Some((point, count)) = spec.rsplit_once(':') else {
        panic!("{CRASH_AT} is not <name>:<n>: {spec}");
    };
    assert!(
        is_declared(point),
        "{CRASH_AT} names no crash point: {point}"
    );
    match count.parse::<u64>() {
        Ok(count) if count > 0 => Target {
            point: point.to_owned(),
            passings_left: AtomicU64::new(count),
        },
        _ => panic!("{CRASH_AT} needs a positive count: {spec}"),
    }
}

/// The body of `crash_point!`.
pub fn passing(name: &'static str) {
    if let Some(trace) = &PLAN.trace {
        let mut file = trace.lock().unwrap_or_else(PoisonError::into_inner);
        if let Err(error) = writeln!(file, "{name}") {
            panic!("{CRASH_TRACE} can't be written: {error}");
        }
    }
    if let Some(target) = &PLAN.target
        && target.point == name
        && target.passings_left.fetch_sub(1, Ordering::Relaxed) == 1
    {
        die();
    }
}

/// `kill` can return before the signal lands, on macOS when the machine is
/// busy, and falling through to `abort` would then end the process with the
/// wrong signal.
#[cfg(unix)]
fn die() -> ! {
    // SAFETY: `kill` and `pause` take plain integers and touch no memory of ours.
    unsafe {
        libc::kill(libc::getpid(), libc::SIGKILL);
        loop {
            libc::pause();
        }
    }
}

#[cfg(not(unix))]
fn die() -> ! {
    std::process::abort()
}

#[cfg(test)]
mod tests {
    use super::parse_target;
    use std::{panic::catch_unwind, sync::atomic::Ordering};

    #[test]
    fn a_plan_names_a_point_and_a_count() {
        let target = parse_target("store.commit.after:3");
        assert_eq!(target.point, "store.commit.after");
        assert_eq!(target.passings_left.load(Ordering::Relaxed), 3);
    }

    #[test]
    fn a_plan_that_could_never_fire_is_refused() {
        for spec in [
            "store.commit.after",
            "store.commit.after:0",
            "store.commit.after:x",
            "no.such.point:1",
        ] {
            assert!(catch_unwind(|| parse_target(spec)).is_err(), "{spec}");
        }
    }
}
