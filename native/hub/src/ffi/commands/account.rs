//! The commands of the account domain.

use super::{Call, Routed};

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    Err(call)
}
