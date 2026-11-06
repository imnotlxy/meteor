//! What the actions need to know of existing events, wherever those are.

use super::{queue::SendQueue, request::QueuedRequest};
use crate::rooms::{effective_raw, is_known_encrypted};
use crate::runtime::Session;
use matrix_sdk_crypto::{DecryptionSettings, TrustRequirement};
use meteor_dto::{ErrorCode, HubError};
use meteor_rules::edits::{EditCandidate, EditEvent, valid_edits_latest_first};
use meteor_store::{ReadTx, SendStage, StoreError, StoredEvent};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, RoomId,
    api::client::room::get_room_event,
    events::{AnySyncTimelineEvent, TimelineEventType, relation::RelationType},
    serde::Raw,
};
use serde::Deserialize;
use serde_json::{Value, json};

/// An event as whoever can read it sees it.
#[derive(Clone, Debug)]
pub(super) struct KnownEvent {
    pub(super) event_id: OwnedEventId,
    pub(super) sender: OwnedUserId,
    pub(super) timestamp: MilliSecondsSinceUnixEpoch,
    pub(super) event_type: String,
    pub(super) content: Value,
    pub(super) raw: Raw<AnySyncTimelineEvent>,
    pub(super) encrypted: bool,
    pub(super) redacted: bool,
}

#[derive(Deserialize)]
struct Head {
    sender: OwnedUserId,
    origin_server_ts: MilliSecondsSinceUnixEpoch,
    #[serde(rename = "type")]
    event_type: String,
    #[serde(default)]
    content: Value,
}

impl KnownEvent {
    fn read(
        event_id: OwnedEventId,
        raw: Raw<AnySyncTimelineEvent>,
        encrypted: bool,
        redacted: bool,
    ) -> Option<Self> {
        let head: Head = raw.deserialize_as_unchecked().ok()?;
        Some(Self {
            event_id,
            sender: head.sender,
            timestamp: head.origin_server_ts,
            event_type: head.event_type,
            content: head.content,
            raw,
            encrypted,
            redacted,
        })
    }

    pub(super) fn of_stored(event: &StoredEvent) -> Option<Self> {
        Self::read(
            event.event_id.clone(),
            effective_raw(event).clone(),
            event.decrypted.is_some(),
            event.redacted,
        )
    }

    /// The thread the event is in.
    pub(super) fn thread_root(&self) -> Option<OwnedEventId> {
        let relation = self.content.get("m.relates_to")?;
        if relation.get("rel_type")?.as_str()? != RelationType::Thread.as_str() {
            return None;
        }
        EventId::parse(relation.get("event_id")?.as_str()?).ok()
    }

    pub(super) fn edit_event(&self) -> EditEvent<'_> {
        EditEvent {
            raw: &self.raw,
            encrypted: self.encrypted,
        }
    }
}

/// What the event sent as `event_id` was, while sync hasn't brought it back.
fn just_sent(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    event_id: &EventId,
    own_user_id: &OwnedUserId,
) -> Result<Option<KnownEvent>, StoreError> {
    for row in tx.room_sends(room_id)? {
        if row.stage != SendStage::Sent {
            continue;
        }
        let Ok(request) = QueuedRequest::of(&row) else {
            continue;
        };
        if request.sent_as.as_deref() != Some(event_id) {
            continue;
        }
        let event = json!({
            "event_id": event_id,
            "sender": own_user_id,
            "origin_server_ts": row.queued_at,
            "type": request.event_type,
            "content": request.content,
        });
        let raw = Raw::new(&event)
            .map_err(StoreError::undecodable)?
            .cast_unchecked();
        let encrypted = is_known_encrypted(tx, room_id)?;
        let known = KnownEvent::read(event_id.to_owned(), raw, encrypted, false);
        return Ok(known);
    }
    Ok(None)
}

pub(super) fn hub_failure(error: StoreError) -> HubError {
    HubError::new(ErrorCode::Unknown, error.to_string())
}

/// What the store and the queue can tell of an event.
enum Found {
    Known(KnownEvent),
    /// Stored as it came, for a key that came later or decrypting yet to
    /// happen.
    Ciphertext(Raw<AnySyncTimelineEvent>),
    Nothing,
}

