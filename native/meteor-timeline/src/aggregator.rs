//! L2: edits, reactions, redactions and polls folded onto their targets.
//!
//! Events reach a timeline in any order: backpagination brings a message
//! after its reactions, federation delays an edit past a newer one, a key
//! arrives after what it decrypts. So applying an event only records it in
//! sets, and every conclusion is drawn when an item is read, from those sets
//! in a fixed order. Which order events came in thus cannot change an item,
//! there is nothing to undo when a redaction removes an edit, and no event
//! has to wait for the one it relates to.
//!
//! Two things are kept on purpose instead. Ending a poll is a one-off fact, so
//! a later change of power levels does not overturn an end, as in Element: the
//! verdict is kept from the first time both the poll and the room's power
//! levels are known. And an item keeps the id it was first shown with, so that
//! Dart does not remount a bubble when its event comes back.

use crate::{
    calls::{CallFact, CallHistory, is_call_type},
    event::{Encryption, EventKey, Header, StoredEvent, read_event},
    item::{
        CallItem, DirtySet, FailedChange, ItemContent, ItemId, ItemModel, LocalSendState,
        ReactionGroup, ReactionSender,
    },
};
use meteor_dto::ChatSendFailureData;
use meteor_rules::{
    edits::{EditCandidate, EditEvent, check_replacement, valid_edits_latest_first},
    highlights::{PushEvaluator, current_event},
    html::{ShownDocuments, sanitize_msgtype},
    polls::{PollEdit, PollRelations, PollResponse, may_end_poll, resolve_poll},
    reactions::{is_image_reaction_key, shortcode_from_reaction_content},
    redactions::{Redaction, redaction_from_event_json},
    room_events::{redacted_state_event, sync_state_event},
    unknown_msgtypes::hides_msgtype,
    verdict::{EventFacts, RelationKind, Role, TypeKind, Verdict, judge},
};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedTransactionId, OwnedUserId, UserId,
    events::{
        AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
        poll::unstable_start::{UnstablePollStartContentBlock, UnstablePollStartEventContent},
        room::{
            message::{MessageType, Relation, RoomMessageEventContentWithoutRelation},
            power_levels::RoomPowerLevels,
        },
    },
    html::RemoveReplyFallback,
    serde::Raw,
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    sync::OnceLock,
};

const REPLACE: &str = "m.replace";
const ANNOTATION: &str = "m.annotation";
const REACTION_TYPE: &str = "m.reaction";
const REDACTION_TYPE: &str = "m.room.redaction";
const ENCRYPTED_TYPE: &str = "m.room.encrypted";
const POLL_START_TYPE: &str = "org.matrix.msc3381.poll.start";

/// Event types that show as a deleted message when a redaction reaches them.
/// Anything else only ever aggregated onto something, or never showed, so a
/// redaction has no item to take. History is another matter: see
/// [`Entry::is_stripped_unknown`].
const DELETABLE_TYPES: [&str; 4] = [
    "m.room.message",
    "m.sticker",
    POLL_START_TYPE,
    ENCRYPTED_TYPE,
];

/// What judging events takes of the room. All of it is read when asked for,
/// so a change here only takes projecting the items again, after
/// [`Aggregator::settle_poll_ends`] for new power levels.
#[derive(Clone, Copy)]
pub struct RoomContext<'a> {
    pub own_user_id: &'a UserId,
    /// `None` until the room's power levels are known, when only an end by
    /// its poll's creator counts.
    pub power_levels: Option<&'a RoomPowerLevels>,
    /// `None` until the room has what push rules need, when nothing is
    /// highlighted.
    pub push: Option<&'a PushEvaluator>,
    pub hide_unknown_msgtypes: bool,
    /// Whether `m.direct` has the room, where a call's notification that
    /// doesn't say how to tell of it rings.
    pub is_direct: bool,
    /// Whom the account ignores: what they sent stays stored and stops
    /// showing, so that it is back as soon as they are no longer ignored.
    pub ignored: &'a BTreeSet<OwnedUserId>,
}

impl RoomContext<'_> {
    fn is_ignored(&self, sender: &UserId) -> bool {
        sender != self.own_user_id && self.ignored.contains(sender)
    }
}

/// A row of the send queue that has an item of its own.
#[derive(Clone, Debug)]
pub struct LocalEvent {
    pub transaction_id: OwnedTransactionId,
    pub sender: OwnedUserId,
    pub event_type: String,
    pub content: Value,
    pub timestamp: MilliSecondsSinceUnixEpoch,
    pub send_state: LocalSendState,
}

/// A row of the send queue that changes another item while it is under way.
#[derive(Clone, Debug, PartialEq)]
pub enum LocalAggregation {
    /// `new_content` as `m.new_content` will carry it.
    Edit {
        new_content: Value,
        timestamp: MilliSecondsSinceUnixEpoch,
    },
    Reaction {
        key: String,
        shortcode: Option<String>,
        timestamp: MilliSecondsSinceUnixEpoch,
    },
    Redaction,
    PollResponse {
        answers: Vec<String>,
        timestamp: MilliSecondsSinceUnixEpoch,
    },
    PollEnd,
}

struct Entry {
    header: Header,
    raw: Raw<AnySyncTimelineEvent>,
    encryption: Encryption,
    /// `raw` read in full, the first time an item needs it: items are read
    /// far more often than events change. It belongs to this copy of the
    /// event and goes with it when a better one takes its place, be that a
    /// decrypted or a stripped one; an edit, a reaction or a redaction is an
    /// event of its own and leaves what this one says alone.
    read: OnceLock<Option<Box<AnySyncTimelineEvent>>>,
}

