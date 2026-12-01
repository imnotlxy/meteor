//! Events and rooms for the timeline's tests.

use crate::{
    aggregator::{Aggregator, RoomContext},
    event::{Encryption, StoredEvent},
    item::{ItemId, ItemModel},
    project::{ItemDetails, Profile, Profiles, ProjectionContext, RoomMessagePermissions, project},
};
use meteor_dto::{
    ChatMessageData, ChatReadReceiptData, ChatReplyDetailsData, ChatThreadSummaryData,
};
pub(crate) use meteor_fixtures::{
    ALICE, BOB, MALLORY, ME, MODERATOR, edit, encrypted, event, event_id, message, reaction,
    redaction, text, user,
};
use ruma::{
    EventId, OwnedUserId, UserId, events::room::power_levels::RoomPowerLevels,
    room_version_rules::AuthorizationRules, serde::Raw,
};
use serde_json::{Value, json};
use std::collections::{BTreeSet, HashSet};

pub(crate) fn item_id(id: &str) -> ItemId {
    ItemId::Event(event_id(id))
}

pub(crate) fn stored(event: &Value) -> StoredEvent {
    stored_as(event, Encryption::Plain)
}

pub(crate) fn stored_as(event: &Value, encryption: Encryption) -> StoredEvent {
    match Raw::new(event) {
        Ok(raw) => StoredEvent {
            raw: raw.cast_unchecked(),
            encryption,
        },
        Err(error) => panic!("test events serialize: {error}"),
    }
}

pub(crate) fn poll_start(
    id: &str,
    sender: &str,
    ts: u64,
    kind: &str,
    max_selections: u64,
) -> Value {
    event(
        "org.matrix.msc3381.poll.start",
        id,
        sender,
        ts,
        json!({
            "org.matrix.msc1767.text": "Lunch?",
            "org.matrix.msc3381.poll.start": poll_block("Lunch?", kind, max_selections),
        }),
    )
}

fn poll_block(question: &str, kind: &str, max_selections: u64) -> Value {
    json!({
        "question": { "org.matrix.msc1767.text": question },
        "kind": kind,
        "max_selections": max_selections,
        "answers": [
            { "id": "yes", "org.matrix.msc1767.text": "Yes" },
            { "id": "no", "org.matrix.msc1767.text": "No" },
        ],
    })
}

pub(crate) fn poll_edit(id: &str, sender: &str, ts: u64, target: &str, question: &str) -> Value {
    event(
        "org.matrix.msc3381.poll.start",
        id,
        sender,
        ts,
        json!({
            "org.matrix.msc1767.text": format!("* {question}"),
            "org.matrix.msc3381.poll.start": poll_block(question, "org.matrix.msc3381.poll.disclosed", 1),
            "m.new_content": {
                "org.matrix.msc1767.text": question,
                "org.matrix.msc3381.poll.start": poll_block(question, "org.matrix.msc3381.poll.disclosed", 1),
            },
            "m.relates_to": { "rel_type": "m.replace", "event_id": target },
        }),
    )
}

pub(crate) fn vote(id: &str, sender: &str, ts: u64, target: &str, answers: &[&str]) -> Value {
    event(
        "org.matrix.msc3381.poll.response",
        id,
        sender,
        ts,
        json!({
            "org.matrix.msc3381.poll.response": { "answers": answers },
            "m.relates_to": { "rel_type": "m.reference", "event_id": target },
        }),
    )
}

pub(crate) fn poll_end(id: &str, sender: &str, ts: u64, target: &str) -> Value {
    event(
        "org.matrix.msc3381.poll.end",
        id,
        sender,
        ts,
        json!({
            "org.matrix.msc1767.text": "Ended",
            "org.matrix.msc3381.poll.end": {},
            "m.relates_to": { "rel_type": "m.reference", "event_id": target },
        }),
    )
}

pub(crate) const DISCLOSED: &str = "org.matrix.msc3381.poll.disclosed";
pub(crate) const UNDISCLOSED: &str = "org.matrix.msc3381.poll.undisclosed";

pub(crate) fn power_levels_of(content: Value) -> RoomPowerLevels {
    meteor_fixtures::power_levels(content, &AuthorizationRules::V1, [])
}

/// A room where only [`MODERATOR`] may redact others' events.
pub(crate) fn power_levels() -> RoomPowerLevels {
    power_levels_of(json!({ "users": { MODERATOR: 50 } }))
}

pub(crate) struct NoProfiles;

impl Profiles for NoProfiles {
    fn profile(&self, _: &UserId) -> Option<Profile> {
        None
    }
}

pub(crate) struct NoDetails;

impl ItemDetails for NoDetails {
    fn reply_details(&self, _: &str) -> ChatReplyDetailsData {
        ChatReplyDetailsData::Unavailable
    }