fn found_locally(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    event_id: &EventId,
    own_user_id: &OwnedUserId,
) -> Result<Found, StoreError> {
    let stored = tx.event(room_id, event_id)?;
    let ciphertext = match stored {
        Some(stored) if stored.decrypted.is_some() || stored.redacted => {
            return Ok(KnownEvent::of_stored(&stored).map_or(Found::Nothing, Found::Known));
        }
        Some(stored) if stored.event_type == TimelineEventType::RoomEncrypted => Some(stored.raw),
        Some(stored) => {
            return Ok(KnownEvent::of_stored(&stored).map_or(Found::Nothing, Found::Known));
        }
        None => None,
    };
    if let Some(sent) = just_sent(tx, room_id, event_id, own_user_id)? {
        return Ok(Found::Known(sent));
    }
    Ok(ciphertext.map_or(Found::Nothing, Found::Ciphertext))
}

/// The event from the store, or else from the server, as for the target of an
/// edit draft restored after a restart.
pub(super) async fn known_event(
    session: &Session,
    queue: &SendQueue,
    room_id: &RoomId,
    event_id: &EventId,
) -> Result<KnownEvent, HubError> {
    let (read_room, read_event) = (room_id.to_owned(), event_id.to_owned());
    let own_user_id = queue.own_user_id().to_owned();
    let found = session
        .store
        .read(move |tx| found_locally(tx, &read_room, &read_event, &own_user_id))
        .await
        .map_err(hub_failure)?;
    match found {
        Found::Known(event) => Ok(event),
        Found::Ciphertext(raw) => readable_event(session, room_id, event_id, raw).await,
        Found::Nothing => fetched_event(session, room_id, event_id).await,
    }
}

async fn fetched_event(
    session: &Session,
    room_id: &RoomId,
    event_id: &EventId,
) -> Result<KnownEvent, HubError> {
    let request = get_room_event::v3::Request::new(room_id.to_owned(), event_id.to_owned());
    let response = session
        .net
        .send(request)
        .await
        .map_err(|error| error.to_hub("Failed to load the message"))?;
    readable_event(session, room_id, event_id, response.event.cast_unchecked()).await
}

async fn readable_event(
    session: &Session,
    room_id: &RoomId,
    event_id: &EventId,
    raw: Raw<AnySyncTimelineEvent>,
) -> Result<KnownEvent, HubError> {
    let is_encrypted = raw
        .get_field::<String>("type")
        .ok()
        .flatten()
        .is_some_and(|event_type| event_type == "m.room.encrypted");
    let (raw, encrypted) = match is_encrypted {
        true => (decrypted(session, room_id, raw).await?, true),
        false => (raw, false),
    };
    KnownEvent::read(event_id.to_owned(), raw, encrypted, false)
        .ok_or_else(|| HubError::new(ErrorCode::Unknown, "The event can't be read"))
}

async fn decrypted(
    session: &Session,
    room_id: &RoomId,
    raw: Raw<AnySyncTimelineEvent>,
) -> Result<Raw<AnySyncTimelineEvent>, HubError> {
    let unreadable =
        |error: &dyn std::fmt::Display| HubError::new(ErrorCode::Unknown, error.to_string());
    let guard = session
        .crypto
        .guard()
        .await
        .map_err(|error| unreadable(&error))?;
    let settings = DecryptionSettings {
        sender_device_trust_requirement: TrustRequirement::Untrusted,
    };
    let decrypted = guard
        .decrypt_room_event(raw.cast_ref_unchecked(), room_id, &settings)
        .await
        .map_err(|error| unreadable(&error))?;
    Ok(decrypted.event.cast_unchecked())
}

/// The content the latest valid edit gave `original`, or its own.
pub(super) fn latest_content(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    original: &KnownEvent,
) -> Result<Value, StoreError> {
    let edits = tx.related_events(
        room_id,
        &original.event_id,
        Some(&RelationType::Replacement),
    )?;
    let unredacted: Vec<KnownEvent> = edits
        .iter()
        .filter(|edit| !edit.redacted)
        .filter_map(KnownEvent::of_stored)
        .collect();
    let latest =
        valid_edits_latest_first(original.edit_event(), &unredacted, |edit| EditCandidate {
            event: edit.edit_event(),
            ts: edit.timestamp,
            event_id: &edit.event_id,
        })
        .next();
    let new_content = latest.and_then(|edit| edit.content.get("m.new_content"));
    Ok(new_content.unwrap_or(&original.content).clone())
}