impl Entry {
    fn new(header: Header, raw: Raw<AnySyncTimelineEvent>, encryption: Encryption) -> Self {
        Self {
            header,
            raw,
            encryption,
            read: OnceLock::new(),
        }
    }

    /// The event as [`read_event`] reads it, `None` if that fails.
    fn read(&self) -> Option<&AnySyncTimelineEvent> {
        self.read
            .get_or_init(|| read_event(&self.raw).ok().map(Box::new))
            .as_deref()
    }

    /// Which copy of an event to keep: a redaction's stripped form is final,
    /// and a clear event beats one still encrypted. Identical ranks fall to
    /// the JSON, so that even copies differing in `unsigned` settle the same
    /// in any order.
    fn rank(&self) -> (bool, bool, &str) {
        (
            self.header.is_stripped,
            self.encryption != Encryption::Undecryptable,
            self.raw.json().get(),
        )
    }

    /// A stripped event has lost what it was related to, and history shows
    /// it as a deleted message like the event cache's other redacted events:
    /// nothing tells it from a message. Only once its relation is known can it
    /// be taken for an aggregation, which shows nothing.
    fn is_stripped_unknown(&self) -> bool {
        self.header.is_stripped && self.header.relation.is_none()
    }

    fn edit_event(&self) -> EditEvent<'_> {
        EditEvent {
            raw: &self.raw,
            encrypted: self.encryption == Encryption::Decrypted,
        }
    }
}

struct LocalEntry {
    entry: Entry,
    send_state: LocalSendState,
}

/// The aggregation state of one room. One instance serves every view of the
/// room: it only knows events, not which of them a view shows.
#[derive(Default)]
pub struct Aggregator {
    events: HashMap<OwnedEventId, Entry>,
    relations: HashMap<OwnedEventId, BTreeSet<EventKey>>,
    redactions: HashMap<OwnedEventId, BTreeSet<EventKey>>,
    end_verdicts: HashMap<OwnedEventId, bool>,
    /// The ends without a verdict, by the poll they end.
    pending_ends: HashMap<OwnedEventId, BTreeSet<OwnedEventId>>,
    local_events: BTreeMap<OwnedTransactionId, LocalEntry>,
    local_aggregations: HashMap<ItemId, Vec<(OwnedTransactionId, LocalAggregation)>>,
    /// The local aggregations the send queue holds back, with why.
    failed_aggregations: HashMap<OwnedTransactionId, Option<ChatSendFailureData>>,
    /// The events sends became, so that an update of the send queue running
    /// behind the log cannot bring back a local echo.
    echoes: HashMap<OwnedTransactionId, OwnedEventId>,
    /// The other way around, for the copies of an event that do not carry
    /// its transaction id, which only `/sync` to the sending device does.
    /// Also what keeps the id of the bubble: an event listed here goes by the
    /// transaction id. An event already shown under its own id is not listed.
    echo_transactions: HashMap<OwnedEventId, OwnedTransactionId>,
    /// What the events of calls say, and the calls drawn from that.
    calls: CallHistory,
    #[cfg(test)]
    pub(crate) ends_judged: usize,
}

impl Aggregator {
    /// Takes in an event, or a better copy of one: applying the decrypted
    /// form of an event takes the place of the encrypted one. Returns the
    /// items that may read differently now; what cannot be placed at all is
    /// dropped.
    pub fn apply(&mut self, event: StoredEvent, ctx: &RoomContext<'_>) -> DirtySet {
        let mut dirty = DirtySet::new();
        let Ok(json) = serde_json::from_str::<Value>(event.raw.json().get()) else {
            return dirty;
        };
        let Some(header) = Header::parse(&json) else {
            return dirty;
        };
        let event_id = header.event_id.clone();
        self.record(header, event, ctx, &mut dirty);
        self.apply_bundled(&event_id, &json, ctx, &mut dirty);
        self.follow_calls(&mut dirty);
        dirty
    }

    /// Takes what the events of `dirty` now say of calls, and marks the
    /// calls that read differently for it.
    fn follow_calls(&mut self, dirty: &mut DirtySet) {
        for id in dirty.iter() {
            let ItemId::Event(event_id) = id else {
                continue;
            };
            let fact = self
                .events
                .get(event_id)
                .filter(|entry| is_call_type(&entry.header.event_type))
                .filter(|entry| {
                    !entry.header.is_stripped && !self.redactions.contains_key(event_id)
                })
                .and_then(|entry| CallFact::parse(&entry.raw.deserialize_as_unchecked().ok()?));
            self.calls.set(event_id, fact);
        }
        dirty.extend(self.calls.settle().into_iter().map(ItemId::Event));
    }

    /// How many events of calls were taken so far.
    #[cfg(test)]
    pub(crate) fn call_events_taken(&self) -> usize {
        self.calls.taken
    }

    fn record(
        &mut self,
        header: Header,
        event: StoredEvent,
        ctx: &RoomContext<'_>,
        dirty: &mut DirtySet,
    ) {
        let event_id = header.event_id.clone();
        let key = header.key();
        if let Some(relation) = &header.relation {
            self.relations
                .entry(relation.target.clone())
                .or_default()
                .insert(key.clone());
            dirty.insert(ItemId::Event(relation.target.clone()));
        }
        if header.event_type == REDACTION_TYPE
            && let Some(target) = &header.redacts
        {
            self.note_redaction(target.clone(), key, dirty);
        }
        let transaction_id = header
            .transaction_id
            .clone()
            .or_else(|| self.echo_transactions.get(&event_id).cloned());
        if let Some(transaction_id) = &header.transaction_id {
            self.link_echo(transaction_id.clone(), &event_id);
        }
        let incoming = Entry::new(header, event.raw, event.encryption);
        match self.events.get_mut(&event_id) {
            Some(known) => {
                // A stripped copy has lost what it pointed at, which still
                // says what the event was.
                let relation = known
                    .header
                    .relation
                    .clone()
                    .or_else(|| incoming.header.relation.clone());
                let redacts = known
                    .header
                    .redacts
                    .clone()
                    .or_else(|| incoming.header.redacts.clone());
                if incoming.rank() > known.rank() {
                    *known = incoming;
                }
                known.header.relation = relation;
                known.header.redacts = redacts;
            }
            None => {
                self.events.insert(event_id.clone(), incoming);
            }
        }
        if let Some(transaction_id) = transaction_id {
            self.settle_echo(transaction_id, &event_id, dirty);
        }
        self.mark_with_dependents(&ItemId::Event(event_id.clone()), dirty);
        let poll_id = self.note_poll_end(&event_id).unwrap_or(event_id);
        self.settle_ends_of(&poll_id, ctx, dirty);
    }

