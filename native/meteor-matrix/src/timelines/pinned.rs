//! Pinned messages (`m.room.pinned_events`): pin and unpin, and turning the
//! pinned event ids into messages for the chat banner and the pinned messages
//! page. What the store lacks of them is fetched and decrypted once; from then
//! on they read like any other event, edits and redactions included.

use super::{Timelines, lock, pagination::store_error};
use crate::accounts::AccountEvent;
use crate::rooms::state;
use meteor_dto::{ErrorCode, HubError, HubResult, PinnedMessagesData};
use meteor_net::NetError;
use ruma::{
    EventId, OwnedEventId, OwnedRoomId, RoomId,
    api::{client::state::send_state_event, error::ErrorKind},
    events::{StateEventType, room::pinned_events::RoomPinnedEventsEventContent},
};
use std::collections::{HashMap, HashSet};

/// One room's pinned messages as last published.
#[derive(Default)]
struct RoomPins {
    published: Option<PinnedMessagesData>,
    /// Asked for and not to be had: asking again would give the same.
    unavailable: HashSet<OwnedEventId>,
    /// Asked for without an answer that settles it. Not asked for again with
    /// every change in the room, only when sync recovers or the pins are asked
    /// for.
    failed_for_now: HashSet<OwnedEventId>,
    loading: bool,
    /// What changed while loading.
    load_again: bool,
}

#[derive(Default)]
pub(super) struct Pins(HashMap<OwnedRoomId, RoomPins>);

enum PinFetch {
    Stored,
    Unavailable,
    FailedForNow,
}

/// Whether the server said that the event is not to be had, rather than
/// failing to say anything about it.
fn settles_a_pin(error: &NetError) -> bool {
    matches!(
        error.api_kind(),
        Some(ErrorKind::NotFound | ErrorKind::Forbidden)
    )
}

impl Timelines {
    /// Fails early without permission so the user gets a clear reason instead
    /// of the homeserver's generic `M_FORBIDDEN`.
    async fn check_can_pin(&self, room_id: &RoomId) -> HubResult<()> {
        let can_pin = self
            .with_core(room_id, |core, _, _| Ok(core.can_pin()))
            .await?;
        if can_pin {
            return Ok(());
        }
        Err(HubError::new(
            ErrorCode::Forbidden,
            "You don't have permission to pin messages in this room",
        ))
    }

    pub async fn pin(&self, room_id: &RoomId, event_id: &EventId) -> HubResult<()> {
        self.check_can_pin(room_id).await?;
        let mut pinned = self.stored_pins(room_id).await?;
        if pinned.iter().any(|pin| pin == event_id) {
            return Ok(());
        }
        pinned.push(event_id.to_owned());
        self.put_pins(room_id, pinned, "Failed to pin message")
            .await
    }

    pub async fn unpin(&self, room_id: &RoomId, event_id: &EventId) -> HubResult<()> {
        self.check_can_pin(room_id).await?;
        let mut pinned = self.stored_pins(room_id).await?;
        let Some(place) = pinned.iter().position(|pin| pin == event_id) else {
            return Ok(());
        };
        pinned.remove(place);
        self.put_pins(room_id, pinned, "Failed to unpin message")
            .await
    }

    async fn stored_pins(&self, room_id: &RoomId) -> HubResult<Vec<OwnedEventId>> {
        let wanted = room_id.to_owned();
        self.inner
            .store
            .read(move |tx| {
                Ok(state::content::<RoomPinnedEventsEventContent>(
                    tx,
                    &wanted,
                    &StateEventType::RoomPinnedEvents,
                    "",
                )?
                .map(|content| content.pinned)
                .unwrap_or_default())
            })
            .await
            .map_err(store_error)
    }

    async fn put_pins(
        &self,
        room_id: &RoomId,
        pinned: Vec<OwnedEventId>,
        failure: &str,
    ) -> HubResult<()> {
        let request = send_state_event::v3::Request::new(
            room_id.to_owned(),
            &ruma::events::EmptyStateKey,
            &RoomPinnedEventsEventContent::new(pinned),
        )
        .map_err(|error| HubError::invalid(format!("Unreadable pinned events: {error}")))?;
        self.inner
            .net
            .send(request)
            .await
            .map(|_| ())
            .map_err(|error| error.to_hub(failure))
    }

    /// The room's pinned messages as they read now, with `is_loading` while
    /// some are still being fetched.
    pub async fn pinned_messages(&self, room_id: &RoomId) -> HubResult<PinnedMessagesData> {
        self.ask_again_for_failed_pins(room_id);
        if let Some(published) = lock(&self.inner.pins)
            .0
            .get(room_id)
            .and_then(|pins| pins.published.clone())
        {
            return Ok(published);
        }
        self.project_pins(room_id).await
    }

