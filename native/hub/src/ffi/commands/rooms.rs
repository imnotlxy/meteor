//! The commands of the rooms domain.

use super::{Call, Routed, support::parse};
use crate::ffi::runtime::CommandOutput;
use meteor_dto::NewRoomAccessData;
use meteor_matrix::{
    ops::{self, NewRoom},
    runtime::encoded_room_list,
};
use serde::Deserialize;

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "room_list" => Ok(Box::pin(async move {
            let Some(session) = call.account()?.session() else {
                return CommandOutput::json(&Vec::<()>::new());
            };
            let list = encoded_room_list(&session.rooms.snapshot().rows);
            Ok(CommandOutput::encoded_json(list.into_string()))
        })),
        "create_room" => Ok(Box::pin(async move {
            let args: CreateRoomArgs = parse(call.args)?;
            let created = ops::create_room(call.account()?, args.into()).await?;
            CommandOutput::json(&created)
        })),
        "create_direct_chat" => Ok(Box::pin(async move {
            let args: UserArgs = parse(call.args)?;
            let room_id = ops::create_direct_chat(call.account()?, &args.user_id).await?;
            CommandOutput::json(&room_id)
        })),
        _ => Err(call),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CreateRoomArgs {
    name: String,
    topic: Option<String>,
    room_alias_name: Option<String>,
    invite_user_ids: Vec<String>,
    #[serde(flatten)]
    access: NewRoomAccessData,
    is_encrypted: bool,
    parent_space_id: Option<String>,
}

impl From<CreateRoomArgs> for NewRoom {
    fn from(args: CreateRoomArgs) -> Self {
        Self {
            name: args.name,
            topic: args.topic,
            alias: args.room_alias_name,
            invitees: args.invite_user_ids,
            access: args.access,
            is_encrypted: args.is_encrypted,
            parent_space: args.parent_space_id,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UserArgs {
    user_id: String,
}