    fn note_redaction(&mut self, target: OwnedEventId, key: EventKey, dirty: &mut DirtySet) {
        self.mark_with_dependents(&ItemId::Event(target.clone()), dirty);
        self.redactions.entry(target).or_default().insert(key);
    }

    /// Marks `id` and every item that reads what it says: what it relates
    /// to, and what it redacts along with what that relates to.
    fn mark_with_dependents(&self, id: &ItemId, dirty: &mut DirtySet) {
        dirty.insert(id.clone());
        let ItemId::Event(event_id) = id else {
            return;
        };
        let Some(header) = self.events.get(event_id).map(|entry| &entry.header) else {
            return;
        };
        if let Some(relation) = &header.relation {
            dirty.insert(ItemId::Event(relation.target.clone()));
        }
        if let Some(redacted) = header
            .redacts
            .as_ref()
            .filter(|_| header.event_type == REDACTION_TYPE)
        {
            dirty.insert(ItemId::Event(redacted.clone()));
            if let Some(relation) = self
                .events
                .get(redacted)
                .and_then(|entry| entry.header.relation.as_ref())
            {
                dirty.insert(ItemId::Event(relation.target.clone()));
            }
        }
    }

    /// Homeservers bundle an event's latest edit, which may be all that is
    /// known of it when history is loaded, and put the redaction into the
    /// event it stripped, whose target it does not always name. Both are
    /// events like any other from here on. Only the outer event is searched,
    /// so nesting them gets a sender nothing.
    fn apply_bundled(
        &mut self,
        event_id: &EventId,
        json: &Value,
        ctx: &RoomContext<'_>,
        dirty: &mut DirtySet,
    ) {
        let unsigned = json.get("unsigned");
        let bundled_edit = unsigned.and_then(|unsigned| unsigned.get("m.relations")?.get(REPLACE));
        if let Some((header, stored)) = bundled_edit.and_then(bundled_event) {
            self.record(header, stored, ctx, dirty);
        }
        let redacted_because = unsigned.and_then(|unsigned| unsigned.get("redacted_because"));
        if let Some((header, stored)) = redacted_because.and_then(bundled_event) {
            let key = header.key();
            self.record(header, stored, ctx, dirty);
            self.note_redaction(event_id.to_owned(), key, dirty);
        }
    }

    /// Queues `event_id` for a verdict if it is an end that has none yet.
    /// Returns the poll it ends.
    fn note_poll_end(&mut self, event_id: &EventId) -> Option<OwnedEventId> {
        let header = &self.events.get(event_id)?.header;
        if !is_poll_end(header) {
            return None;
        }
        let poll_id = header.relation.as_ref()?.target.clone();
        if !self.end_verdicts.contains_key(event_id) {
            self.pending_ends
                .entry(poll_id.clone())
                .or_default()
                .insert(event_id.to_owned());
        }
        Some(poll_id)
    }

    /// Judges every end still waiting for a verdict, for when the room's
    /// power levels become known. The first ones to arrive decide, so calling
    /// this on every change of them is safe, and required for that: reading
    /// an item never judges an end, only what it finds judged.
    pub fn settle_poll_ends(&mut self, ctx: &RoomContext<'_>) -> DirtySet {
        let mut dirty = DirtySet::new();
        let polls = self.pending_ends.keys().cloned().collect::<Vec<_>>();
        for poll_id in polls {
            self.settle_ends_of(&poll_id, ctx, &mut dirty);
        }
        dirty
    }

    fn settle_ends_of(&mut self, poll_id: &EventId, ctx: &RoomContext<'_>, dirty: &mut DirtySet) {
        let Some(power_levels) = ctx.power_levels else {
            return;
        };
        if !self.pending_ends.contains_key(poll_id) {
            return;
        }
        let Some(creator) = self.events.get(poll_id).map(|poll| &poll.header.sender) else {
            return;
        };
        let creator = creator.clone();
        for end_id in self.pending_ends.remove(poll_id).into_iter().flatten() {
            #[cfg(test)]
            {
                self.ends_judged += 1;
            }
            let accepted = self
                .events
                .get(&end_id)
                .is_some_and(|end| may_end_poll(&end.header.sender, &creator, Some(power_levels)));
            self.end_verdicts.insert(end_id, accepted);
        }
        dirty.insert(ItemId::Event(poll_id.to_owned()));
    }

