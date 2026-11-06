//! The commands of the session domain.

use super::{Call, Routed};

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    Err(call)
}
