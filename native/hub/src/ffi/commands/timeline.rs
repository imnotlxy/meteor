//! The commands of the timeline domain.

use super::Call;
use super::support::{event_id, room_id, room_of};
use meteor_dto::HubResult;
use meteor_dto::{
    EventSourceData, FocusedTimelineArgs, FocusedTimelineData, MarkRoomReadUpToArgs,
    MessageEditHistoryArgs, MessageEditHistoryData, PinnedMessagesData, RoomArgs, RoomEventArgs,
    RoomEventAtArgs, RoomMediaPageArgs, RoomMediaPageData, RoomOrThreadArgs, RoomThreadsArgs,
    RoomThreadsPageData, ThreadArgs, ThreadEventPreviewData, TimelineArgs, TimelineEventArgs,
    TimelinePageArgs, TypingUsersData,
};
use meteor_matrix::timelines::TimelineTarget;
use ruma::OwnedEventId;

fn timeline_target(timeline: &TimelineArgs) -> HubResult<TimelineTarget> {
    Ok(TimelineTarget::parse(
        &timeline.room_id,
        timeline.thread_root_event_id.as_deref(),
        timeline.focused_event_id.as_deref(),
    )?)
}

fn focused_target(timeline: &FocusedTimelineArgs) -> HubResult<TimelineTarget> {
    Ok(TimelineTarget::parse(
        &timeline.room_id,
        timeline.thread_root_event_id.as_deref(),
        Some(&timeline.focused_event_id),
    )?)
}

fn event_ids(ids: Option<OwnedEventId>) -> Option<String> {
    ids.map(|id| id.to_string())
}

pub(super) async fn timeline_open(call: Call<'_>, args: RoomOrThreadArgs) -> HubResult<()> {
    // Dart sends the read receipt itself once it has the first
    // snapshot.
    let target = TimelineTarget::parse(&args.room_id, args.thread_root_event_id.as_deref(), None)?;
    Ok(call.session()?.timelines.open(&target).await?)
}

pub(super) async fn timeline_close(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    close(&call, TimelineTarget::room(&room_of(&args)?)).await
}

pub(super) async fn thread_timeline_close(call: Call<'_>, args: ThreadArgs) -> HubResult<()> {
    let target = TimelineTarget::parse(&args.room_id, Some(&args.thread_root_event_id), None)?;
    close(&call, target).await
}

pub(super) async fn focused_timeline_open(
    call: Call<'_>,
    args: FocusedTimelineArgs,
) -> HubResult<FocusedTimelineData> {
    let opening = call
        .session()?
        .timelines
        .open_focused(&focused_target(&args)?)
        .await?;
    Ok(FocusedTimelineData {
        thread_root_event_id: event_ids(opening.thread_root),
    })
}

pub(super) async fn focused_timeline_close(
    call: Call<'_>,
    args: FocusedTimelineArgs,
) -> HubResult<()> {
    close(&call, focused_target(&args)?).await
}

pub(super) async fn timeline_load_previous(
    call: Call<'_>,
    args: TimelinePageArgs,
) -> HubResult<bool> {
    let reached_start = call
        .session()?
        .timelines
        .load_previous(&timeline_target(&args.timeline)?, args.limit)
        .await?;
    Ok(reached_start)
}

pub(super) async fn timeline_load_next(call: Call<'_>, args: TimelinePageArgs) -> HubResult<bool> {
    let reached_end = call
        .session()?
        .timelines
        .load_next(&timeline_target(&args.timeline)?, args.limit)
        .await?;
    Ok(reached_end)
}

pub(super) async fn timeline_fetch_reply_details(
    call: Call<'_>,
    args: TimelineEventArgs,
) -> HubResult<bool> {
    let held = call
        .session()?
        .timelines
        .fetch_reply_details(
            &timeline_target(&args.timeline)?,
            &event_id(&args.event_id)?,
        )
        .await?;
    Ok(held)
}

pub(super) async fn timeline_unloaded_oldest_unread_event(
    call: Call<'_>,
    args: RoomArgs,
) -> HubResult<Option<String>> {
    let event = call
        .session()?
        .timelines
        .unloaded_oldest_unread_event(&room_of(&args)?)
        .await?;
    Ok(event_ids(event))
}

pub(super) async fn mark_room_read_up_to(
    call: Call<'_>,
    args: MarkRoomReadUpToArgs,
) -> HubResult<()> {
    Ok(call
        .session()?
        .timelines
        .mark_read_up_to(
            &room_id(&args.room_id)?,
            event_id(&args.event_id)?,
            args.reached_latest,
            args.shows_deleted_messages,
        )
        .await?)
}