    /// Adds or updates a row of the send queue. A row whose event is back
    /// already changes nothing.
    pub fn set_local_event(&mut self, event: LocalEvent) -> DirtySet {
        if self.is_settled(&event.transaction_id) {
            return DirtySet::new();
        }
        let sent_as = match &event.send_state {
            LocalSendState::Sent(event_id) => Some(event_id.clone()),
            _ => None,
        };
        if let Some(event_id) = sent_as.as_ref().filter(|id| self.events.contains_key(*id)) {
            return self.mark_sent(event.transaction_id, event_id.clone());
        }
        let id = ItemId::Local(event.transaction_id.clone());
        let raw = local_event_json(&event);
        let entry = Raw::new(&raw).ok().and_then(|stored| {
            Some(Entry::new(
                Header::parse(&raw)?,
                stored.cast_unchecked(),
                Encryption::Plain,
            ))
        });
        let Some(entry) = entry else {
            return DirtySet::new();
        };
        self.local_events.insert(
            event.transaction_id.clone(),
            LocalEntry {
                entry,
                send_state: event.send_state,
            },
        );
        if let Some(event_id) = sent_as {
            self.link_echo(event.transaction_id, &event_id);
        }
        DirtySet::from([id])
    }

    /// The send of `transaction_id` came back as `event_id`, before or after
    /// the event itself. From here on any copy of the event replaces what
    /// the send queue shows, whether it carries the transaction id or not.
    pub fn mark_sent(
        &mut self,
        transaction_id: OwnedTransactionId,
        event_id: OwnedEventId,
    ) -> DirtySet {
        let mut dirty = DirtySet::new();
        self.link_echo(transaction_id.clone(), &event_id);
        if self.events.contains_key(&event_id) {
            self.settle_echo(transaction_id, &event_id, &mut dirty);
        } else if let Some(local) = self.local_events.get_mut(&transaction_id) {
            local.send_state = LocalSendState::Sent(event_id);
            dirty.insert(ItemId::Local(transaction_id));
        }
        dirty
    }

    /// Whether a row of the send queue went out and its event is yet to come.
    pub fn awaits_its_event(&self, transaction_id: &OwnedTransactionId) -> bool {
        self.local_events
            .get(transaction_id)
            .is_some_and(|local| matches!(local.send_state, LocalSendState::Sent(_)))
    }

    /// Drops a row of the send queue, e.g. when its sending was cancelled.
    pub fn remove_local_event(&mut self, transaction_id: &OwnedTransactionId) -> DirtySet {
        let aggregations = self
            .local_aggregations
            .remove(&ItemId::Local(transaction_id.clone()));
        for (aggregation, _) in aggregations.into_iter().flatten() {
            self.failed_aggregations.remove(&aggregation);
        }
        match self.local_events.remove(transaction_id) {
            Some(_) => DirtySet::from([ItemId::Local(transaction_id.clone())]),
            None => DirtySet::new(),
        }
    }

    /// Adds or updates what `transaction_id` does to `target` while it is
    /// being sent. Its event coming back ends it, like
    /// [`Self::remove_local_aggregation`].
    pub fn set_local_aggregation(
        &mut self,
        target: ItemId,
        transaction_id: OwnedTransactionId,
        aggregation: LocalAggregation,
    ) -> DirtySet {
        if self.is_settled(&transaction_id) {
            return DirtySet::new();
        }
        let target = self.current_id(target);
        let aggregations = self.local_aggregations.entry(target.clone()).or_default();
        // The send queue reports a row again whenever its state changes, and
        // where a row stands among the others is the order it was queued in.
        match aggregations
            .iter_mut()
            .find(|(known, _)| *known == transaction_id)
        {
            Some((_, known)) => *known = aggregation,
            None => aggregations.push((transaction_id, aggregation)),
        }
        let mut dirty = DirtySet::new();
        self.mark_with_dependents(&target, &mut dirty);
        dirty
    }

    /// Tells how far the send of the local aggregation `transaction_id` has
    /// come: a failed one shows on its target.
    pub fn mark_local_aggregation(
        &mut self,
        transaction_id: &OwnedTransactionId,
        state: &LocalSendState,
    ) -> DirtySet {
        if self.is_settled(transaction_id) {
            return DirtySet::new();
        }
        let changed = match state {
            LocalSendState::Failed(failure) => {
                let before = self
                    .failed_aggregations
                    .insert(transaction_id.clone(), failure.clone());
                before.as_ref() != Some(failure)
            }
            LocalSendState::Queued | LocalSendState::Sent(_) => {
                self.failed_aggregations.remove(transaction_id).is_some()
            }
        };
        let mut dirty = DirtySet::new();
        if !changed {
            return dirty;
        }
        let targets: Vec<_> = self
            .local_aggregations
            .iter()
            .filter(|(_, aggregations)| {
                aggregations
                    .iter()
                    .any(|(known, _)| known == transaction_id)
            })
            .map(|(target, _)| target.clone())
            .collect();
        for target in &targets {
            self.mark_with_dependents(target, &mut dirty);
        }
        dirty
    }

    pub fn remove_local_aggregation(&mut self, transaction_id: &OwnedTransactionId) -> DirtySet {
        self.failed_aggregations.remove(transaction_id);
        let mut targets = Vec::new();
        self.local_aggregations.retain(|target, aggregations| {
            let before = aggregations.len();
            aggregations.retain(|(known, _)| known != transaction_id);
            if aggregations.len() != before {
                targets.push(target.clone());
            }
            !aggregations.is_empty()
        });
        let mut dirty = DirtySet::new();
        for target in &targets {
            self.mark_with_dependents(target, &mut dirty);
        }
        dirty
    }

    /// The event that took over from the send queue's `transaction_id`. A
    /// view that doesn't hold it yet has only the row to show it by.
    pub fn settled_as(&self, transaction_id: &OwnedTransactionId) -> Option<&OwnedEventId> {
        self.echoes
            .get(transaction_id)
            .filter(|event_id| self.events.contains_key(*event_id))
    }

    /// Whether the event of `transaction_id` took over from the send queue.
    fn is_settled(&self, transaction_id: &OwnedTransactionId) -> bool {
        self.settled_as(transaction_id).is_some()
    }

