//! From an event and what the account knows to what the notification shows.
//! Both ways of getting at the event end here, so that they can't disagree.

use super::preview::{PreviewDraft, describe};
use crate::ops::notification_ringing;
use crate::rooms::{
    RoomsModel,
    event_log::{effective_raw, is_undecrypted, stored_event},
};
use crate::rtc::is_notification_type;
use meteor_dto::{MessagePreviewData, PushNotificationData, PushNotificationStatus};
use meteor_net::{Net, NetError};
use meteor_store::{Store, StoredEvent};
use ruma::{
    EventId, OwnedEventId, OwnedRoomId, RoomId,
    api::{client::room::get_room_event, error::ErrorKind},
    events::AnySyncTimelineEvent,
};

/// What a push is about.
#[derive(Clone, Debug)]
pub(super) struct Pushed {
    pub(super) room_id: OwnedRoomId,
    pub(super) event_id: OwnedEventId,
}

impl Pushed {
    pub(super) fn empty(&self, status: PushNotificationStatus) -> PushNotificationData {
        PushNotificationData::empty(status, &self.room_id, &self.event_id)
    }

    pub(super) fn failed(&self, error: impl Into<String>) -> PushNotificationData {
        PushNotificationData::failed(&self.room_id, &self.event_id, error)
    }
}

/// Why a push could not be looked at.
#[derive(Debug)]
pub(super) enum Trouble {
    /// Says by its type whether going on makes sense.
    Net(NetError),
    Other(String),
}

impl std::fmt::Display for Trouble {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Net(error) => write!(f, "{error}"),
            Self::Other(error) => f.write_str(error),
        }
    }
}

impl From<String> for Trouble {
    fn from(error: String) -> Self {
        Self::Other(error)
    }
}

/// The event as stored, or else as the server has it. `None` if it does not.
pub(super) async fn find_event(
    store: &Store,
    net: &Net,
    room_id: &RoomId,
    event_id: &EventId,
) -> Result<Option<StoredEvent>, Trouble> {
    let (read_room, read_event) = (room_id.to_owned(), event_id.to_owned());
    let stored = store
        .read(move |tx| tx.event(&read_room, &read_event))
        .await
        .map_err(|error| Trouble::Other(error.to_string()))?;
    if stored.is_some() {
        return Ok(stored);
    }
    let request = get_room_event::v3::Request::new(room_id.to_owned(), event_id.to_owned());
    match net.send(request).await {
        Ok(response) => Ok(stored_event(room_id, &response.event.cast_unchecked())),
        Err(error) if error.api_kind() == Some(&ErrorKind::NotFound) => Ok(None),
        Err(error) => Err(Trouble::Net(error)),
    }
}

/// Decides what becomes of the event, decrypted by now if that is possible.
pub(super) async fn present_event(
    rooms: &RoomsModel,
    pushed: &Pushed,
    event: &StoredEvent,
) -> Result<PushNotificationData, String> {
    if event.redacted {
        return Ok(pushed.empty(PushNotificationStatus::Redacted));
    }
    let raw = effective_raw(event).clone();
    let facts = rooms
        .notified_event(pushed.room_id.clone(), event.sender.clone(), raw.clone())
        .await
        .map_err(|error| error.to_string())?;
    let Some(facts) = facts else {
        return Ok(pushed.empty(PushNotificationStatus::NotFound));
    };
    if facts.sender_is_ignored || !facts.verdict.notifies {
        return Ok(pushed.empty(PushNotificationStatus::FilteredOut));
    }
    let mut ringing = None;
    if is_call_notification(event) {
        ringing = notification_ringing(rooms.store(), &pushed.room_id, rooms.own_user_id(), &raw)
            .await
            .map_err(|error| error.to_string())?;
        if ringing.is_none() {
            return Ok(pushed.empty(PushNotificationStatus::FilteredOut));
        }
    }
    let draft = if is_undecrypted(event) {
        Some(PreviewDraft::Ready(MessagePreviewData::Encrypted))
    } else {
        let parsed: AnySyncTimelineEvent = raw
            .deserialize()
            .map_err(|error| format!("Invalid event: {error}"))?;
        describe(&parsed, rooms.hides_unknown_msgtypes())
    };
    let Some(draft) = draft else {
        return Ok(pushed.empty(PushNotificationStatus::FilteredOut));
    };
    let sender_id = event.sender.to_string();
    let shown_sender = facts
        .sender_name
        .clone()
        .unwrap_or_else(|| sender_id.clone());
    let preview = draft.resolve(&sender_id, shown_sender, rooms.own_user_id().as_str());
    Ok(PushNotificationData {
        status: PushNotificationStatus::Event,
        room_id: pushed.room_id.to_string(),
        event_id: pushed.event_id.to_string(),
        room_name: Some(facts.room.name),
        room_avatar_url: facts.room.avatar_url,
        room_avatar_path: None,
        is_direct: facts.room.is_direct,
        sender_id: Some(sender_id),
        sender_name: facts.sender_name,
        timestamp_millis: Some(event.ts.get().into()),
        preview: Some(preview),
        is_mention: facts.verdict.highlights,
        is_noisy: facts.verdict.sounds,
        awaiting_key: false,
        ringing,
        error: None,
    })
}

/// Whether `event` can be read and tells of a call.
pub(super) fn is_call_notification(event: &StoredEvent) -> bool {
    !is_undecrypted(event)
        && effective_raw(event)
            .get_field::<String>("type")
            .ok()
            .flatten()
            .is_some_and(|event_type| is_notification_type(&event_type))
}

/// `None` unless the user is invited to the room, whose events the server
/// won't show then.
pub(super) async fn present_invite(
    rooms: &RoomsModel,
    pushed: &Pushed,
) -> Result<Option<PushNotificationData>, String> {
    let invite = rooms
        .notified_invite(pushed.room_id.clone())
        .await
        .map_err(|error| error.to_string())?;
    let Some(invite) = invite else {
        return Ok(None);
    };
    if !invite.verdict.notifies {
        return Ok(Some(pushed.empty(PushNotificationStatus::FilteredOut)));
    }
    Ok(Some(PushNotificationData {
        status: PushNotificationStatus::Event,
        room_id: pushed.room_id.to_string(),
        event_id: pushed.event_id.to_string(),
        room_name: Some(invite.room.name),
        room_avatar_url: invite.room.avatar_url,
        room_avatar_path: None,
        is_direct: invite.room.is_direct,
        sender_id: invite.inviter.map(|inviter| inviter.to_string()),
        sender_name: invite.inviter_name,
        timestamp_millis: None,
        preview: Some(MessagePreviewData::Invitation),
        is_mention: invite.verdict.highlights,
        is_noisy: invite.verdict.sounds,
        awaiting_key: false,
        ringing: None,
        error: None,
    }))
}
