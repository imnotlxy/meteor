//! The commands of the search domain.

use super::{Call, Routed};
use crate::ffi::runtime::CommandOutput;
use meteor_dto::SearchIndexCoverageData;

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        // Nothing is indexed until the search index moves onto this stack,
        // which is what an account without an index answered before.
        "search_index_coverage" => Ok(Box::pin(async {
            CommandOutput::json(&SearchIndexCoverageData::default())
        })),
        _ => Err(call),
    }
}