    /// An aggregation sent against a local echo follows it to its event,
    /// once there is one to show it.
    fn current_id(&self, id: ItemId) -> ItemId {
        let event_id = match &id {
            ItemId::Local(transaction_id) if self.is_settled(transaction_id) => {
                self.echoes.get(transaction_id)
            }
            _ => None,
        };
        event_id.map_or(id.clone(), |event_id| ItemId::Event(event_id.clone()))
    }

    /// Must run before the event is stored: an event that is new, or takes
    /// over a row, goes by the transaction id from here on, while one shown
    /// already keeps the id it has.
    ///
    /// A transaction id names one item. A server that lost track of a send
    /// makes a second event of it, which then goes by its own id.
    fn link_echo(&mut self, transaction_id: OwnedTransactionId, event_id: &EventId) {
        if let Some(linked) = self.echoes.get(&transaction_id).cloned()
            && linked != event_id
        {
            if self.events.contains_key(&linked) {
                return;
            }
            self.echo_transactions.remove(&linked);
        }
        if self.local_events.contains_key(&transaction_id) || !self.events.contains_key(event_id) {
            self.echo_transactions
                .entry(event_id.to_owned())
                .or_insert_with(|| transaction_id.clone());
        }
        self.echoes.insert(transaction_id, event_id.to_owned());
    }

    fn settle_echo(
        &mut self,
        transaction_id: OwnedTransactionId,
        event_id: &EventId,
        dirty: &mut DirtySet,
    ) {
        dirty.extend(self.remove_local_aggregation(&transaction_id));
        let local = ItemId::Local(transaction_id.clone());
        if self.local_events.remove(&transaction_id).is_some() {
            dirty.insert(local.clone());
        }
        let event = ItemId::Event(event_id.to_owned());
        if let Some(aggregations) = self.local_aggregations.remove(&local) {
            self.local_aggregations
                .entry(event.clone())
                .or_default()
                .extend(aggregations);
        }
        self.mark_with_dependents(&event, dirty);
    }

    /// Who sent an event, and when.
    pub fn sender_of(&self, event_id: &EventId) -> Option<(&UserId, MilliSecondsSinceUnixEpoch)> {
        let header = &self.events.get(event_id)?.header;
        Some((&header.sender, header.timestamp))
    }