    async fn project_pins(&self, room_id: &RoomId) -> HubResult<PinnedMessagesData> {
        let is_loading = lock(&self.inner.pins)
            .0
            .get(room_id)
            .is_none_or(|pins| pins.loading);
        self.with_core(room_id, move |core, tx, _| {
            core.pinned_messages(tx, is_loading)
        })
        .await
    }

    /// Fetches what is missing of the pinned events and publishes them. One
    /// run at a time per room; what changes during it gets one more.
    pub(super) fn load_pins(&self, room_id: &RoomId) {
        {
            let mut pins = lock(&self.inner.pins);
            let room = pins.0.entry(room_id.to_owned()).or_default();
            if room.loading {
                room.load_again = true;
                return;
            }
            room.loading = true;
        }
        let this = self.clone();
        let room_id = room_id.to_owned();
        self.inner.tasks.spawn(async move {
            loop {
                this.publish_pins(&room_id).await;
                this.fetch_missing_pins(&room_id).await;
                let mut pins = lock(&this.inner.pins);
                let room = pins.0.entry(room_id.clone()).or_default();
                if !std::mem::take(&mut room.load_again) {
                    room.loading = false;
                    break;
                }
            }
            this.publish_pins(&room_id).await;
        });
    }

    fn ask_again_for_failed_pins(&self, room_id: &RoomId) {
        let asks_again = lock(&self.inner.pins)
            .0
            .get_mut(room_id)
            .is_some_and(|pins| !std::mem::take(&mut pins.failed_for_now).is_empty());
        if asks_again {
            self.load_pins(room_id);
        }
    }

    pub(super) fn sync_recovered(&self) {
        let rooms: Vec<_> = lock(&self.inner.pins).0.keys().cloned().collect();
        for room_id in rooms {
            self.ask_again_for_failed_pins(&room_id);
        }
    }

    async fn fetch_missing_pins(&self, room_id: &RoomId) {
        let skip: HashSet<OwnedEventId> = lock(&self.inner.pins)
            .0
            .get(room_id)
            .map(|pins| {
                let settled = pins.unavailable.iter();
                settled.chain(&pins.failed_for_now).cloned().collect()
            })
            .unwrap_or_default();
        let missing = self
            .with_core(room_id, move |core, tx, _| core.missing_pins(tx, &skip))
            .await;
        let Ok(missing) = missing else { return };
        let fetches = missing.into_iter().map(|event_id| async move {
            let fetched = self.fetch_pin(room_id, &event_id).await;
            (event_id, fetched)
        });
        let fetched = futures_util::future::join_all(fetches).await;
        let mut pins = lock(&self.inner.pins);
        let room = pins.0.entry(room_id.to_owned()).or_default();
        for (event_id, fetched) in fetched {
            match fetched {
                PinFetch::Stored => {}
                PinFetch::Unavailable => {
                    room.unavailable.insert(event_id);
                }
                PinFetch::FailedForNow => {
                    room.failed_for_now.insert(event_id);
                }
            }
        }
    }

    async fn fetch_pin(&self, room_id: &RoomId, event_id: &EventId) -> PinFetch {
        match self.request_event(room_id, event_id).await {
            Ok(event) => match self.store_events(room_id, &[event]).await {
                Ok(()) => PinFetch::Stored,
                Err(_) => PinFetch::FailedForNow,
            },
            Err(error) if settles_a_pin(&error) => PinFetch::Unavailable,
            Err(_) => PinFetch::FailedForNow,
        }
    }

    /// Publishes the pinned messages if they read differently now.
    async fn publish_pins(&self, room_id: &RoomId) {
        let Ok(data) = self.project_pins(room_id).await else {
            return;
        };
        {
            let mut pins = lock(&self.inner.pins);
            let room = pins.0.entry(room_id.to_owned()).or_default();
            if room.published.as_ref() == Some(&data) {
                return;
            }
            room.published = Some(data.clone());
        }
        (self.inner.sink.emit)(AccountEvent::PinnedMessages(data));
    }

    /// Something in the room changed, which may be the list, the power levels
    /// or a pinned event.
    pub(super) fn pins_may_have_changed(&self, room_id: &RoomId) {
        if lock(&self.inner.pins).0.contains_key(room_id) {
            self.load_pins(room_id);
        }
    }

    /// Nothing shows them any more.
    pub(super) fn forget_pins(&self, room_id: &RoomId) {
        lock(&self.inner.pins).0.remove(room_id);
    }
}
