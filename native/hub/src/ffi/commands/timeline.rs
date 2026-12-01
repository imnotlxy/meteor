//! The commands of the timeline domain.

use super::support::{UnitResultExt, parse, unit};
use super::{Call, CommandResult, Routed};
use crate::ffi::runtime::CommandOutput;
use meteor_dto::{ErrorCode, FocusedTimelineData, HubError, HubResult, RoomMediaPageDirection};
use meteor_matrix::runtime::Session;
use meteor_matrix::timelines::TimelineTarget;
use ruma::{OwnedEventId, OwnedRoomId, RoomId};
use serde::Deserialize;
use std::sync::Arc;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomArgs {
    room_id: String,
}

impl RoomArgs {
    fn room(&self) -> HubResult<OwnedRoomId> {
        room_id(&self.room_id)
    }
}

/// A room's main timeline, or one of its thread timelines when
/// `threadRootEventId` is set; with `focusedEventId` the timeline loaded
/// around that event instead of the live one.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TimelineArgs {
    room_id: String,
    #[serde(default)]
    thread_root_event_id: Option<String>,
    #[serde(default)]
    focused_event_id: Option<String>,
}

impl TimelineArgs {
    fn target(&self) -> HubResult<TimelineTarget> {
        Ok(TimelineTarget::parse(
            &self.room_id,
            self.thread_root_event_id.as_deref(),
            self.focused_event_id.as_deref(),
        )?)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomEventArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TimelinePageArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    limit: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ThreadArgs {
    room_id: String,
    thread_root_event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MarkRoomReadUpToArgs {
    room_id: String,
    event_id: String,
    reached_latest: bool,
    shows_deleted_messages: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomEventAtArgs {
    room_id: String,
    timestamp_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomThreadsArgs {
    room_id: String,
    #[serde(default)]
    load_more: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomMediaPageArgs {
    room_id: String,
    anchor_message_id: Option<String>,
    direction: RoomMediaPageDirection,
    limit: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MessageEditHistoryArgs {
    room_id: String,
    event_id: String,
    #[serde(default)]
    shown_edit_event_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EventSourceArgs {
    room_id: String,
    event_id: String,
}

fn room_id(room_id: &str) -> HubResult<OwnedRoomId> {
    RoomId::parse(room_id).map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))
}

fn event_id(event_id: &str) -> HubResult<OwnedEventId> {
    OwnedEventId::try_from(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))
}

fn event_ids(ids: Option<OwnedEventId>) -> Option<String> {
    ids.map(|id| id.to_string())
}

fn session_of(call: &Call<'_>) -> HubResult<Arc<Session>> {
    call.account()?
        .session()
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "timeline_open" => Ok(Box::pin(async move {
            let args: TimelineArgs = parse(call.args)?;
            // Dart sends the read receipt itself once it has the first
            // snapshot.
            session_of(&call)?
                .timelines
                .open(&args.target()?)
                .await
                .unit()
        })),
        "timeline_close" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            close(&call, TimelineTarget::room(&args.room()?)).await
        })),
        "thread_timeline_close" => Ok(Box::pin(async move {
            let args: ThreadArgs = parse(call.args)?;
            let target =
                TimelineTarget::parse(&args.room_id, Some(&args.thread_root_event_id), None)?;
            close(&call, target).await
        })),
        "focused_timeline_open" => Ok(Box::pin(async move {
            let args: TimelineArgs = parse(call.args)?;
            let opening = session_of(&call)?
                .timelines
                .open_focused(&args.target()?)
                .await?;
            CommandOutput::json(&FocusedTimelineData {
                thread_root_event_id: event_ids(opening.thread_root),
            })
        })),
        "focused_timeline_close" => Ok(Box::pin(async move {
            let args: TimelineArgs = parse(call.args)?;
            close(&call, args.target()?).await
        })),
        "timeline_load_previous" => Ok(Box::pin(async move {
            let args: TimelinePageArgs = parse(call.args)?;
            let reached_start = session_of(&call)?
                .timelines
                .load_previous(&args.timeline.target()?, args.limit)
                .await?;
            CommandOutput::json(&reached_start)
        })),
        "timeline_load_next" => Ok(Box::pin(async move {
            let args: TimelinePageArgs = parse(call.args)?;
            let reached_end = session_of(&call)?
                .timelines
                .load_next(&args.timeline.target()?, args.limit)
                .await?;
            CommandOutput::json(&reached_end)
        })),
        "timeline_fetch_reply_details" => Ok(Box::pin(async move {
            let args: RoomEventArgs = parse(call.args)?;
            let held = session_of(&call)?
                .timelines
                .fetch_reply_details(&args.timeline.target()?, &event_id(&args.event_id)?)
                .await?;
            CommandOutput::json(&held)
        })),
        "timeline_unloaded_oldest_unread_event" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            let event = session_of(&call)?
                .timelines
                .unloaded_oldest_unread_event(&args.room()?)
                .await?;
            CommandOutput::json(&event_ids(event))
        })),
        "mark_room_read_up_to" => Ok(Box::pin(async move {
            let args: MarkRoomReadUpToArgs = parse(call.args)?;
            session_of(&call)?
                .timelines
                .mark_read_up_to(
                    &room_id(&args.room_id)?,
                    event_id(&args.event_id)?,
                    args.reached_latest,
                    args.shows_deleted_messages,
                )
                .await
                .unit()
        })),
        "room_unread_mentions" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            let mentions = session_of(&call)?
                .timelines
                .unread_mentions(&args.room()?)
                .await?;
            let mentions: Vec<String> = mentions.iter().map(ToString::to_string).collect();
            CommandOutput::json(&mentions)
        })),
        "jump_to_date_supported" => Ok(Box::pin(async move {
            CommandOutput::json(
                &session_of(&call)?
                    .timelines
                    .jump_to_date_supported()
                    .await?,
            )
        })),
        "room_event_at" => Ok(Box::pin(async move {
            let args: RoomEventAtArgs = parse(call.args)?;
            let event = session_of(&call)?
                .timelines
                .room_event_at(&room_id(&args.room_id)?, args.timestamp_ms)
                .await?;
            CommandOutput::json(&event_ids(event))
        })),
        "room_threads" => Ok(Box::pin(async move {
            let args: RoomThreadsArgs = parse(call.args)?;
            CommandOutput::json(
                &session_of(&call)?
                    .timelines
                    .room_threads(&room_id(&args.room_id)?, args.load_more)
                    .await?,
            )
        })),
        "thread_latest_reply" => Ok(Box::pin(async move {
            let args: ThreadArgs = parse(call.args)?;
            CommandOutput::json(
                &session_of(&call)?
                    .timelines
                    .thread_latest_reply(
                        &room_id(&args.room_id)?,
                        &event_id(&args.thread_root_event_id)?,
                    )
                    .await?,
            )
        })),
        "room_media_page" => Ok(Box::pin(async move {
            let args: RoomMediaPageArgs = parse(call.args)?;
            let page = session_of(&call)?
                .timelines
                .room_media_page(
                    &room_id(&args.room_id)?,
                    args.anchor_message_id.as_deref(),
                    args.direction,
                    args.limit,
                )
                .await?;
            CommandOutput::json(&page)
        })),
        "retry_room_decryption" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            session_of(&call)?
                .timelines
                .retry_room_decryption(&args.room()?)
                .await
                .unit()
        })),
        "pin_message" => Ok(Box::pin(async move {
            let args: RoomEventArgs = parse(call.args)?;
            session_of(&call)?
                .timelines
                .pin(
                    &room_id(&args.timeline.room_id)?,
                    &event_id(&args.event_id)?,
                )
                .await
                .unit()
        })),
        "unpin_message" => Ok(Box::pin(async move {
            let args: RoomEventArgs = parse(call.args)?;
            session_of(&call)?
                .timelines
                .unpin(
                    &room_id(&args.timeline.room_id)?,
                    &event_id(&args.event_id)?,
                )
                .await
                .unit()
        })),
        "pinned_messages" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(
                &session_of(&call)?
                    .timelines
                    .pinned_messages(&args.room()?)
                    .await?,
            )
        })),
        "message_edit_history" => Ok(Box::pin(async move {
            let args: MessageEditHistoryArgs = parse(call.args)?;
            let shown_edit = args
                .shown_edit_event_id
                .as_deref()
                .map(event_id)
                .transpose()?;
            CommandOutput::json(
                &session_of(&call)?
                    .timelines
                    .message_edit_history(
                        &room_id(&args.room_id)?,
                        &event_id(&args.event_id)?,
                        shown_edit.as_deref(),
                    )
                    .await?,
            )
        })),
        "event_source" => Ok(Box::pin(async move {
            let args: EventSourceArgs = parse(call.args)?;
            CommandOutput::json(
                &session_of(&call)?
                    .timelines
                    .event_source(&room_id(&args.room_id)?, &event_id(&args.event_id)?)
                    .await?,
            )
        })),
        "typing_users" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(
                &session_of(&call)?
                    .timelines
                    .room_typing_users(&args.room()?),
            )
        })),
        "all_typing_users" => Ok(Box::pin(async move {
            CommandOutput::json(&session_of(&call)?.timelines.all_typing_users())
        })),
        _ => Err(call),
    }
}

async fn close(call: &Call<'_>, target: TimelineTarget) -> CommandResult {
    session_of(call)?.timelines.close(&target).await;
    unit()
}
