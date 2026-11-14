//! The scope of a test (see `meteor_net::testing::scope`), with what this
//! crate counts per scope on each of its threads: statements and rows of the
//! database and the heap.

pub(crate) use meteor_net::testing::scope::part;
use meteor_net::testing::{scope, scope::Scope, scoped::runtime::OnEntering};
use std::sync::Arc;

#[derive(Default)]
struct Counts {
    queries: Arc<meteor_store::query_stats::QueryCounts>,
    heap: crate::media::heap_peak::Counts,
}

pub(crate) struct CountsOnEntering;

impl OnEntering for CountsOnEntering {
    fn entered(scope: &Arc<Scope>) {
        let counts = scope.part::<Counts>();
        meteor_store::query_stats::count_on_this_thread(counts.queries.clone());
        crate::media::heap_peak::count_on_this_thread(counts.heap);
    }
}

/// Has this thread count toward its scope, for a thread no runtime of a test
/// put in one, which is in one of its own from now on. Returns the heap
/// counts it now counts toward.
pub(crate) fn count_here() -> crate::media::heap_peak::Counts {
    let scope = scope::current();
    scope.on_entering(CountsOnEntering::entered);
    scope::enter(&scope);
    scope.part::<Counts>().heap
}