    fn thread_summary(&self, _: &EventId) -> Option<ChatThreadSummaryData> {
        None
    }

    fn read_receipts(&self, _: &EventId) -> Vec<ChatReadReceiptData> {
        Vec::new()
    }
}

/// A room to apply events to, from the view of [`ME`].
pub(crate) struct Room {
    pub(crate) aggregator: Aggregator,
    pub(crate) power_levels: Option<RoomPowerLevels>,
    pub(crate) hide_unknown_msgtypes: bool,
    pub(crate) is_direct: bool,
    pub(crate) ignored: BTreeSet<OwnedUserId>,
}

impl Room {
    pub(crate) fn new() -> Self {
        Self {
            aggregator: Aggregator::default(),
            power_levels: Some(power_levels()),
            hide_unknown_msgtypes: false,
            is_direct: false,
            ignored: BTreeSet::new(),
        }
    }

    pub(crate) fn with(events: &[Value]) -> Self {
        let mut room = Self::new();
        for event in events {
            room.apply(event);
        }
        room
    }

    pub(crate) fn context(&self) -> RoomContext<'_> {
        RoomContext {
            own_user_id: user(ME),
            power_levels: self.power_levels.as_ref(),
            push: None,
            hide_unknown_msgtypes: self.hide_unknown_msgtypes,
            is_direct: self.is_direct,
            ignored: &self.ignored,
        }
    }

    pub(crate) fn apply(&mut self, event: &Value) -> crate::item::DirtySet {
        self.apply_stored(stored(event))
    }

    pub(crate) fn apply_stored(&mut self, event: StoredEvent) -> crate::item::DirtySet {
        let power_levels = self.power_levels.take();
        let dirty = self.aggregator.apply(
            event,
            &RoomContext {
                own_user_id: user(ME),
                power_levels: power_levels.as_ref(),
                push: None,
                hide_unknown_msgtypes: self.hide_unknown_msgtypes,
                is_direct: self.is_direct,
                ignored: &self.ignored,
            },
        );
        self.power_levels = power_levels;
        dirty
    }

    /// Loads new power levels, as a room does when they arrive or change.
    pub(crate) fn set_power_levels(&mut self, levels: RoomPowerLevels) -> crate::item::DirtySet {
        self.power_levels = Some(levels);
        let power_levels = self.power_levels.take();
        let dirty = self.aggregator.settle_poll_ends(&RoomContext {
            own_user_id: user(ME),
            power_levels: power_levels.as_ref(),
            push: None,
            hide_unknown_msgtypes: self.hide_unknown_msgtypes,
            is_direct: self.is_direct,
            ignored: &self.ignored,
        });
        self.power_levels = power_levels;
        dirty
    }

    pub(crate) fn item(&self, id: &ItemId) -> Option<ItemModel> {
        self.aggregator.item(id, &self.context())
    }

    pub(crate) fn message(&self, id: &str) -> ChatMessageData {
        match self.projected(&item_id(id)) {
            Some(message) => message,
            None => panic!("{id} has no item"),
        }
    }

    pub(crate) fn projected(&self, id: &ItemId) -> Option<ChatMessageData> {
        let item = self.item(id)?;
        Some(project(&item, &projection_context(&HashSet::new())))
    }

    /// Every item as bytes, sorted, to compare whole rooms.
    pub(crate) fn rendered(&self) -> Vec<(ItemId, Vec<u8>)> {
        let mut items = self
            .aggregator
            .item_ids()
            .filter_map(|id| {
                let message = self.projected(&id)?;
                let bytes = serde_json::to_vec(&message).unwrap_or_default();
                Some((id, bytes))
            })
            .collect::<Vec<_>>();
        items.sort();
        items
    }
}

pub(crate) fn projection_context(pinned_event_ids: &HashSet<String>) -> ProjectionContext<'_> {
    ProjectionContext {
        own_user_id: user(ME),
        permissions: RoomMessagePermissions::of_plain_member(),
        pinned_event_ids,
        send_queue_paused: false,
        profiles: &NoProfiles,
        details: &NoDetails,
    }
}

/// Calls `visit` with every order of `count` items (Heap's algorithm).
pub(crate) fn for_each_permutation(count: usize, mut visit: impl FnMut(&[usize])) {
    let mut order = (0..count).collect::<Vec<_>>();
    let mut state = vec![0; count];
    visit(&order);
    let mut index = 0;
    while index < count {
        if state[index] < index {
            order.swap(if index % 2 == 0 { 0 } else { state[index] }, index);
            visit(&order);
            state[index] += 1;
            index = 0;
        } else {
            state[index] = 0;
            index += 1;
        }
    }
}