    /// Every item that may be shown, in no particular order. A change of
    /// what [`RoomContext`] holds, like new push rules, touches all of them.
    pub fn item_ids(&self) -> impl Iterator<Item = ItemId> + '_ {
        let events = self.events.keys().cloned().map(ItemId::Event);
        let local = self.local_events.keys().cloned().map(ItemId::Local);
        events.chain(local)
    }

    /// The item as it reads now, or `None` when it shows nothing of its own.
    pub fn item(&self, id: &ItemId, ctx: &RoomContext<'_>) -> Option<ItemModel> {
        let (entry, send_state) = match id {
            ItemId::Event(event_id) => (self.events.get(event_id)?, None),
            ItemId::Local(transaction_id) => {
                let local = self.local_events.get(transaction_id)?;
                (&local.entry, Some(local.send_state.clone()))
            }
        };
        let verdict = self.verdict(id, entry, ctx);
        if verdict.sender_ignored {
            return None;
        }
        let resolved = self.resolve(id, entry, &verdict, ctx)?;
        let is_highlighted = entry.header.sender != ctx.own_user_id
            && !matches!(
                resolved.content,
                ItemContent::Redacted(_) | ItemContent::Call(_)
            )
            && self.is_highlighted(entry, resolved.latest_edit.as_ref(), ctx);
        let reactions = match resolved.content {
            ItemContent::Redacted(_) | ItemContent::RoomEvent(_) | ItemContent::Call(_) => {
                Vec::new()
            }
            _ => self.reactions(id, ctx),
        };
        let event_id = match (id, &send_state) {
            (ItemId::Event(event_id), _) => Some(event_id.clone()),
            (ItemId::Local(_), Some(LocalSendState::Sent(event_id))) => Some(event_id.clone()),
            (ItemId::Local(_), _) => None,
        };
        let display_id = match id {
            ItemId::Event(event_id) => self
                .echo_transactions
                .get(event_id)
                .map_or_else(|| event_id.to_string(), ToString::to_string),
            ItemId::Local(transaction_id) => transaction_id.to_string(),
        };
        Some(ItemModel {
            id: id.clone(),
            display_id,
            event_id,
            sender: entry.header.sender.clone(),
            timestamp: entry.header.timestamp,
            reply_to: resolved.reply_to,
            content: resolved.content,
            document: resolved.documents.document,
            emote_document: resolved.documents.emote,
            original: entry.raw.clone(),
            latest_edit: resolved.latest_edit,
            is_edited: resolved.is_edited,
            reactions,
            is_highlighted,
            send_state: send_state.filter(|state| !matches!(state, LocalSendState::Sent(_))),
            failed_change: self.failed_change(id),
        })
    }

    /// What the event reads as, by the judgement the room list and the
    /// unread counts go by. A view only holds the events of its own thread,
    /// so none is out of sight for being in one.
    fn verdict(&self, id: &ItemId, entry: &Entry, ctx: &RoomContext<'_>) -> Verdict {
        let header = &entry.header;
        let relation = header.relation.as_ref();
        judge(EventFacts {
            kind: TypeKind::of_name(&header.event_type),
            undecrypted: header.event_type == ENCRYPTED_TYPE,
            relation: relation.map(|relation| RelationKind::of_name(&relation.rel_type)),
            // A redaction that does its work shows nothing, one stripped of
            // its target is like any other stripped event.
            redacts: header.event_type == REDACTION_TYPE
                && (header.redacts.is_some() || !header.is_stripped),
            redacted: self.is_redacted(id, entry),
            in_thread: false,
            // As servers filter it: state goes on showing what became of the
            // room.
            sender_ignored: !header.is_state && ctx.is_ignored(&header.sender),
        })
    }

    fn resolve(
        &self,
        id: &ItemId,
        entry: &Entry,
        verdict: &Verdict,
        ctx: &RoomContext<'_>,
    ) -> Option<Resolved> {
        let header = &entry.header;
        if verdict.role == Role::Reaction && !verdict.undecrypted {
            return None;
        }
        if let ItemId::Event(event_id) = id
            && self.calls.knows(event_id)
        {
            return self.call_item(event_id, ctx);
        }
        // An edit still encrypted is not known to be one; it says so itself
        // once decrypted.
        if verdict.role == Role::Redaction || verdict.is_read_aggregation() {
            return None;
        }
        let is_redacted = verdict.redacted;
        if header.is_state {
            let AnySyncTimelineEvent::State(state) = entry.read()? else {
                return None;
            };
            let draft = if is_redacted {
                redacted_state_event(state)
            } else {
                sync_state_event(state)
            };
            return Some(Resolved::new(ItemContent::RoomEvent(draft?)));
        }
        if is_redacted {
            return (DELETABLE_TYPES.contains(&header.event_type.as_str())
                || entry.is_stripped_unknown())
            .then(|| Resolved::new(ItemContent::Redacted(self.redaction(id, ctx))));
        }
        if header.event_type == ENCRYPTED_TYPE {
            return Some(Resolved {
                reply_to: entry.header.reply_to.clone(),
                ..Resolved::new(ItemContent::UnableToDecrypt)
            });
        }
        let AnySyncTimelineEvent::MessageLike(event) = entry.read()? else {
            return None;
        };
        match event {
            AnySyncMessageLikeEvent::RoomMessage(SyncMessageLikeEvent::Original(message)) => {
                self.resolve_message(id, entry, &message.content.msgtype, ctx)
            }
            AnySyncMessageLikeEvent::Sticker(SyncMessageLikeEvent::Original(sticker)) => {
                Some(Resolved {
                    reply_to: entry.header.reply_to.clone(),
                    ..Resolved::new(ItemContent::Sticker(Box::new(sticker.content.clone())))
                })
            }
            AnySyncMessageLikeEvent::UnstablePollStart(SyncMessageLikeEvent::Original(start)) => {
                let UnstablePollStartEventContent::New(poll) = &start.content else {
                    return None;
                };
                let relations = self.poll_relations(id, entry, ctx);
                let resolved = resolve_poll(&poll.poll_start, &relations);
                Some(Resolved {
                    is_edited: resolved.content.is_edited,
                    reply_to: entry.header.reply_to.clone(),
                    ..Resolved::new(ItemContent::Poll(Box::new(resolved)))
                })
            }
            _ => None,
        }
    }

    /// The call `event_id` starts, `None` for the other events of calls.
    fn call_item(&self, event_id: &EventId, ctx: &RoomContext<'_>) -> Option<Resolved> {
        let session = self.calls.started_by(event_id)?;
        let outcome = session.outcome(ctx.own_user_id, ctx.power_levels, ctx.is_direct);
        Some(Resolved::new(ItemContent::Call(Box::new(CallItem {
            session: session.clone(),
            outcome,
        }))))
    }

    fn resolve_message(
        &self,
        id: &ItemId,
        entry: &Entry,
        original: &MessageType,
        ctx: &RoomContext<'_>,
    ) -> Option<Resolved> {
        if matches!(original, MessageType::VerificationRequest(_))
            || hides_msgtype(original, ctx.hide_unknown_msgtypes)
        {
            return None;
        }
        let reply_to = entry.header.reply_to.clone();
        let local_edit = self
            .local(id)
            .rev()
            .find_map(|aggregation| match aggregation {
                LocalAggregation::Edit { new_content, .. } => serde_json::from_value::<
                    RoomMessageEventContentWithoutRelation,
                >(new_content.clone())
                .ok(),
                _ => None,
            });
        let edit = self
            .valid_edits(entry)
            .find_map(|edit| Some((new_message_content(edit)?, edit.raw.clone())));
        let (replaced, latest_edit) = match (local_edit, edit) {
            (Some(local), edit) => (Some(local), edit.map(|(_, raw)| raw)),
            (None, Some((content, raw))) => (Some(content), Some(raw)),
            (None, None) => (None, None),
        };
        let is_edited = replaced.is_some();
        let (mut msgtype, fallback) = match replaced {
            Some(content) => (content.msgtype, RemoveReplyFallback::No),
            None if reply_to.is_some() => (original.clone(), RemoveReplyFallback::Yes),
            None => (original.clone(), RemoveReplyFallback::No),
        };
        let documents = sanitize_msgtype(&mut msgtype, fallback);
        Some(Resolved {
            latest_edit,
            is_edited,
            reply_to,
            documents,
            ..Resolved::new(ItemContent::Message(Box::new(msgtype)))
        })
    }

    fn related(&self, target: &EventId) -> impl DoubleEndedIterator<Item = &Entry> {
        self.relations
            .get(target)
            .into_iter()
            .flatten()
            .filter_map(|(_, event_id)| self.events.get(event_id))
    }

    fn failed_change(&self, id: &ItemId) -> Option<FailedChange> {
        let aggregations = self.local_aggregations.get(id)?;
        aggregations.iter().find_map(|(transaction_id, _)| {
            let failure = self.failed_aggregations.get(transaction_id)?;
            Some(FailedChange {
                transaction_id: transaction_id.clone(),
                failure: failure.clone(),
            })
        })
    }

    fn local(&self, id: &ItemId) -> impl DoubleEndedIterator<Item = &LocalAggregation> {
        self.local_aggregations
            .get(id)
            .into_iter()
            .flatten()
            .map(|(_, aggregation)| aggregation)
    }

    /// The edits of `original` that count, the latest first.
    fn valid_edits<'a>(&'a self, original: &'a Entry) -> impl Iterator<Item = &'a Entry> {
        let candidates = self
            .related(&original.header.event_id)
            .filter(|edit| edit.header.relates_as(REPLACE).is_some())
            .filter(|edit| !self.is_event_redacted(edit));
        valid_edits_latest_first(original.edit_event(), candidates, |edit: &Entry| {
            EditCandidate {
                event: edit.edit_event(),
                ts: edit.header.timestamp,
                event_id: &edit.header.event_id,
            }
        })
    }

    fn is_event_redacted(&self, entry: &Entry) -> bool {
        entry.header.is_stripped
            || self.redactions.contains_key(&entry.header.event_id)
            || self
                .local(&ItemId::Event(entry.header.event_id.clone()))
                .any(|aggregation| *aggregation == LocalAggregation::Redaction)
    }

    fn is_redacted(&self, id: &ItemId, entry: &Entry) -> bool {
        match id {
            ItemId::Event(_) => self.is_event_redacted(entry),
            ItemId::Local(_) => false,
        }
    }

    /// The earliest redaction is the one that did it. A pending one of this
    /// client has no event yet, but its sender is known.
    fn redaction(&self, id: &ItemId, ctx: &RoomContext<'_>) -> Option<Redaction> {
        let ItemId::Event(event_id) = id else {
            return None;
        };
        self.redactions
            .get(event_id)
            .into_iter()
            .flatten()
            .filter_map(|(_, redaction_id)| self.events.get(redaction_id))
            .find_map(|redaction| {
                let json = serde_json::from_str(redaction.raw.json().get()).ok()?;
                redaction_from_event_json(&json)
            })
            .or_else(|| {
                self.local(id)
                    .any(|aggregation| *aggregation == LocalAggregation::Redaction)
                    .then(|| Redaction {
                        redacted_by: ctx.own_user_id.to_owned(),
                        reason: None,
                    })
            })
    }

    fn is_highlighted(
        &self,
        entry: &Entry,
        latest_edit: Option<&Raw<AnySyncTimelineEvent>>,
        ctx: &RoomContext<'_>,
    ) -> bool {
        ctx.push.is_some_and(|push| {
            current_event(&entry.raw, latest_edit).is_some_and(|event| push.highlights(&event))
        })
    }

    fn reactions(&self, id: &ItemId, ctx: &RoomContext<'_>) -> Vec<ReactionGroup> {
        let mut by_key: BTreeMap<&str, ReactionsOfKey> = BTreeMap::new();
        if let ItemId::Event(event_id) = id {
            for entry in self.related(event_id) {
                let Some(key) = reaction_key(entry) else {
                    continue;
                };
                if self.is_event_redacted(entry) || ctx.is_ignored(&entry.header.sender) {
                    continue;
                }
                let reaction = Reaction {
                    order: (entry.header.timestamp, Some(&entry.header.event_id)),
                    shortcode: shortcode_of(entry, key),
                };
                by_key
                    .entry(key)
                    .or_insert_with(|| ReactionsOfKey::starting_at(reaction.order))
                    .add(&entry.header.sender, reaction);
            }
        }
        for aggregation in self.local(id) {
            if let LocalAggregation::Reaction {
                key,
                shortcode,
                timestamp,
            } = aggregation
            {
                let reaction = Reaction {
                    order: (*timestamp, None),
                    shortcode: shortcode.clone().filter(|_| is_image_reaction_key(key)),
                };
                by_key
                    .entry(key)
                    .or_insert_with(|| ReactionsOfKey::starting_at(reaction.order))
                    .add(ctx.own_user_id, reaction);
            }
        }
        let mut groups = by_key
            .into_iter()
            .map(|(key, of_key)| {
                let mut reactions = of_key.by_sender.into_iter().collect::<Vec<_>>();
                reactions.sort_by(|(_, a), (_, b)| a.order.cmp(&b.order));
                let group = ReactionGroup {
                    key: key.to_owned(),
                    shortcode: reactions
                        .iter()
                        .find_map(|(_, reaction)| reaction.shortcode.clone()),
                    senders: reactions
                        .iter()
                        .map(|(user_id, reaction)| ReactionSender {
                            user_id: (*user_id).to_owned(),
                            timestamp: reaction.order.0,
                        })
                        .collect(),
                };
                (of_key.first, group)
            })
            .collect::<Vec<_>>();
        groups.sort_by_key(|(first_at, _)| *first_at);
        groups.into_iter().map(|(_, group)| group).collect()
    }

    fn poll_relations(&self, id: &ItemId, poll: &Entry, ctx: &RoomContext<'_>) -> PollRelations {
        let mut relations = PollRelations::default();
        let related = match id {
            ItemId::Event(event_id) => Some(event_id),
            ItemId::Local(_) => None,
        };
        for entry in related
            .into_iter()
            .flat_map(|event_id| self.related(event_id))
        {
            if self.is_event_redacted(entry) {
                continue;
            }
            let Some(AnySyncTimelineEvent::MessageLike(event)) = entry.read() else {
                continue;
            };
            match event {
                AnySyncMessageLikeEvent::UnstablePollStart(SyncMessageLikeEvent::Original(
                    edit,
                )) => {
                    if let UnstablePollStartEventContent::Replacement(replacement) = &edit.content
                        && check_replacement(poll.edit_event(), entry.edit_event()).is_ok()
                    {
                        relations.edits.push(PollEdit {
                            timestamp: edit.origin_server_ts,
                            poll: replacement.relates_to.new_content.poll_start.clone(),
                        });
                    }
                }
                AnySyncMessageLikeEvent::UnstablePollResponse(SyncMessageLikeEvent::Original(
                    response,
                )) if !ctx.is_ignored(&response.sender) => relations.responses.push(PollResponse {
                    sender: response.sender.clone(),
                    timestamp: response.origin_server_ts,
                    answers: response.content.poll_response.answers.clone(),
                }),
                AnySyncMessageLikeEvent::UnstablePollEnd(SyncMessageLikeEvent::Original(end)) => {
                    let accepted = self
                        .end_verdicts
                        .get(&end.event_id)
                        .copied()
                        .unwrap_or_else(|| may_end_poll(&end.sender, &poll.header.sender, None));
                    if accepted {
                        relations.end_times.push(end.origin_server_ts);
                    }
                }
                _ => {}
            }
        }
        for (transaction_id, aggregation) in self.local_aggregations.get(id).into_iter().flatten() {
            // A vote or end the send queue holds back may never be sent:
            // until the user retries it, it only shows as failed.
            let is_held_back = self.failed_aggregations.contains_key(transaction_id);
            match aggregation {
                LocalAggregation::PollResponse { .. } | LocalAggregation::PollEnd
                    if is_held_back => {}
                LocalAggregation::PollResponse { answers, timestamp } => {
                    relations.own_vote_pending = Some(PollResponse {
                        sender: ctx.own_user_id.to_owned(),
                        timestamp: *timestamp,
                        answers: answers.clone(),
                    });
                }
                LocalAggregation::PollEnd => relations.own_end_pending = true,
                LocalAggregation::Edit {
                    new_content,
                    timestamp,
                } => {
                    if let Some(poll) = local_poll_edit(new_content) {
                        relations.edits.push(PollEdit {
                            timestamp: *timestamp,
                            poll,
                        });
                    }
                }
                LocalAggregation::Reaction { .. } | LocalAggregation::Redaction => {}
            }
        }
        relations
    }
}

