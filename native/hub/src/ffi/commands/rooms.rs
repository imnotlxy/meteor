//! The commands of the rooms domain.

use super::{Call, Routed};
use crate::ffi::runtime::CommandOutput;
use meteor_matrix::runtime::encoded_room_list;

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "room_list" => Ok(Box::pin(async move {
            let Some(session) = call.account()?.session() else {
                return CommandOutput::json(&Vec::<()>::new());
            };
            let list = encoded_room_list(&session.rooms.snapshot().rows);
            Ok(CommandOutput::encoded_json(list.into_string()))
        })),
        _ => Err(call),
    }
}
