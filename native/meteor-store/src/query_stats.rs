//! Counts what the database does, so that a test can pin the cost of a change
//! to a number of statements and rows, which unlike a time does not vary. The
//! counters are per process, as tests are.

use rusqlite::{
    Connection,
    trace::{TraceEvent, TraceEventCodes},
};
use std::sync::atomic::{AtomicU64, Ordering};

static STATEMENTS: AtomicU64 = AtomicU64::new(0);
static ROWS: AtomicU64 = AtomicU64::new(0);

/// What ran since the last [`take`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct QueryStats {
    pub statements: u64,
    /// The rows statements returned.
    pub rows: u64,
}

fn count(event: TraceEvent<'_>) {
    match event {
        TraceEvent::Stmt(..) => STATEMENTS.fetch_add(1, Ordering::Relaxed),
        TraceEvent::Row(..) => ROWS.fetch_add(1, Ordering::Relaxed),
        _ => 0,
    };
}

pub(crate) fn watch(connection: &Connection) {
    connection.trace_v2(
        TraceEventCodes::SQLITE_TRACE_STMT | TraceEventCodes::SQLITE_TRACE_ROW,
        Some(count),
    );
}

/// Returns the counts and starts them over.
pub fn take() -> QueryStats {
    QueryStats {
        statements: STATEMENTS.swap(0, Ordering::Relaxed),
        rows: ROWS.swap(0, Ordering::Relaxed),
    }
}