/// What [`Aggregator::resolve`] concludes from the event and its edits.
struct Resolved {
    content: ItemContent,
    latest_edit: Option<Raw<AnySyncTimelineEvent>>,
    is_edited: bool,
    reply_to: Option<String>,
    documents: ShownDocuments,
}

impl Resolved {
    fn new(content: ItemContent) -> Self {
        Self {
            content,
            latest_edit: None,
            is_edited: false,
            reply_to: None,
            documents: ShownDocuments::default(),
        }
    }
}

/// Local reactions have no event id yet.
type ReactionOrder<'a> = (MilliSecondsSinceUnixEpoch, Option<&'a OwnedEventId>);

struct Reaction<'a> {
    order: ReactionOrder<'a>,
    shortcode: Option<String>,
}

/// One key's reactions. A sender only counts once, with their latest, but the
/// key holds its place from the earliest of all, so that reacting again does
/// not move the group.
struct ReactionsOfKey<'a> {
    first: ReactionOrder<'a>,
    by_sender: BTreeMap<&'a UserId, Reaction<'a>>,
}

impl<'a> ReactionsOfKey<'a> {
    fn starting_at(first: ReactionOrder<'a>) -> Self {
        Self {
            first,
            by_sender: BTreeMap::new(),
        }
    }

    fn add(&mut self, sender: &'a UserId, reaction: Reaction<'a>) {
        self.first = self.first.min(reaction.order);
        self.by_sender.insert(sender, reaction);
    }
}

