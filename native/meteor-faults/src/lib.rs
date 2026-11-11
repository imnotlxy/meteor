//! Crash points for fault injection.
//!
//! `crash_point!("store.commit.before")` marks a place where the process may
//! die. Without the `crash-points` feature it compiles to nothing, which is
//! how every app build gets it. With the feature two environment variables
//! drive it:
//!
//! - `METEOR_CRASH_AT=<name>:<n>` kills the process with `SIGKILL` the `n`th
//!   time it passes `<name>`.
//! - `METEOR_CRASH_TRACE=<file>` appends one line per passing, so a dry run of
//!   a workload enumerates every point and how often it is reached. Crash
//!   tests derive what to kill from that instead of from a hand-kept list.

#[cfg(feature = "crash-points")]
mod armed;

#[cfg(feature = "crash-points")]
pub use armed::passing;

/// Every crash point in the workspace. `crash_point!` refuses a name missing
/// here at compile time, so this list can't fall behind the code, and a crash
/// test that doesn't reach a listed point finds a hole in its workload.
pub const POINTS: &[&str] = &[
    "import.position.after",
    "import.begin",
    "import.account_data.after",
    "import.rooms.after",
    "import.values.after",
    "import.queue.after",
    "import.refresh.after",
    "import.marked.after",
    "import.finalize.after",
    "import.rename.before",
    "import.rename.after",
    "import.cleanup.cache.after",
    "import.cleanup.media.after",
    "import.cleanup.state.after",
    "send.enqueue.after",
    "send.key_share.after",
    "send.put.before",
    "send.put.after",
    "send.sent.before",
    "send.sent.after",
    "send.discard.after",
    "read.receipt.before",
    "read.progress.before",
    "read.progress.after",
    "store.commit.before",
    "store.commit.after",
    "store.migrate.commit.before",
    "store.migrate.commit.after",
    "net.session.write.before",
    "net.session.write.after",
    "net.refresh.flight.after",
    "net.refresh.commit.before",
    "net.refresh.commit.after",
    "net.refresh.fallback.after",
    "accounts.login.session.after",
    "accounts.login.card.after",
    "crypto.save.before",
    "crypto.save.after",
    "crypto.account.save.before",
    "crypto.account.save.after",
    "crypto.bootstrap.keys.after",
    "crypto.sync.request.before",
    "crypto.sync.response.after",
    "crypto.sync.pos.before",
    "crypto.sync.pos.after",
    "crypto.sync.commit.before",
    "crypto.sync.commit.after",
    "handover.commit.before",
    "handover.commit.after",
    "handover.replay.after",
];

/// Whether `name` is in [`POINTS`]; a `const fn` for `crash_point!`'s check.
pub const fn is_declared(name: &str) -> bool {
    let mut index = 0;
    while index < POINTS.len() {
        if same_bytes(POINTS[index].as_bytes(), name.as_bytes()) {
            return true;
        }
        index += 1;
    }
    false
}

const fn same_bytes(left: &[u8], right: &[u8]) -> bool {
    if left.len() != right.len() {
        return false;
    }
    let mut index = 0;
    while index < left.len() {
        if left[index] != right[index] {
            return false;
        }
        index += 1;
    }
    true
}

/// The body of `crash_point!` in builds without the feature.
#[cfg(not(feature = "crash-points"))]
#[inline(always)]
pub const fn passing(_name: &'static str) {}

/// Marks a place where a crash test may kill the process. The name has to be
/// listed in [`POINTS`].
#[macro_export]
macro_rules! crash_point {
    ($name:expr) => {{
        const _: () = assert!(
            $crate::is_declared($name),
            "crash point missing from meteor_faults::POINTS"
        );
        $crate::passing($name);
    }};
}

#[cfg(test)]
mod tests {
    use super::{POINTS, is_declared};
    use std::collections::HashSet;

    #[test]
    fn every_listed_point_is_declared_and_nothing_else() {
        assert!(POINTS.iter().all(|point| is_declared(point)));
        assert!(!is_declared("store.commit"));
        assert!(!is_declared("store.commit.beforehand"));
    }

    #[test]
    fn no_point_is_listed_twice() {
        let unique: HashSet<_> = POINTS.iter().collect();
        assert_eq!(unique.len(), POINTS.len());
    }

    #[test]
    fn the_macro_accepts_a_declared_point_without_a_plan() {
        crate::crash_point!("store.commit.before");
    }
}
