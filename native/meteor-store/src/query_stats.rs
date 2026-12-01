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
    cell::{Cell, RefCell},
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
    /// What this thread alone ran since [`count_apart`], while it runs.
    static APART: Cell<Option<QueryStats>> = const { Cell::new(None) };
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
    let (statements, rows) = match event {
        TraceEvent::Stmt(..) => (1, 0),
        TraceEvent::Row(..) => (0, 1),
        _ => return,
    };
    counts.statements.fetch_add(statements, Ordering::Relaxed);
    counts.rows.fetch_add(rows, Ordering::Relaxed);
    if let Some(apart) = APART.get() {
        APART.set(Some(QueryStats {
            statements: apart.statements + statements,
            rows: apart.rows + rows,
        }));
    }
}

pub(crate) fn watch(connection: &Connection) {
    connection.trace_v2(
        TraceEventCodes::SQLITE_TRACE_STMT | TraceEventCodes::SQLITE_TRACE_ROW,
        Some(count),
    );
}

/// What a thread runs between [`count_apart`] and [`Apart::finish`].
pub struct Apart {
    outer: Option<QueryStats>,
}

/// Counts what this thread runs from now on by itself as well, whatever the
/// threads it shares its counts with run meanwhile.
pub fn count_apart() -> Apart {
    let nothing = QueryStats {
        statements: 0,
        rows: 0,
    };
    Apart {
        outer: APART.replace(Some(nothing)),
    }
}

impl Apart {
    /// Returns what the thread ran since.
    pub fn finish(self) -> QueryStats {
        let nothing = QueryStats {
            statements: 0,
            rows: 0,
        };
        let stats = APART.get().unwrap_or(nothing);
        APART.set(self.outer.map(|outer| QueryStats {
            statements: outer.statements + stats.statements,
            rows: outer.rows + stats.rows,
        }));
        stats
    }
}

/// Returns the counts of this thread and starts them over.
pub fn take() -> QueryStats {
    let counts = this_threads_counts();
    QueryStats {
        statements: counts.statements.swap(0, Ordering::Relaxed),
        rows: counts.rows.swap(0, Ordering::Relaxed),
    }
}