fn is_poll_end(header: &Header) -> bool {
    header.event_type == "org.matrix.msc3381.poll.end"
}

fn reaction_key(entry: &Entry) -> Option<&str> {
    if entry.header.event_type != REACTION_TYPE {
        return None;
    }
    entry
        .header
        .relation
        .as_ref()
        .filter(|relation| relation.rel_type == ANNOTATION)?
        .key
        .as_deref()
}

fn shortcode_of(entry: &Entry, key: &str) -> Option<String> {
    if !is_image_reaction_key(key) {
        return None;
    }
    let content = entry.raw.get_field::<Value>("content").ok().flatten()?;
    shortcode_from_reaction_content(&content)
}

fn new_message_content(edit: &Entry) -> Option<RoomMessageEventContentWithoutRelation> {
    let Some(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(event),
    ))) = edit.read()
    else {
        return None;
    };
    match &event.content.relates_to {
        Some(Relation::Replacement(replacement)) => Some(replacement.new_content.clone()),
        _ => None,
    }
}

fn local_poll_edit(new_content: &Value) -> Option<UnstablePollStartContentBlock> {
    serde_json::from_value(new_content.get(POLL_START_TYPE)?.clone()).ok()
}

/// A bundled event as if it had come on its own. One that is still encrypted
/// is only known by its relation until the caller applies it decrypted, and
/// a clear one counts as plain, so it cannot pass for an edit of an encrypted
/// message.
fn bundled_event(json: &Value) -> Option<(Header, StoredEvent)> {
    let header = Header::parse(json)?;
    let encryption = if header.event_type == ENCRYPTED_TYPE {
        Encryption::Undecryptable
    } else {
        Encryption::Plain
    };
    let raw = Raw::new(json).ok()?.cast_unchecked();
    Some((header, StoredEvent { raw, encryption }))
}

/// A local echo reads like the event it will become. The id is only there
/// for the event to parse: nothing relates to it, and the item carries no
/// event id.
fn local_event_json(event: &LocalEvent) -> Value {
    json!({
        "type": event.event_type,
        "event_id": format!("$local.{}", event.transaction_id),
        "sender": event.sender,
        "origin_server_ts": event.timestamp,
        "content": event.content,
    })
}
