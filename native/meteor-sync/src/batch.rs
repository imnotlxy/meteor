//! A sync response, cut along the lines of what consumes it.

use crate::Generation;
use ruma::{
    OneTimeKeyAlgorithm, OwnedRoomId, OwnedUserId, RoomId, UInt,
    api::client::sync::sync_events::{DeviceLists, v5},
    events::{
        AnyGlobalAccountDataEvent, AnyRoomAccountDataEvent, AnySyncTimelineEvent, AnyToDeviceEvent,
        StateEventType, receipt::SyncReceiptEvent, typing::SyncTypingEvent,
    },
    profile::UserProfileUpdate,
    serde::Raw,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
};

/// One exchange of one connection instance, so that nothing late from another
/// connection or from a run before this one can pass for it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) struct ExchangeId {
    pub(crate) connection: &'static str,
    pub(crate) generation: Generation,
    pub(crate) serial: u64,
}

/// Names a batch for [`commit`](crate::Connection::commit).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct BatchId(pub(crate) ExchangeId);

/// The `required_state` selectors in effect for a room, shared between all
/// the rooms a request treated alike.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StateSelectors(Arc<[(StateEventType, String)]>);

impl StateSelectors {
    pub(crate) fn new(selectors: Vec<(StateEventType, String)>) -> Self {
        Self(selectors.into())
    }

    pub fn as_slice(&self) -> &[(StateEventType, String)] {
        &self.0
    }

    /// The selectors name this very event. `$LAZY` names none: which members
    /// it brings is up to the server.
    pub fn covers(&self, event_type: &StateEventType, state_key: &str) -> bool {
        self.0
            .iter()
            .any(|(selected, key)| selected == event_type && (key == state_key || key == "*"))
    }
}

/// What `required_state` of a room stands for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StateScope {
    /// All there is for the selectors: replaces what is stored for them.
    Whole,
    /// What changed. State that is left out did not change, unless the
    /// selectors grew, when it is simply unknown.
    Changes,
}

/// What a room's entry in a response can be trusted to say about its state.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StateCoverage {
    pub selectors: StateSelectors,
    pub scope: StateScope,
}

impl StateCoverage {
    /// An event left out of `required_state` does not exist, as opposed to
    /// not having changed or not having been asked for.
    pub fn missing_means_absent(&self, event_type: &StateEventType, state_key: &str) -> bool {
        self.scope == StateScope::Whole && self.selectors.covers(event_type, state_key)
    }
}

/// What the request of a rooms connection asked for, room by room.
pub(crate) struct AskedState<'a> {
    pub(crate) list: &'a StateSelectors,
    pub(crate) subscription: &'a StateSelectors,
    pub(crate) subscribed: &'a BTreeSet<OwnedRoomId>,
}

impl AskedState<'_> {
    /// Servers combine the list and the subscription of a room, and the
    /// subscription asks for all the list does and more.
    fn selectors_of(&self, room_id: &RoomId) -> &StateSelectors {
        if self.subscribed.contains(room_id) {
            self.subscription
        } else {
            self.list
        }
    }

    /// An invite carries stripped state only, so an empty `required_state`
    /// says nothing there. A server that leaves out `initial` gets its room
    /// read as changes, which claims the least.
    fn coverage(&self, room_id: &RoomId, room: &v5::response::Room) -> Option<StateCoverage> {
        room.invite_state.is_none().then(|| StateCoverage {
            selectors: self.selectors_of(room_id).clone(),
            scope: if room.initial == Some(true) {
                StateScope::Whole
            } else {
                StateScope::Changes
            },
        })
    }
}