pub(super) async fn room_unread_mentions(call: Call<'_>, args: RoomArgs) -> HubResult<Vec<String>> {
    let mentions = call
        .session()?
        .timelines
        .unread_mentions(&room_of(&args)?)
        .await?;
    let mentions: Vec<String> = mentions.iter().map(ToString::to_string).collect();
    Ok(mentions)
}

pub(super) async fn jump_to_date_supported(call: Call<'_>) -> HubResult<bool> {
    Ok(call.session()?.timelines.jump_to_date_supported().await?)
}

pub(super) async fn room_event_at(
    call: Call<'_>,
    args: RoomEventAtArgs,
) -> HubResult<Option<String>> {
    let event = call
        .session()?
        .timelines
        .room_event_at(&room_id(&args.room_id)?, args.timestamp_ms)
        .await?;
    Ok(event_ids(event))
}

pub(super) async fn room_threads(
    call: Call<'_>,
    args: RoomThreadsArgs,
) -> HubResult<RoomThreadsPageData> {
    Ok(call
        .session()?
        .timelines
        .room_threads(&room_id(&args.room_id)?, args.load_more)
        .await?)
}

pub(super) async fn thread_latest_reply(
    call: Call<'_>,
    args: ThreadArgs,
) -> HubResult<Option<ThreadEventPreviewData>> {
    Ok(call
        .session()?
        .timelines
        .thread_latest_reply(
            &room_id(&args.room_id)?,
            &event_id(&args.thread_root_event_id)?,
        )
        .await?)
}

pub(super) async fn room_media_page(
    call: Call<'_>,
    args: RoomMediaPageArgs,
) -> HubResult<RoomMediaPageData> {
    let page = call
        .session()?
        .timelines
        .room_media_page(
            &room_id(&args.room_id)?,
            args.anchor_message_id.as_deref(),
            args.direction,
            args.limit,
        )
        .await?;
    Ok(page)
}

pub(super) async fn retry_room_decryption(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    Ok(call
        .session()?
        .timelines
        .retry_room_decryption(&room_of(&args)?)
        .await?)
}

pub(super) async fn pin_message(call: Call<'_>, args: RoomEventArgs) -> HubResult<()> {
    Ok(call
        .session()?
        .timelines
        .pin(&room_id(&args.room_id)?, &event_id(&args.event_id)?)
        .await?)
}

pub(super) async fn unpin_message(call: Call<'_>, args: RoomEventArgs) -> HubResult<()> {
    Ok(call
        .session()?
        .timelines
        .unpin(&room_id(&args.room_id)?, &event_id(&args.event_id)?)
        .await?)
}

pub(super) async fn pinned_messages(
    call: Call<'_>,
    args: RoomArgs,
) -> HubResult<PinnedMessagesData> {
    Ok(call
        .session()?
        .timelines
        .pinned_messages(&room_of(&args)?)
        .await?)
}

pub(super) async fn message_edit_history(
    call: Call<'_>,
    args: MessageEditHistoryArgs,
) -> HubResult<MessageEditHistoryData> {
    let shown_edit = args
        .shown_edit_event_id
        .as_deref()
        .map(event_id)
        .transpose()?;
    Ok(call
        .session()?
        .timelines
        .message_edit_history(
            &room_id(&args.room_id)?,
            &event_id(&args.event_id)?,
            shown_edit.as_deref(),
        )
        .await?)
}

pub(super) async fn event_source(
    call: Call<'_>,
    args: RoomEventArgs,
) -> HubResult<EventSourceData> {
    Ok(call
        .session()?
        .timelines
        .event_source(&room_id(&args.room_id)?, &event_id(&args.event_id)?)
        .await?)
}

pub(super) async fn typing_users(call: Call<'_>, args: RoomArgs) -> HubResult<TypingUsersData> {
    Ok(call
        .session()?
        .timelines
        .room_typing_users(&room_of(&args)?))
}

pub(super) async fn all_typing_users(call: Call<'_>) -> HubResult<Vec<TypingUsersData>> {
    Ok(call.session()?.timelines.all_typing_users())
}

async fn close(call: &Call<'_>, target: TimelineTarget) -> HubResult<()> {
    call.session()?.timelines.close(&target).await;
    Ok(())
}
