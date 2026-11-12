//! The commands of the search domain.

use super::support::{parse, unit};
use super::{Call, Routed};
use crate::ffi::runtime::CommandOutput;
use meteor_dto::{ErrorCode, HubError, HubResult, MessageSearchFilterData};
use meteor_matrix::runtime::Session;
use meteor_matrix::search::{GlobalMessageSearchRequest, MessageSearchRequest};
use ruma::{OwnedRoomId, RoomId};
use serde::Deserialize;
use std::sync::Arc;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomArgs {
    room_id: String,
}

impl RoomArgs {
    fn room(&self) -> HubResult<OwnedRoomId> {
        RoomId::parse(&self.room_id)
            .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MessageSearchArgs {
    room_id: String,
    query: String,
    #[serde(default)]
    filter: MessageSearchFilterData,
    anchor_message_id: Option<String>,
    limit: u32,
    search_backwards_limit: u32,
    /// Searches unencrypted rooms on the homeserver.
    #[serde(default)]
    use_server_search: bool,
    /// Searches the local index of encrypted rooms.
    #[serde(default)]
    use_local_index: bool,
    /// Continues a server or index search; set, it takes the place of the
    /// anchor.
    server_next_batch: Option<String>,
}

impl From<MessageSearchArgs> for MessageSearchRequest {
    fn from(args: MessageSearchArgs) -> Self {
        Self {
            room_id: args.room_id,
            query: args.query,
            filter: args.filter,
            anchor_message_id: args.anchor_message_id,
            limit: args.limit,
            search_backwards_limit: args.search_backwards_limit,
            use_server_search: args.use_server_search,
            use_local_index: args.use_local_index,
            server_next_batch: args.server_next_batch,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GlobalMessageSearchArgs {
    query: String,
    #[serde(default)]
    filter: MessageSearchFilterData,
    limit: u32,
    /// Searches unencrypted rooms on the homeserver.
    #[serde(default)]
    use_server_search: bool,
    /// Of the page before, to get the next.
    cursor: Option<String>,
}

impl From<GlobalMessageSearchArgs> for GlobalMessageSearchRequest {
    fn from(args: GlobalMessageSearchArgs) -> Self {
        Self {
            query: args.query,
            filter: args.filter,
            limit: args.limit,
            use_server_search: args.use_server_search,
            cursor: args.cursor,
        }
    }
}

fn session_of(call: &Call<'_>) -> HubResult<Arc<Session>> {
    call.account()?
        .session()
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "message_search" => Ok(Box::pin(async move {
            let args: MessageSearchArgs = parse(call.args)?;
            let page = session_of(&call)?.search_messages(args.into()).await?;
            // What it found is of an account that may have ended meanwhile.
            call.account()?;
            CommandOutput::json(&page)
        })),
        "message_search_cancel" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            session_of(&call)?.search.cancel(&args.room()?);
            unit()
        })),
        "global_message_search" => Ok(Box::pin(async move {
            let args: GlobalMessageSearchArgs = parse(call.args)?;
            let page = session_of(&call)?.search_all_messages(args.into()).await?;
            // What it found is of an account that may have ended meanwhile.
            call.account()?;
            CommandOutput::json(&page)
        })),
        "global_message_search_cancel" => Ok(Box::pin(async move {
            session_of(&call)?.search.cancel_global();
            unit()
        })),
        "search_index_coverage" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            let coverage = session_of(&call)?.search.coverage(&args.room()?).await;
            CommandOutput::json(&coverage)
        })),
        _ => Err(call),
    }
}