/// Everything one response brought. Nothing of it counts as received until
/// the caller has stored it along with [`pos`](Self::pos) and committed.
#[derive(Clone, Debug)]
pub struct SyncBatch {
    id: BatchId,
    /// To be stored with the data: for rooms in the same transaction, for
    /// encryption after the Olm changes are saved.
    pub pos: String,
    /// The request had no position: this is the first answer of a new
    /// session, whose rooms start over rather than continue what is stored.
    pub new_session: bool,
    /// How many rooms the room list holds, if the response said.
    pub list_count: Option<u32>,
    pub rooms: BTreeMap<OwnedRoomId, RoomBatch>,
    pub account_data: Vec<Raw<AnyGlobalAccountDataEvent>>,
    pub profiles: BTreeMap<OwnedUserId, UserProfileUpdate>,
    pub encryption: EncryptionBatch,
}

/// What a response brought for one room, wherever in the response it was.
#[derive(Clone, Debug, Default)]
pub struct RoomBatch {
    /// `None` for a room that only the extensions mention.
    pub room: Option<v5::response::Room>,
    /// How to read the state of [`room`](Self::room). `None` if it says
    /// nothing either way: no entry for the room, or an invite.
    pub state: Option<StateCoverage>,
    pub account_data: Vec<Raw<AnyRoomAccountDataEvent>>,
    pub receipts: Option<Raw<SyncReceiptEvent>>,
    pub typing: Option<Raw<SyncTypingEvent>>,
    /// Sticky events from before the timeline of [`room`](Self::room), which
    /// may hold sticky events of its own. See [`crate::sticky`].
    pub sticky_events: Vec<Raw<AnySyncTimelineEvent>>,
}

/// The input of `OlmMachine::receive_sync_changes_msc4186`.
#[derive(Clone, Debug, Default)]
pub struct EncryptionBatch {
    pub to_device_events: Vec<Raw<AnyToDeviceEvent>>,
    /// Goes into the crypto store with the Olm changes, never elsewhere.
    pub to_device_next_batch: Option<String>,
    pub device_lists: DeviceLists,
    pub one_time_keys_count: BTreeMap<OneTimeKeyAlgorithm, UInt>,
    pub unused_fallback_key_types: Option<Vec<OneTimeKeyAlgorithm>>,
}

impl SyncBatch {
    pub(crate) fn new(
        id: BatchId,
        response: v5::Response,
        new_session: bool,
        asked: Option<AskedState<'_>>,
        list_count: Option<u32>,
    ) -> Self {
        let v5::Response {
            pos,
            rooms,
            extensions,
            ..
        } = response;
        let v5::response::Extensions {
            to_device,
            e2ee,
            account_data,
            receipts,
            typing,
            profiles,
            sticky_events,
            ..
        } = extensions;

        let mut merged: BTreeMap<OwnedRoomId, RoomBatch> = rooms
            .into_iter()
            .map(|(room_id, room)| {
                let room = RoomBatch {
                    state: asked
                        .as_ref()
                        .and_then(|asked| asked.coverage(&room_id, &room)),
                    room: Some(room),
                    ..RoomBatch::default()
                };
                (room_id, room)
            })
            .collect();
        for (room_id, events) in account_data.rooms {
            merged.entry(room_id).or_default().account_data = events;
        }
        for (room_id, event) in receipts.rooms {
            merged.entry(room_id).or_default().receipts = Some(event);
        }
        for (room_id, event) in typing.rooms {
            merged.entry(room_id).or_default().typing = Some(event);
        }
        for (room_id, room) in sticky_events.rooms {
            merged.entry(room_id).or_default().sticky_events = room.events;
        }

        let (to_device_next_batch, to_device_events) = to_device
            .map_or((None, Vec::new()), |to_device| {
                (Some(to_device.next_batch), to_device.events)
            });

        Self {
            id,
            pos,
            new_session,
            list_count,
            rooms: merged,
            account_data: account_data.global,
            profiles: profiles.users,
            encryption: EncryptionBatch {
                to_device_events,
                to_device_next_batch,
                device_lists: e2ee.device_lists,
                one_time_keys_count: e2ee.device_one_time_keys_count,
                unused_fallback_key_types: e2ee.device_unused_fallback_key_types,
            },
        }
    }

    pub fn id(&self) -> BatchId {
        self.id
    }
}
