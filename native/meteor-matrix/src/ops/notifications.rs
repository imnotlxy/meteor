//! What the app asks about the notifications it shows of what sync brought.

use super::support::{parse_room, session_of, while_running};
use crate::accounts::Account;
use crate::media::AvatarReach;
use crate::error::OpError;
use crate::notify;
use meteor_dto::PushNotificationData;
use ruma::EventId;

/// What there is to tell of the event right now: see [`notify::standing`].
pub async fn standing_notification(
    account: &Account,
    room_id: &str,
    event_id: &str,
) -> Result<PushNotificationData, OpError> {
    let session = session_of(account)?;
    let room_id = parse_room(room_id)?;
    let event_id = EventId::parse(event_id)
        .map_err(|error| OpError::invalid(format!("Invalid event id: {error}")))?;
    Ok(notify::standing(account, &session, &room_id, &event_id).await)
}

/// Where a small picture of `avatar_url` is kept for a notification to show,
/// fetched unless it is there. `None` if it can't be had.
pub async fn notification_avatar(
    account: &Account,
    avatar_url: &str,
) -> Result<Option<String>, OpError> {
    let session = session_of(account)?;
    let Some(app_dir) = account.dir().app_dir() else {
        return Ok(None);
    };
    let fetching = notify::cached_avatar(&session.net, app_dir, avatar_url, AvatarReach::Picture);
    let path = while_running(account, fetching).await?;
    Ok(path.map(|path| path.to_string_lossy().into_owned()))
}
