//! The commands of the timeline domain.

use super::{Call, Routed};

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    Err(call)
}
