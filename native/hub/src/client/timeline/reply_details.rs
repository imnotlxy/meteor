//! The messages replies quote.

use super::{TimelineTarget, registry::try_ensure_timeline};
use crate::dto::{ChatMessageData, ChatReplyDetailsData};
use crate::error::{HubError, HubResult};
use matrix_sdk::ruma::OwnedEventId;

/// The SDK can only fetch what a reply quotes once its timeline holds the
/// reply, and a fetch the replaced timeline had under way is lost with it.
pub(super) fn awaiting_timeline_reply_details(mut message: ChatMessageData) -> ChatMessageData {
    if matches!(
        message.reply_details,
        Some(ChatReplyDetailsData::Unavailable | ChatReplyDetailsData::Pending)
    ) {
        message.reply_details = Some(ChatReplyDetailsData::AwaitingTimeline);
    }
    message
}

/// Fetches the message the reply `event_id` quotes with a single request,
/// unless the SDK already has it or is fetching it; the reply's details in the
/// timeline then show it. Returns `false` if the timeline does not hold the
/// reply, e.g. one carried over from the timeline a rebuilt one replaced: it
/// can be asked for again once the timeline holds it.
pub async fn fetch_reply_details(target: TimelineTarget<'_>, event_id: &str) -> HubResult<bool> {
    let event_id = OwnedEventId::try_from(event_id)
        .map_err(|error| HubError::sdk("Invalid event id", &error))?;
    let room_timeline = try_ensure_timeline(target).await?;
    match room_timeline
        .timeline
        .fetch_details_for_event(&event_id)
        .await
    {
        Ok(()) => Ok(true),
        Err(matrix_sdk_ui::timeline::Error::EventNotInTimeline(_)) => Ok(false),
        Err(error) => Err(HubError::sdk(
            "Could not load the replied-to message",
            &error,
        )),
    }
}
