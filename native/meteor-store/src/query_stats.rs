//! Counts what the database does, so that a test can pin the cost of a change
//! to a number of statements and rows, which unlike a time does not vary.
//!
//! A statement counts toward the counts of the thread it runs on, so tests
//! that run side by side in one process each count only their own: a test
//! hands the same [`QueryCounts`] to every thread of its scope, the writer
//! of each store it opens included (feature `test-scope`), with
//! [`count_on_this_thread`]. A thread nobody handed any gets its own.

use rusqlite::{
    Connection,
    trace::{TraceEvent, TraceEventCodes},
};
use std::{
    cell::RefCell,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};

/// What the threads that share it ran.
#[derive(Default)]
pub struct QueryCounts {
    statements: AtomicU64,
    rows: AtomicU64,
}

thread_local! {
    static COUNTED_IN: RefCell<Option<Arc<QueryCounts>>> = const { RefCell::new(None) };
}

/// Has what this thread runs from now on count toward `counts`.
pub fn count_on_this_thread(counts: Arc<QueryCounts>) {
    COUNTED_IN.with_borrow_mut(|counted_in| *counted_in = Some(counts));
}

fn this_threads_counts() -> Arc<QueryCounts> {
    COUNTED_IN.with_borrow_mut(|counted_in| counted_in.get_or_insert_with(Arc::default).clone())
}

/// What ran since the last [`take`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct QueryStats {
    pub statements: u64,
    /// The rows statements returned.
    pub rows: u64,
}

fn count(event: TraceEvent<'_>) {
    let counts = this_threads_counts();
    match event {
        TraceEvent::Stmt(..) => counts.statements.fetch_add(1, Ordering::Relaxed),
        TraceEvent::Row(..) => counts.rows.fetch_add(1, Ordering::Relaxed),
        _ => 0,
    };
}

pub(crate) fn watch(connection: &Connection) {
    connection.trace_v2(
        TraceEventCodes::SQLITE_TRACE_STMT | TraceEventCodes::SQLITE_TRACE_ROW,
        Some(count),
    );
}

/// Returns the counts of this thread and starts them over.
pub fn take() -> QueryStats {
    let counts = this_threads_counts();
    QueryStats {
        statements: counts.statements.swap(0, Ordering::Relaxed),
        rows: counts.rows.swap(0, Ordering::Relaxed),
    }
}
