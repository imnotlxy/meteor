//! All that is open of one room: the [`Aggregator`] every view of the room
//! shares, and the views. Everything here runs inside one read transaction of
//! the store, so what a change touches is read, judged and published as of one
//! moment, and only what it touches: a [`DirtySet`] in, a few snapshot items
//! out.

use super::{
    Sink,
    pagination::{Older, OlderEnd, read_older, window_after},
    target::TimelineTarget,
    threads::{Counting, Standing},
    view::View,
};
use crate::accounts::{AccountEvent, TimelineChanged};
use crate::rooms::{
    account::AccountView,
    event_log::{effective_raw, is_undecrypted},
    row::active_members,
    state,
    unread::UnreadState,
};
use crate::send::{LocalEcho, SendUpdate, apply_to_aggregator};
use matrix_sdk_common::deserialized_responses::{EncryptionInfo, ShieldState, ShieldStateCode};
use matrix_sdk_crypto::types::events::room::encrypted::EncryptedEvent;
use meteor_dto::{
    ChatMessageData, ChatReadReceiptData, ChatReplyDetailsData, ChatThreadSummaryData,
    MessageShield, PinnedMessageData, PinnedMessagesData, ShieldCode, ShieldColour,
    ThreadEventPreviewData,
};
use meteor_rules::highlights::PushEvaluator;
use meteor_store::{ReadTx, ReceiptRow, StoreError, StoredEvent, ThreadCountRow};
use meteor_timeline::{
    aggregator::{Aggregator, RoomContext},
    event::{Encryption, StoredEvent as TimelineEvent},
    item::{DirtySet, ItemContent, ItemId, ItemModel, LocalSendState},
    project::{
        ItemDetails, Profile, Profiles, ProjectionContext, RoomMessagePermissions, project,
        thread_event_preview,
    },
    receipts::{ReceiptPosition, Receipts},
    snapshot::RepeatedId,
};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedTransactionId,
    OwnedUserId, RoomId, UInt, UserId,
    events::{
        StateEventType,
        receipt::ReceiptThread,
        relation::RelationType,
        room::{pinned_events::RoomPinnedEventsEventContent, power_levels::RoomPowerLevels},
    },
    push::{AnyPushRuleRef, PushCondition, PushConditionRoomCtx, Ruleset},
    serde::Raw,
};
use std::{
    cell::RefCell,
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    ops::RangeBounds,
    sync::Arc,
};

/// As many events as a timeline opens with, read from the store.
pub(super) const INITIAL_EVENTS: usize = 128;

/// What a reply's quoted message has come to, for one that isn't stored.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum ReplyFetch {
    Pending,
    Failed,
}

/// What judging and showing events takes of the room's state and the account.
#[derive(Default)]
pub(super) struct Facts {
    power_levels: Option<RoomPowerLevels>,
    push: Option<PushEvaluator>,
    pub(super) permissions: Option<RoomMessagePermissions>,
    pub(super) pinned: Vec<OwnedEventId>,
    pinned_ids: HashSet<String>,
    pub(super) is_encrypted: bool,
    hide_unknown_msgtypes: bool,
    is_direct: bool,
    ignored: BTreeSet<OwnedUserId>,
    fully_read: Option<OwnedEventId>,
    has_unread: bool,
    pub(super) send_queue_paused: bool,
}

/// A change of these takes projecting every item again, but for
/// `member_count`, which only the push rules read: see
/// [`tells_member_counts_apart`].
#[derive(Clone, PartialEq)]
struct ReadFacts {
    /// Without the room there are no power levels at all, and none of what
    /// follows from them.
    is_known: bool,
    power_levels: Option<String>,
    /// The room's version and creators decide what its power levels mean.
    create: Option<String>,
    push_rules: Arc<str>,
    own_name: String,
    member_count: u64,
    pinned: Vec<OwnedEventId>,
    is_encrypted: bool,
    hide_unknown_msgtypes: bool,
    is_direct: bool,
    ignored: BTreeSet<OwnedUserId>,
}

impl ReadFacts {
    /// Whether the power levels in effect are those of `other`:
    /// [`state::power_levels`] reads nothing else.
    fn gives_the_power_of(&self, other: &Self) -> bool {
        self.is_known == other.is_known
            && self.power_levels == other.power_levels
            && self.create == other.create
    }
}

impl Facts {
    fn context<'a>(&'a self, own_user_id: &'a UserId) -> RoomContext<'a> {
        RoomContext {
            own_user_id,
            power_levels: self.power_levels.as_ref(),
            push: self.push.as_ref(),
            hide_unknown_msgtypes: self.hide_unknown_msgtypes,
            is_direct: self.is_direct,
            ignored: &self.ignored,
        }
    }
}

/// One open timeline.
pub(super) struct Entry {
    pub(super) target: TimelineTarget,
    pub(super) view: View,
    receipts: Receipts,
    placed_receipts: HashMap<OwnedEventId, Vec<ChatReadReceiptData>>,
    /// Known to be as far back as history goes.
    pub(super) reached_start: bool,
}

impl Entry {
    fn new(target: TimelineTarget) -> Self {
        Self {
            target,
            view: View::new(),
            receipts: Receipts::default(),
            placed_receipts: HashMap::new(),
            reached_start: false,
        }
    }

    fn is_live(&self) -> bool {
        self.target.focused.is_none()
    }

    fn is_thread(&self) -> bool {
        self.target.thread_root.is_some()
    }

    fn follows_read_marker(&self) -> bool {
        !self.is_thread()
    }

    /// Takes those of the room's receipts that are for this timeline.
    fn set_receipts(&mut self, of_room: &[ReceiptRow]) {
        let mut receipts = Receipts::default();
        for row in of_room {
            if applies_to(row, self.target.thread_root.as_deref()) {
                receipts.apply(&row.user_id, &row.event_id, row.ts);
            }
        }
        self.receipts = receipts;
        self.view.note_receipts_changed();
    }
}

/// What a commit of the sync loop did to a room, after decrypting.
#[derive(Clone, Debug, Default)]
pub(crate) struct RoomChange {
    /// New to the end of the room, oldest first.
    pub(crate) fresh: Vec<OwnedEventId>,
    /// Events stood elsewhere in the timeline than they do now.
    pub(crate) moved: bool,
    /// Stored events that a copy showed to have been redacted.
    pub(crate) redacted: Vec<OwnedEventId>,
    /// What the redactions among `fresh` take away.
    pub(crate) taken_back: Vec<OwnedEventId>,
    pub(crate) gap_added: bool,
    pub(crate) receipts: bool,
    /// Room state or room account data arrived.
    pub(crate) facts: bool,
    /// Their names or avatars may read differently now.
    pub(crate) members: BTreeSet<OwnedUserId>,
}

/// A row of the send queue, as far as showing it goes.
struct LocalRow {
    thread_root: Option<OwnedEventId>,
    place_in_line: Option<i64>,
}

/// See the module's introduction.
pub(super) struct RoomCore {
    room_id: OwnedRoomId,
    own_user_id: OwnedUserId,
    aggregator: Aggregator,
    known: HashSet<OwnedEventId>,
    thread_roots: HashMap<OwnedEventId, OwnedEventId>,
    /// What the send queue shows here.
    local_rows: HashMap<OwnedTransactionId, LocalRow>,
    /// Where the rows the user has to retry or discard stand in line: what
    /// stands behind them waits for that.
    failed_in_line: HashMap<OwnedTransactionId, i64>,
    /// The events that decrypted, with what speaks against each. Everything
    /// else of an encrypted room was sent in the clear.
    shields: HashMap<OwnedEventId, Option<MessageShield>>,
    /// Who quotes whom, for a quoted message that changes.
    replies: HashMap<String, BTreeSet<ItemId>>,
    reply_fetches: HashMap<String, ReplyFetch>,
    /// Threads whose count waits for the server to say how far it goes, or
    /// to confirm it.
    bounds_asked: HashSet<OwnedEventId>,
    summaries: HashMap<OwnedEventId, ChatThreadSummaryData>,
    /// The items that showed a member's name or avatar, whatever for: as
    /// their sender, in a quote, in the summary of a thread, as who deleted
    /// them or was in their call. Kept as [`StoredProfiles`] is asked, so
    /// nothing that shows a profile can be missing here.
    shows_profile_of: HashMap<OwnedUserId, BTreeSet<ItemId>>,
    pub(super) facts: Facts,
    read_facts: Option<ReadFacts>,
    /// The facts changed and the views don't show that yet.
    facts_stale: bool,
    read_facts_due: bool,
    #[cfg(test)]
    pub(super) largest_refresh: usize,
    #[cfg(test)]
    pub(super) bounds_sent: Vec<OwnedEventId>,
    /// What each commit taken in cost the store.
    #[cfg(test)]
    pub(super) change_costs: Vec<meteor_store::query_stats::QueryStats>,
    /// After an in-thread `m.fully_read` event: the first event that comes
    /// after it outside of threads. No view of the main timeline holds the
    /// event itself.
    pub(super) thread_anchor_successor: Option<(OwnedEventId, OwnedEventId)>,
    pub(super) views: BTreeMap<String, Entry>,
}

impl RoomCore {
    pub(super) fn new(room_id: OwnedRoomId, own_user_id: OwnedUserId) -> Self {
        Self {
            room_id,
            own_user_id,
            aggregator: Aggregator::default(),
            known: HashSet::new(),
            thread_roots: HashMap::new(),
            local_rows: HashMap::new(),
            failed_in_line: HashMap::new(),
            shields: HashMap::new(),
            replies: HashMap::new(),
            reply_fetches: HashMap::new(),
            bounds_asked: HashSet::new(),
            summaries: HashMap::new(),
            shows_profile_of: HashMap::new(),
            facts: Facts::default(),
            read_facts: None,
            facts_stale: false,
            read_facts_due: false,
            #[cfg(test)]
            largest_refresh: 0,
            #[cfg(test)]
            bounds_sent: Vec::new(),
            #[cfg(test)]
            change_costs: Vec::new(),
            thread_anchor_successor: None,
            views: BTreeMap::new(),
        }
    }

    /// Takes in the event and what aggregates onto it. Returns what that
    /// touched.
    pub(super) fn take_in(
        &mut self,
        tx: &ReadTx<'_>,
        event: &StoredEvent,
    ) -> Result<DirtySet, StoreError> {
        let mut relations = self.relations_of_new(tx, std::slice::from_ref(event))?;
        self.take_in_with(tx, event, &mut relations)
    }

    /// What relates to those of `events` that are new here, to what relates
    /// to them, and so on: all that taking them in reads of relations, in a
    /// statement for each step away from them rather than one for each event.
    fn relations_of_new(
        &self,
        tx: &ReadTx<'_>,
        events: &[StoredEvent],
    ) -> Result<Relations, StoreError> {
        let mut relations = Relations::new();
        let mut asked = Vec::new();
        for event in events {
            let id = &event.event_id;
            if !self.known.contains(id) && !relations.contains_key(id) {
                relations.insert(id.clone(), Vec::new());
                asked.push(id.clone());
            }
        }
        while !asked.is_empty() {
            let found = tx.aggregated_events_of_many(&self.room_id, &asked)?;
            asked.clear();
            for related in found {
                let id = &related.event_id;
                if !self.known.contains(id) && !relations.contains_key(id) {
                    relations.insert(id.clone(), Vec::new());
                    asked.push(id.clone());
                }
                if let Some(target) = related.relates_to.clone() {
                    relations.entry(target).or_default().push(related);
                }
            }
        }
        Ok(relations)
    }

    /// [`Self::take_in`] with what relates to the events new here read ahead
    /// by [`Self::relations_of_new`], which leaves each event's relations in
    /// the order the store gives them one by one.
    fn take_in_with(
        &mut self,
        tx: &ReadTx<'_>,
        event: &StoredEvent,
        relations: &mut Relations,
    ) -> Result<DirtySet, StoreError> {
        let mut dirty = DirtySet::new();
        let mut pending = vec![event.clone()];
        while let Some(event) = pending.pop() {
            if self.known.insert(event.event_id.clone()) {
                let related = match relations.remove(&event.event_id) {
                    Some(related) => related,
                    None => tx.related_events(&self.room_id, &event.event_id, None)?,
                };
                pending.extend(related.into_iter().filter(|related| {
                    aggregates(related) && !self.known.contains(&related.event_id)
                }));
            }
            self.note(&event);
            let timeline_event = timeline_event(&event);
            dirty.extend(
                self.aggregator
                    .apply(timeline_event, &self.facts.context(&self.own_user_id)),
            );
        }
        Ok(dirty)
    }

    fn note(&mut self, event: &StoredEvent) {
        let id = &event.event_id;
        match &event.thread_root {
            Some(root) => self.thread_roots.insert(id.clone(), root.clone()),
            None => self.thread_roots.remove(id),
        };
        if let Some(info) = &event.encryption_info {
            let shield = serde_json::from_slice::<EncryptionInfo>(info)
                .ok()
                .and_then(|info| shield_of(&info));
            self.shields.insert(id.clone(), shield);
        }
    }

    /// Reads the facts again, and returns whether all items are to be
    /// projected again for them. A room that only grew or shrank takes that
    /// just when [`tells_member_counts_apart`]: busy rooms do so all the
    /// time, with all their loaded history to project.
    pub(super) fn read_facts(
        &mut self,
        tx: &ReadTx<'_>,
        hide_unknown: bool,
    ) -> Result<bool, StoreError> {
        let room_id = self.room_id.clone();
        let own_user_id = self.own_user_id.clone();
        let account = AccountView::read(tx, &own_user_id)?;
        let room = tx.room(&room_id)?;
        let power_levels = room
            .is_some()
            .then(|| state::power_levels(tx, &room_id))
            .transpose()?;
        let own_name = tx
            .member(&room_id, &own_user_id)?
            .and_then(|member| member.display_name)
            .unwrap_or_else(|| own_user_id.localpart().to_owned());
        let member_count = room.as_ref().map_or(0, active_members);
        let pinned = state::content::<RoomPinnedEventsEventContent>(
            tx,
            &room_id,
            &StateEventType::RoomPinnedEvents,
            "",
        )?
        .map(|content| content.pinned)
        .unwrap_or_default();
        let is_encrypted = tx
            .state_event(&room_id, &StateEventType::RoomEncryption, "")?
            .is_some();
        let raw_state = |event_type: StateEventType| -> Result<Option<String>, StoreError> {
            let row = tx.state_event(&room_id, &event_type, "")?;
            Ok(row.map(|row| row.raw.json().get().to_owned()))
        };
        let read = ReadFacts {
            is_known: room.is_some(),
            power_levels: raw_state(StateEventType::RoomPowerLevels)?,
            create: raw_state(StateEventType::RoomCreate)?,
            push_rules: account.ruleset_json.clone(),
            own_name: own_name.clone(),
            member_count,
            pinned: pinned.clone(),
            is_encrypted,
            hide_unknown_msgtypes: hide_unknown,
            is_direct: account.direct_targets(&room_id).is_some(),
            ignored: account.ignored.clone(),
        };
        self.read_marker_facts(tx)?;
        if self.read_facts.as_ref() == Some(&read) {
            return Ok(false);
        }
        let reads_the_same = self.only_member_count_differs(&read);
        let power_changed = self
            .read_facts
            .as_ref()
            .is_none_or(|facts| !facts.gives_the_power_of(&read));
        self.facts.push = power_levels.clone().map(|power_levels| {
            let mut context = PushConditionRoomCtx::new(
                room_id.clone(),
                UInt::try_from(member_count).unwrap_or(UInt::MAX),
                own_user_id.clone(),
                own_name,
            );
            context.power_levels = Some(power_levels.into());
            PushEvaluator {
                ruleset: account.evaluated.clone(),
                room: context,
            }
        });
        self.facts.permissions = power_levels
            .as_ref()
            .map(|levels| RoomMessagePermissions::from_power_levels(levels, &own_user_id));
        self.facts.power_levels = power_levels;
        self.facts.pinned_ids = pinned.iter().map(ToString::to_string).collect();
        self.facts.pinned = pinned;
        self.facts.is_encrypted = is_encrypted;
        self.facts.hide_unknown_msgtypes = hide_unknown;
        self.facts.is_direct = read.is_direct;
        self.facts.ignored = read.ignored.clone();
        self.read_facts = Some(read);
        if power_changed {
            // An end of a poll by someone who may close it only now counts.
            self.aggregator
                .settle_poll_ends(&self.facts.context(&own_user_id));
        }
        Ok(!reads_the_same)
    }

    /// Whether `read` differs from the facts read before in nothing but a
    /// member count that no push rule tells from the one before. No item
    /// reads differently then: the count only ever decides which rules apply.
    fn only_member_count_differs(&self, read: &ReadFacts) -> bool {
        let Some(known) = &self.read_facts else {
            return false;
        };
        let with_known_count = ReadFacts {
            member_count: known.member_count,
            ..read.clone()
        };
        with_known_count == *known
            && self.facts.push.as_ref().is_none_or(|push| {
                !tells_member_counts_apart(&push.ruleset, known.member_count, read.member_count)
            })
    }

    /// What places the read marker, which moves with any commit and with what
    /// the user reads here. Returns whether it changed.
    fn read_marker_facts(&mut self, tx: &ReadTx<'_>) -> Result<bool, StoreError> {
        let fully_read = state::fully_read(tx, &self.room_id)?;
        let has_unread = tx
            .room(&self.room_id)?
            .is_some_and(|room| UnreadState::of(&room).unread_messages > 0);
        let changed = fully_read != self.facts.fully_read || has_unread != self.facts.has_unread;
        self.facts.fully_read = fully_read;
        self.facts.has_unread = has_unread;
        Ok(changed)
    }

    /// Places the read marker anew in the views that have one.
    pub(super) fn refresh_read_marker(
        &mut self,
        tx: &ReadTx<'_>,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        if self.read_marker_facts(tx)? {
            self.refresh(tx, DirtySet::new(), sink)?;
        }
        Ok(())
    }

    fn all_items(&self) -> DirtySet {
        self.aggregator.item_ids().collect()
    }

    /// Opens the live timeline of the room or of a thread, unless it is open.
    /// Gives what it shows that lacks a key.
    pub(super) fn open_live(
        &mut self,
        tx: &ReadTx<'_>,
        target: TimelineTarget,
        sink: &Sink,
    ) -> Result<Vec<Raw<EncryptedEvent>>, StoreError> {
        let key = target.key();
        if self.views.contains_key(&key) {
            return Ok(Vec::new());
        }
        let mut entry = Entry::new(target);
        self.load_receipts(tx, &mut entry)?;
        let mut dirty = self.local_items();
        let events = match &entry.target.thread_root {
            None => {
                let older = read_older(tx, &self.room_id, None, INITIAL_EVENTS)?;
                entry.reached_start = older.end == OlderEnd::Start;
                older.events
            }
            Some(root) => thread_window(tx, &self.room_id, root)?,
        };
        let lacking = lacking_keys(&events);
        let ids = self.take_all_in(tx, events, &mut dirty)?;
        entry.view.extend_oldest(ids);
        self.views.insert(key, entry);
        self.refresh(tx, dirty, sink)?;
        Ok(lacking)
    }

    /// Opens a timeline of what a request around the event brought, given
    /// newest first.
    pub(super) fn open_focused(
        &mut self,
        tx: &ReadTx<'_>,
        target: TimelineTarget,
        newest_first: Vec<OwnedEventId>,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        let key = target.key();
        let mut entry = Entry::new(target);
        self.load_receipts(tx, &mut entry)?;
        let mut dirty = DirtySet::new();
        let ids = self.take_ids_in(tx, newest_first, &mut dirty)?;
        entry.view.extend_oldest(ids);
        self.views.insert(key, entry);
        self.refresh(tx, dirty, sink)
    }

    fn local_items(&self) -> DirtySet {
        self.aggregator
            .item_ids()
            .filter(|id| matches!(id, ItemId::Local(_)))
            .collect()
    }

    fn take_all_in(
        &mut self,
        tx: &ReadTx<'_>,
        events: Vec<StoredEvent>,
        dirty: &mut DirtySet,
    ) -> Result<Vec<OwnedEventId>, StoreError> {
        let mut ids = Vec::with_capacity(events.len());
        let mut relations = self.relations_of_new(tx, &events)?;
        for event in events {
            dirty.extend(self.take_in_with(tx, &event, &mut relations)?);
            dirty.insert(ItemId::Event(event.event_id.clone()));
            ids.push(event.event_id);
        }
        Ok(ids)
    }

    fn take_ids_in(
        &mut self,
        tx: &ReadTx<'_>,
        ids: Vec<OwnedEventId>,
        dirty: &mut DirtySet,
    ) -> Result<Vec<OwnedEventId>, StoreError> {
        let events = tx.events_among(&self.room_id, &ids)?;
        self.take_all_in(tx, events, dirty)
    }

    /// Shows more of the stored past of a live main view, as far as `limit`
    /// events and at least one that shows, and says what ended that.
    pub(super) fn reveal_older(
        &mut self,
        tx: &ReadTx<'_>,
        key: &str,
        limit: usize,
        sink: &Sink,
    ) -> Result<Revealed, StoreError> {
        let mut dirty = DirtySet::new();
        let mut any_shows = false;
        let mut lacking = Vec::new();
        let end = loop {
            let Some(entry) = self.views.get(key) else {
                return Ok(Revealed::default());
            };
            let oldest = entry.view.oldest_event().cloned();
            let Older { events, end } = read_older(tx, &self.room_id, oldest.as_deref(), limit)?;
            lacking.extend(lacking_keys(&events));
            let ids = self.take_all_in(tx, events, &mut dirty)?;
            let shows = ids
                .iter()
                .any(|id| !self.thread_roots.contains_key(id) && self.has_item(id));
            any_shows |= shows;
            if let Some(entry) = self.views.get_mut(key) {
                entry.view.extend_oldest(ids);
                entry.reached_start = end == OlderEnd::Start;
            }
            if shows || !matches!(end, OlderEnd::Limit) {
                break end;
            }
        };
        self.refresh(tx, dirty, sink)?;
        Ok(Revealed {
            any_shows,
            end,
            lacking,
        })
    }

    /// What the views show that lacks a key, leaving out the live main view
    /// unless it is on screen.
    pub(super) fn lacking_in_views(
        &self,
        tx: &ReadTx<'_>,
        main_shown: bool,
    ) -> Result<Vec<Raw<EncryptedEvent>>, StoreError> {
        let mut seen = HashSet::new();
        let views = self.views.values();
        let shown: Vec<OwnedEventId> = views
            .filter(|entry| main_shown || !entry.target.is_live_main())
            .flat_map(|entry| entry.view.order())
            .filter(|event_id| seen.insert(*event_id))
            .cloned()
            .collect();
        let lacking = tx.undecrypted_among(&self.room_id, &shown)?;
        let lacking = lacking.into_iter().map(Raw::cast_unchecked);
        Ok(lacking.collect())
    }

    fn has_item(&self, event_id: &EventId) -> bool {
        self.aggregator
            .item(
                &ItemId::Event(event_id.to_owned()),
                &self.facts.context(&self.own_user_id),
            )
            .is_some()
    }

    /// Adds events that a request brought to the far end of a view that isn't
    /// a window of the stored chain, the nearest first.
    pub(super) fn extend_view(
        &mut self,
        tx: &ReadTx<'_>,
        key: &str,
        ids: Vec<OwnedEventId>,
        forwards: bool,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        let mut dirty = DirtySet::new();
        let ids = self.take_ids_in(tx, ids, &mut dirty)?;
        if let Some(entry) = self.views.get_mut(key) {
            if forwards {
                for id in ids {
                    entry.view.push_newest(id);
                }
            } else {
                entry.view.extend_oldest(ids);
            }
        }
        self.refresh(tx, dirty, sink)
    }

    /// Reads a thread view's events anew, for what a request stored.
    pub(super) fn reload_thread(
        &mut self,
        tx: &ReadTx<'_>,
        key: &str,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        let Some(root) = self
            .views
            .get(key)
            .and_then(|entry| entry.target.thread_root.clone())
        else {
            return Ok(());
        };
        let mut newest_first = thread_window(tx, &self.room_id, &root)?;
        newest_first.reverse();
        self.reorder(tx, key, newest_first, sink)
    }

    /// Reads a live main view's range anew, for a change in the middle of it.
    /// Reads the window anew down to what it reached, or to `also_shown` if
    /// that came to stand further back: a batch that repeats the shown events
    /// brings the events before them along.
    pub(super) fn reload_window(
        &mut self,
        tx: &ReadTx<'_>,
        key: &str,
        also_shown: Option<&OwnedEventId>,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        let oldest = self
            .views
            .get(key)
            .and_then(|entry| entry.view.oldest_event().cloned());
        let mut oldest_first = Vec::new();
        for start in oldest.iter().chain(also_shown) {
            let window = window_after(tx, &self.room_id, start)?;
            if window.len() > oldest_first.len() {
                oldest_first = window;
            }
        }
        if oldest_first.is_empty() {
            return Ok(());
        }
        self.reorder(tx, key, oldest_first, sink)
    }

    fn reorder(
        &mut self,
        tx: &ReadTx<'_>,
        key: &str,
        oldest_first: Vec<StoredEvent>,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        let mut dirty = DirtySet::new();
        let order = self.take_all_in(tx, oldest_first, &mut dirty)?;
        if let Some(entry) = self.views.get_mut(key) {
            dirty.extend(entry.view.set_order(order));
        }
        self.refresh(tx, dirty, sink)
    }

    /// Takes in the outcome of a commit, and returns the views that now have
    /// a gap in their range.
    pub(super) fn take_change(
        &mut self,
        tx: &ReadTx<'_>,
        change: &RoomChange,
        hide_unknown: bool,
        sink: &Sink,
    ) -> Result<Vec<String>, StoreError> {
        #[cfg(test)]
        let cost = meteor_store::query_stats::count_apart();
        let gaps = self.take_counted_change(tx, change, hide_unknown, sink);
        #[cfg(test)]
        self.change_costs.push(cost.finish());
        gaps
    }

    fn take_counted_change(
        &mut self,
        tx: &ReadTx<'_>,
        change: &RoomChange,
        hide_unknown: bool,
        sink: &Sink,
    ) -> Result<Vec<String>, StoreError> {
        let mut dirty = DirtySet::new();
        let facts_changed = change.facts && self.read_facts(tx, hide_unknown)?;
        self.read_marker_facts(tx)?;
        let fresh = self.take_ids_in(tx, change.fresh.clone(), &mut dirty)?;
        for entry in self.views.values_mut() {
            if !entry.is_live() {
                continue;
            }
            let after_shown = newer_than_shown(tx, &self.room_id, &entry.view, &fresh)?;
            match &entry.target.thread_root {
                None => {
                    for id in after_shown {
                        entry.view.push_newest(id.clone());
                    }
                }
                Some(root) => {
                    for id in after_shown {
                        if self.thread_roots.get(id) == Some(root) {
                            entry.view.push_newest(id.clone());
                        }
                    }
                }
            }
        }
        if change.receipts && !self.views.is_empty() {
            let receipts = tx.room_receipts(&self.room_id)?;
            for entry in self.views.values_mut() {
                entry.set_receipts(&receipts);
            }
        }
        if facts_changed {
            dirty = self.all_items();
        } else if !change.members.is_empty() {
            let members = change.members.iter();
            let showing = members.filter_map(|member| self.shows_profile_of.get(member));
            dirty.extend(showing.flatten().cloned());
        }
        let live_main: Vec<String> = self
            .views
            .iter()
            .filter(|(_, entry)| entry.target.is_live_main())
            .map(|(key, _)| key.clone())
            .collect();
        if !change.redacted.is_empty() {
            self.take_rewritten(tx, change.redacted.clone(), sink)?;
        }
        if change.moved {
            let oldest_fresh = change.fresh.first();
            for key in &live_main {
                self.reload_window(tx, key, oldest_fresh, sink)?;
            }
        }
        self.refresh(tx, dirty, sink)?;
        Ok(if change.gap_added {
            live_main
        } else {
            Vec::new()
        })
    }

    /// Takes in events whose stored form changed, such as having decrypted.
    pub(super) fn take_rewritten(
        &mut self,
        tx: &ReadTx<'_>,
        ids: Vec<OwnedEventId>,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        let mut dirty = DirtySet::new();
        let ids: Vec<_> = ids
            .into_iter()
            .filter(|id| self.known.contains(id))
            .collect();
        let ids = self.take_ids_in(tx, ids, &mut dirty)?;
        let joined: Vec<String> = self
            .views
            .iter()
            .filter(|(_, entry)| {
                let root = entry.target.thread_root.as_ref();
                root.is_some()
                    && ids
                        .iter()
                        .any(|id| self.thread_roots.get(id) == root && !entry.view.contains(id))
            })
            .map(|(key, _)| key.clone())
            .collect();
        for key in &joined {
            self.reload_thread(tx, key, sink)?;
        }
        self.refresh(tx, dirty, sink)
    }

    pub(super) fn take_send_update(
        &mut self,
        tx: &ReadTx<'_>,
        update: SendUpdate,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        let gone = match &update {
            SendUpdate::Gone { transaction_id, .. } => Some(transaction_id.clone()),
            _ => None,
        };
        // A batch that skipped events lets the queue forget what it sent. The
        // row stands in for its event until a page brings that up.
        if gone
            .as_ref()
            .is_some_and(|transaction_id| self.aggregator.awaits_its_event(transaction_id))
        {
            return Ok(());
        }
        let dirty = self.apply_send_update(update);
        self.refresh(tx, dirty, sink)?;
        if let Some(transaction_id) = gone {
            self.local_rows.remove(&transaction_id);
        }
        Ok(())
    }

    /// The row of what went stays until its view let go of it: local rows of
    /// a thread show there, and only there.
    fn apply_send_update(&mut self, update: SendUpdate) -> DirtySet {
        let hold_before = self.send_hold();
        match &update {
            SendUpdate::Echo(echo) => {
                self.local_rows.insert(
                    echo.transaction_id.clone(),
                    LocalRow {
                        thread_root: thread_root_of_content(&echo.content),
                        place_in_line: echo.place_in_line,
                    },
                );
                match echo
                    .place_in_line
                    .filter(|_| matches!(echo.state, LocalSendState::Failed(_)))
                {
                    Some(place) => self
                        .failed_in_line
                        .insert(echo.transaction_id.clone(), place),
                    None => self.failed_in_line.remove(&echo.transaction_id),
                };
            }
            SendUpdate::Paused { paused, .. } => self.facts.send_queue_paused = *paused,
            SendUpdate::Sent { transaction_id, .. } | SendUpdate::Gone { transaction_id, .. } => {
                self.failed_in_line.remove(transaction_id);
            }
        }
        let mut dirty = apply_to_aggregator(&mut self.aggregator, &self.own_user_id, update);
        if self.send_hold() != hold_before {
            dirty.extend(self.local_rows.keys().cloned().map(ItemId::Local));
        }
        dirty
    }

    /// What decides which local rows wait rather than go out.
    fn send_hold(&self) -> (bool, Option<i64>) {
        (
            self.facts.send_queue_paused,
            self.failed_in_line.values().min().copied(),
        )
    }

    fn is_held_back(&self, id: &ItemId) -> bool {
        let (paused, first_failure) = self.send_hold();
        let place = match id {
            ItemId::Local(transaction_id) => self
                .local_rows
                .get(transaction_id)
                .and_then(|row| row.place_in_line),
            ItemId::Event(_) => None,
        };
        paused
            || place
                .zip(first_failure)
                .is_some_and(|(place, failure)| failure < place)
    }

    /// Makes the local rows those of the queue, whatever went by unseen.
    pub(super) fn show_queued(
        &mut self,
        tx: &ReadTx<'_>,
        echoes: Vec<LocalEcho>,
        paused: bool,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        let queued: HashSet<_> = echoes.iter().map(|echo| &echo.transaction_id).collect();
        let gone: Vec<_> = self
            .local_rows
            .keys()
            .filter(|transaction_id| !queued.contains(transaction_id))
            .cloned()
            .collect();
        let room_id = self.room_id.clone();
        for transaction_id in gone {
            let update = SendUpdate::Gone {
                room_id: room_id.clone(),
                transaction_id,
            };
            self.take_send_update(tx, update, sink)?;
        }
        let mut dirty = self.apply_send_update(SendUpdate::Paused { room_id, paused });
        for echo in echoes {
            dirty.extend(self.apply_send_update(SendUpdate::Echo(echo)));
        }
        self.refresh(tx, dirty, sink)
    }

    pub(super) fn set_reply_fetch(
        &mut self,
        tx: &ReadTx<'_>,
        target: &EventId,
        fetch: Option<ReplyFetch>,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        match fetch {
            Some(fetch) => self.reply_fetches.insert(target.to_string(), fetch),
            None => self.reply_fetches.remove(target.as_str()),
        };
        let mut dirty = DirtySet::new();
        if let Some(event) = tx.event(&self.room_id, target)? {
            dirty.extend(self.take_in(tx, &event)?);
        }
        dirty.insert(ItemId::Event(target.to_owned()));
        self.refresh(tx, dirty, sink)
    }

    /// Whether the room's main timeline shows or could show `reply` quoting.
    pub(super) fn holds_reply(&self, key: &str, event_id: &EventId) -> bool {
        self.views
            .get(key)
            .is_some_and(|entry| entry.view.contains(event_id))
    }

    /// Keeps the facts read last to compare with, since some servers repeat
    /// account data with every response.
    pub(super) fn set_read_facts_stale(&mut self) {
        self.read_facts_due = true;
    }

    /// For the first use of the room, and after [`Self::set_read_facts_stale`].
    pub(super) fn read_facts_if_new(
        &mut self,
        tx: &ReadTx<'_>,
        hide_unknown: bool,
    ) -> Result<(), StoreError> {
        let due = std::mem::take(&mut self.read_facts_due);
        if due || self.read_facts.is_none() || self.facts.hide_unknown_msgtypes != hide_unknown {
            self.facts_stale |= self.read_facts(tx, hide_unknown)?;
        }
        Ok(())
    }

    /// Projects everything again if the facts changed since.
    pub(super) fn refresh_all(&mut self, tx: &ReadTx<'_>, sink: &Sink) -> Result<(), StoreError> {
        if std::mem::take(&mut self.facts_stale) {
            let dirty = self.all_items();
            self.refresh(tx, dirty, sink)?;
        }
        Ok(())
    }

    /// Projects `dirty` again wherever it shows.
    pub(super) fn refresh(
        &mut self,
        tx: &ReadTx<'_>,
        dirty: DirtySet,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        let dirty = self.with_dependents(dirty);
        #[cfg(test)]
        {
            self.largest_refresh = self.largest_refresh.max(dirty.len());
        }
        let profiles = StoredProfiles::new(tx, &self.room_id);
        self.prepare(tx, &dirty, sink, &profiles)?;
        let mut views = std::mem::take(&mut self.views);
        let refused: Vec<String> = views
            .iter_mut()
            .filter_map(|(key, entry)| {
                let refreshed = self.refresh_view(key, entry, &dirty, sink, &profiles);
                let RepeatedId(id) = refreshed.err()?;
                let items = entry.view.items_with_id(&id);
                Some(format!("{key}: {items:?} share the id {id}"))
            })
            .collect();
        self.views = views;
        for (user_id, items) in profiles.into_shown() {
            self.shows_profile_of
                .entry(user_id)
                .or_default()
                .extend(items);
        }
        for refusal in &refused {
            eprintln!("meteor: not publishing timeline {refusal}");
        }
        #[cfg(test)]
        assert!(refused.is_empty(), "{refused:?}");
        Ok(())
    }

    /// Replies quote their target, and threads sum up their replies.
    fn with_dependents(&self, mut dirty: DirtySet) -> DirtySet {
        let mut dependents = Vec::new();
        for id in &dirty {
            let ItemId::Event(event_id) = id else {
                continue;
            };
            if let Some(replies) = self.replies.get(event_id.as_str()) {
                dependents.extend(replies.iter().cloned());
            }
            if let Some(root) = self.thread_roots.get(event_id) {
                dependents.push(ItemId::Event(root.clone()));
            }
        }
        dirty.extend(dependents);
        dirty
    }

    /// Loads what projecting `dirty` reads besides the items themselves.
    fn prepare(
        &mut self,
        tx: &ReadTx<'_>,
        dirty: &DirtySet,
        sink: &Sink,
        profiles: &StoredProfiles<'_>,
    ) -> Result<(), StoreError> {
        let mut unbounded = Vec::new();
        let events: Vec<OwnedEventId> = dirty
            .iter()
            .filter_map(|id| match id {
                ItemId::Event(event_id) => Some(event_id.clone()),
                ItemId::Local(_) => None,
            })
            .collect();
        let roots = tx.thread_roots_among(&self.room_id, &events)?;
        for id in dirty {
            let item = self
                .aggregator
                .item(id, &self.facts.context(&self.own_user_id));
            let timestamp = item.as_ref().map(|item| item.timestamp);
            if let Some(reply_to) = item.and_then(|item| item.reply_to) {
                self.replies
                    .entry(reply_to.clone())
                    .or_default()
                    .insert(id.clone());
                if let Ok(target) = EventId::parse(&reply_to)
                    && !self.known.contains(&target)
                    && let Some(event) = tx.event(&self.room_id, &target)?
                {
                    self.take_in(tx, &event)?;
                }
            }
            let ItemId::Event(event_id) = id else {
                continue;
            };
            // The store knows no thread of it, so it has nothing to sum up.
            if !roots.contains(event_id) {
                self.summaries.remove(event_id);
                continue;
            }
            if self.refresh_summary(tx, event_id, profiles)?
                && self
                    .views
                    .values()
                    .any(|entry| entry.view.contains(event_id))
            {
                unbounded.push((timestamp, event_id.clone()));
            }
        }
        // Only what shows is asked about, the newest first, as those at the
        // live end are the likeliest to be on screen.
        unbounded.sort_by(|a, b| b.cmp(a));
        for (_, root) in unbounded {
            if self.bounds_asked.insert(root.clone()) {
                #[cfg(test)]
                self.bounds_sent.push(root.clone());
                let _ = sink.unbounded_threads.send((self.room_id.clone(), root));
            }
        }
        Ok(())
    }

    /// Gives whether only the server can tell the count.
    fn refresh_summary(
        &mut self,
        tx: &ReadTx<'_>,
        root: &EventId,
        profiles: &StoredProfiles<'_>,
    ) -> Result<bool, StoreError> {
        let stated = tx.thread_count(&self.room_id, root)?;
        let until = stated.as_ref().and_then(|stated| stated.until);
        let (latest, newer) = self.thread_as_shown(tx, root, until)?;
        let (num_replies, unsure) = match &stated {
            Some(ThreadCountRow {
                replies,
                until: Some(until),
                redacted,
                listed,
                ..
            }) => {
                let counting = Counting {
                    tx,
                    room_id: &self.room_id,
                    root,
                    ignored: &self.facts.ignored,
                };
                let standing = if listed.is_empty() {
                    counting.stated(*replies, *until, *redacted)?
                } else {
                    let count = counting.listed(listed)?.len() as u64;
                    Standing { count, sure: true }
                };
                (standing.count + newer, !standing.sure)
            }
            Some(stated) => (stated.replies, true),
            None => (newer, false),
        };
        if num_replies == 0 {
            self.summaries.remove(root);
            return Ok(unsure);
        }
        let latest_reply = match latest {
            Some(latest) => {
                self.take_in(tx, &latest)?;
                profiles.show_on(&ItemId::Event(root.to_owned()));
                self.aggregator
                    .item(
                        &ItemId::Event(latest.event_id),
                        &self.facts.context(&self.own_user_id),
                    )
                    .map(|item| thread_event_preview(&item, profiles))
            }
            None => None,
        };
        self.summaries.insert(
            root.to_owned(),
            ChatThreadSummaryData {
                num_replies: u32::try_from(num_replies).unwrap_or(u32::MAX),
                latest_reply,
            },
        );
        Ok(unsure)
    }

    /// Those whose events do not show.
    pub(super) fn ignored(&self) -> &BTreeSet<OwnedUserId> {
        &self.facts.ignored
    }

    /// The next change of the thread asks the server again.
    pub(super) fn bound_not_found(&mut self, root: &EventId) {
        self.bounds_asked.remove(root);
    }

    /// Shows what the store now says of a thread's size.
    pub(super) fn thread_count_changed(
        &mut self,
        tx: &ReadTx<'_>,
        root: &EventId,
        sink: &Sink,
    ) -> Result<(), StoreError> {
        self.bounds_asked.remove(root);
        self.refresh(tx, DirtySet::from([ItemId::Event(root.to_owned())]), sink)
    }

    /// The latest stored reply of the thread and how many are newer than
    /// `after`, of those that are not by someone ignored.
    fn thread_as_shown(
        &self,
        tx: &ReadTx<'_>,
        root: &EventId,
        after: Option<MilliSecondsSinceUnixEpoch>,
    ) -> Result<(Option<StoredEvent>, u64), StoreError> {
        if self.facts.ignored.is_empty() {
            return Ok((
                tx.thread_latest(&self.room_id, root)?,
                tx.thread_replies_after(&self.room_id, root, after)?,
            ));
        }
        let mut newer = 0;
        let mut latest: Option<StoredEvent> = None;
        for reply in tx.thread_events(&self.room_id, root)? {
            if self.facts.ignored.contains(&reply.sender) {
                continue;
            }
            let is_newer = after.is_none_or(|after| reply.ts > after);
            newer += u64::from(is_newer && tx.event_stands(&self.room_id, &reply.event_id)?);
            if latest
                .as_ref()
                .is_none_or(|latest| (reply.ts, &reply.event_id) > (latest.ts, &latest.event_id))
            {
                latest = Some(reply);
            }
        }
        Ok((latest, newer))
    }

    fn refresh_view(
        &self,
        key: &str,
        entry: &mut Entry,
        dirty: &DirtySet,
        sink: &Sink,
        profiles: &StoredProfiles<'_>,
    ) -> Result<(), RepeatedId> {
        for id in dirty {
            if self.is_in_range(entry, id) {
                let message = self.message(entry, id, profiles);
                entry.view.place(id, message);
            }
        }
        self.hand_over_settled_rows(entry, profiles);
        if entry.view.take_reshaped() {
            for id in self.place_receipts(entry) {
                let message = self.message(entry, &id, profiles);
                entry.view.place(&id, message);
            }
            // Taking out what moved may have reshaped the view, which only
            // ever brings the same receipts to the same places.
            entry.view.take_reshaped();
        }
        if entry.follows_read_marker() {
            entry.view.set_read_marker(self.read_marker_index(entry));
        }
        entry.view.publish(&sink.snapshots, key, |revision| {
            (sink.emit)(AccountEvent::TimelineChanged(TimelineChanged {
                timeline_key: key.to_owned(),
                revision,
            }));
        })
    }

    /// Any event taken in can settle a row, whoever took it in and whatever
    /// they went on to refresh, so this looks at the rows themselves. A row
    /// shows its event for as long as the view doesn't hold that, and gives
    /// way to it in the same snapshot.
    fn hand_over_settled_rows(&self, entry: &mut Entry, profiles: &StoredProfiles<'_>) {
        for transaction_id in entry.view.local_rows() {
            let Some(event_id) = self.aggregator.settled_as(&transaction_id) else {
                continue;
            };
            let row = ItemId::Local(transaction_id);
            if entry.view.contains(event_id) {
                let event = ItemId::Event(event_id.clone());
                let message = self.message(entry, &event, profiles);
                entry.view.place(&event, message);
            }
            let message = self.message(entry, &row, profiles);
            entry.view.place(&row, message);
        }
    }

    fn is_in_range(&self, entry: &Entry, id: &ItemId) -> bool {
        match id {
            ItemId::Event(event_id) => entry.view.contains(event_id),
            ItemId::Local(transaction_id) => {
                entry.is_live()
                    && self
                        .local_rows
                        .get(transaction_id)
                        .is_some_and(|row| row.thread_root == entry.target.thread_root)
            }
        }
    }

    fn is_hidden_from(&self, entry: &Entry, id: &ItemId) -> bool {
        !entry.is_thread()
            && matches!(id, ItemId::Event(event_id) if self.thread_roots.contains_key(event_id))
    }

    fn message(
        &self,
        entry: &Entry,
        id: &ItemId,
        profiles: &StoredProfiles<'_>,
    ) -> Option<ChatMessageData> {
        if let ItemId::Local(transaction_id) = id
            && let Some(event_id) = self.aggregator.settled_as(transaction_id)
        {
            return if entry.view.contains(event_id) {
                None
            } else {
                self.message(entry, &ItemId::Event(event_id.clone()), profiles)
            };
        }
        if self.is_hidden_from(entry, id) {
            return None;
        }
        let item = self
            .aggregator
            .item(id, &self.facts.context(&self.own_user_id))?;
        Some(self.project_item(entry, &item, profiles))
    }

    fn project_item(
        &self,
        entry: &Entry,
        item: &ItemModel,
        profiles: &StoredProfiles<'_>,
    ) -> ChatMessageData {
        profiles.show_on(&item.id);
        let details = Details {
            core: self,
            entry,
            profiles,
        };
        let context = ProjectionContext {
            own_user_id: &self.own_user_id,
            permissions: self
                .facts
                .permissions
                .unwrap_or_else(RoomMessagePermissions::of_plain_member),
            pinned_event_ids: &self.facts.pinned_ids,
            send_queue_paused: self.is_held_back(&item.id),
            profiles,
            details: &details,
        };
        let mut message = project(item, &context);
        message.shield = self.shield(item);
        message
    }

    /// What speaks against the authenticity of what the item shows: of an
    /// edited message, that is the edit.
    fn shield(&self, item: &ItemModel) -> Option<MessageShield> {
        if !self.facts.is_encrypted
            || matches!(item.id, ItemId::Local(_))
            || matches!(item.content, ItemContent::UnableToDecrypt)
        {
            return None;
        }
        let shown_event = item
            .latest_edit
            .as_ref()
            .and_then(|edit| edit.get_field::<OwnedEventId>("event_id").ok().flatten())
            .or_else(|| item.event_id.clone())?;
        self.shields
            .get(&shown_event)
            .copied()
            .unwrap_or(Some(MessageShield {
                colour: ShieldColour::Red,
                code: ShieldCode::SentInClear,
            }))
    }

    fn load_receipts(&self, tx: &ReadTx<'_>, entry: &mut Entry) -> Result<(), StoreError> {
        entry.set_receipts(&tx.room_receipts(&self.room_id)?);
        Ok(())
    }

    /// Places the receipts anew, and returns the items that changed.
    fn place_receipts(&self, entry: &mut Entry) -> Vec<ItemId> {
        let with_receipts: HashSet<&EventId> = entry
            .view
            .shown()
            .filter(|(_, message)| message.content.room_event().is_none())
            .filter_map(|(id, _)| match id {
                ItemId::Event(event_id) => Some(&**event_id),
                ItemId::Local(_) => None,
            })
            .collect();
        let positions: Vec<ReceiptPosition<'_>> = entry
            .view
            .order()
            .iter()
            .map(|event_id| ReceiptPosition {
                event_id,
                is_visible: with_receipts.contains(&**event_id),
                sent_by: self.aggregator.sender_of(event_id),
            })
            .collect();
        let placed = entry.receipts.placed(&positions, &self.own_user_id);
        let moved = placed
            .iter()
            .filter(|(id, receipts)| entry.placed_receipts.get(*id) != Some(receipts))
            .map(|(id, _)| id)
            .chain(
                entry
                    .placed_receipts
                    .keys()
                    .filter(|id| !placed.contains_key(*id)),
            )
            .map(|id| ItemId::Event(id.clone()))
            .collect();
        entry.placed_receipts = placed;
        moved
    }

    /// Where the room's unread messages start in the view. A room with
    /// nothing unread shows no marker, even with an old `m.fully_read` event
    /// loaded: its receipts may say more than that event does.
    fn read_marker_index(&self, entry: &Entry) -> Option<usize> {
        if !self.facts.has_unread {
            return None;
        }
        let fully_read = self.facts.fully_read.as_ref()?;
        let boundary = if entry.view.contains(fully_read) {
            entry.view.shown_index_after(fully_read)
        } else {
            let (anchor, successor) = self.thread_anchor_successor.as_ref()?;
            (anchor == fully_read)
                .then(|| entry.view.shown_index_from(successor))
                .flatten()
        }?;
        // What the user wrote is no news to them.
        let own_user_id = self.own_user_id.as_str();
        let unread = entry.view.messages()[boundary..]
            .iter()
            .position(|message| message.sender_id != own_user_id)?;
        Some(boundary + unread)
    }

    /// The item as it reads now.
    pub(super) fn item(&self, event_id: &EventId) -> Option<ItemModel> {
        self.aggregator.item(
            &ItemId::Event(event_id.to_owned()),
            &self.facts.context(&self.own_user_id),
        )
    }

    /// Whether `event_id` is the newest message of the live timeline, local
    /// echoes aside, which are the user's own messages being sent, and
    /// deleted messages too unless they show.
    pub(super) fn is_newest_message(&self, event_id: &EventId, shows_deleted: bool) -> bool {
        let Some(entry) = self.views.get(self.room_id.as_str()) else {
            return false;
        };
        let messages = entry.view.messages();
        let Some(place) = messages
            .iter()
            .rposition(|message| message.event_id.as_deref() == Some(event_id.as_str()))
        else {
            return false;
        };
        messages[place + 1..].iter().all(|message| {
            message.event_id.is_none()
                || (!shows_deleted
                    && matches!(message.content, meteor_dto::MessageContent::Redacted { .. }))
        })
    }

    /// Whether the room's live timeline has loaded `event_id`, shown or not.
    pub(super) fn holds_in_live(&self, event_id: &EventId) -> bool {
        self.views
            .get(self.room_id.as_str())
            .is_some_and(|entry| entry.view.contains(event_id))
    }

    pub(super) fn take_in_stored(
        &mut self,
        tx: &ReadTx<'_>,
        event_id: &EventId,
    ) -> Result<Option<ItemModel>, StoreError> {
        if let Some(event) = tx.event(&self.room_id, event_id)? {
            self.take_in(tx, &event)?;
        }
        Ok(self.item(event_id))
    }

    /// One line on a stored event outside any timeline; `None` when it
    /// doesn't show.
    pub(super) fn preview_of_stored(
        &mut self,
        tx: &ReadTx<'_>,
        event_id: &EventId,
    ) -> Result<Option<ThreadEventPreviewData>, StoreError> {
        let Some(item) = self.take_in_stored(tx, event_id)? else {
            return Ok(None);
        };
        let profiles = StoredProfiles::new(tx, &self.room_id);
        Ok(Some(thread_event_preview(&item, &profiles)))
    }

    pub(super) fn can_pin(&self) -> bool {
        self.facts
            .permissions
            .is_some_and(|permissions| permissions.can_pin)
    }

    /// The pinned events the store doesn't hold, leaving out `skipped`.
    pub(super) fn missing_pins(
        &self,
        tx: &ReadTx<'_>,
        skipped: &HashSet<OwnedEventId>,
    ) -> Result<Vec<OwnedEventId>, StoreError> {
        let mut missing = Vec::new();
        for event_id in &self.facts.pinned {
            if !skipped.contains(event_id)
                && !missing.contains(event_id)
                && tx.event(&self.room_id, event_id)?.is_none()
            {
                missing.push(event_id.clone());
            }
        }
        Ok(missing)
    }

    /// In the order of `m.room.pinned_events`, without duplicate ids. An
    /// event not to be had shows as unavailable.
    pub(super) fn pinned_messages(
        &mut self,
        tx: &ReadTx<'_>,
        is_loading: bool,
    ) -> Result<PinnedMessagesData, StoreError> {
        let pinned = self.facts.pinned.clone();
        let entry = Entry::new(TimelineTarget::room(&self.room_id));
        let mut seen = HashSet::new();
        let mut messages = Vec::with_capacity(pinned.len());
        let profiles = StoredProfiles::new(tx, &self.room_id);
        for event_id in pinned.iter().filter(|id| seen.insert(*id)) {
            let item = self.take_in_stored(tx, event_id)?;
            let is_redacted =
                matches!(&item, Some(item) if matches!(item.content, ItemContent::Redacted(_)));
            messages.push(PinnedMessageData {
                event_id: event_id.to_string(),
                message: item
                    .filter(|_| !is_redacted)
                    .map(|item| self.project_item(&entry, &item, &profiles)),
                is_redacted,
            });
        }
        Ok(PinnedMessagesData {
            room_id: self.room_id.to_string(),
            can_pin: self.can_pin(),
            is_loading,
            messages,
        })
    }
}

/// What of `fresh`, oldest first, the store holds after all the view shows. A
/// view that opened once the store held a commit may have read past it, and
/// what lies before the view's end is its past, where going back finds it.
/// The events of a thread may have no place in the store, which then has
/// nothing to say about them.
fn newer_than_shown<'a>(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    view: &View,
    fresh: &'a [OwnedEventId],
) -> Result<Vec<&'a OwnedEventId>, StoreError> {
    if fresh.is_empty() {
        return Ok(Vec::new());
    }
    let mut end = None;
    for id in view.order().iter().rev() {
        end = tx.event_position(room_id, id)?;
        if end.is_some() {
            break;
        }
    }
    let Some(end) = end else {
        return Ok(fresh.iter().collect());
    };
    let later_chunks = chunks_after(tx, room_id, end.chunk_id)?;
    let mut newer = Vec::with_capacity(fresh.len());
    for id in fresh {
        let is_newer = tx.event_position(room_id, id)?.is_none_or(|at| {
            later_chunks.contains(&at.chunk_id)
                || (at.chunk_id == end.chunk_id && at.position > end.position)
        });
        if is_newer {
            newer.push(id);
        }
    }
    Ok(newer)
}

fn chunks_after(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    chunk_id: i64,
) -> Result<HashSet<i64>, StoreError> {
    let mut later = HashSet::new();
    let mut next = tx.chunk(room_id, chunk_id)?.and_then(|chunk| chunk.next);
    while let Some(chunk_id) = next {
        later.insert(chunk_id);
        next = tx.chunk(room_id, chunk_id)?.and_then(|chunk| chunk.next);
    }
    Ok(later)
}

/// Whether some rule has a condition on the room's size that holds for one
/// of the counts and not for the other: only then can a rule apply to an
/// event under one of them and not under the other.
fn tells_member_counts_apart(ruleset: &Ruleset, before: u64, after: u64) -> bool {
    let count = |count: u64| UInt::try_from(count).unwrap_or(UInt::MAX);
    let (before, after) = (count(before), count(after));
    ruleset.iter().any(|rule| {
        let conditions = match rule {
            AnyPushRuleRef::Override(rule)
            | AnyPushRuleRef::PostContent(rule)
            | AnyPushRuleRef::Underride(rule) => &rule.conditions,
            AnyPushRuleRef::Content(_) | AnyPushRuleRef::Room(_) | AnyPushRuleRef::Sender(_) => {
                return false;
            }
            // A kind of rule not known here may read anything.
            _ => return true,
        };
        conditions.iter().any(|condition| match condition {
            PushCondition::RoomMemberCount(condition) => {
                condition.is.contains(&before) != condition.is.contains(&after)
            }
            _ => false,
        })
    })
}

/// What relates to events, by the event it relates to.
type Relations = HashMap<OwnedEventId, Vec<StoredEvent>>;

/// A reply in a thread is an event of its own rather than part of its root.
fn aggregates(related: &StoredEvent) -> bool {
    related.rel_type != Some(RelationType::Thread)
}

fn applies_to(row: &ReceiptRow, thread_root: Option<&EventId>) -> bool {
    match (&row.thread, thread_root) {
        (ReceiptThread::Unthreaded, _) | (ReceiptThread::Main, None) => true,
        (ReceiptThread::Thread(thread), Some(root)) => thread == root,
        _ => false,
    }
}

/// All the stored events of a thread with its root, oldest first.
pub(super) fn thread_window(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    root: &EventId,
) -> Result<Vec<StoredEvent>, StoreError> {
    let mut events = tx.thread_events(room_id, root)?;
    events.extend(tx.event(room_id, root)?);
    events.sort_by(|a, b| (a.ts, &a.event_id).cmp(&(b.ts, &b.event_id)));
    events.dedup_by(|a, b| a.event_id == b.event_id);
    events.reverse();
    Ok(events)
}

pub(crate) fn timeline_event(event: &StoredEvent) -> TimelineEvent {
    TimelineEvent {
        raw: effective_raw(event).clone(),
        encryption: if is_undecrypted(event) {
            Encryption::Undecryptable
        } else if event.decrypted.is_some() {
            Encryption::Decrypted
        } else {
            Encryption::Plain
        },
    }
}

fn shield_of(info: &EncryptionInfo) -> Option<MessageShield> {
    let (colour, code) = match info.verification_state.to_shield_state_lax() {
        ShieldState::None => return None,
        ShieldState::Grey { code, .. } => (ShieldColour::Grey, code),
        ShieldState::Red { code, .. } => (ShieldColour::Red, code),
    };
    let code = match code {
        ShieldStateCode::AuthenticityNotGuaranteed => ShieldCode::AuthenticityNotGuaranteed,
        ShieldStateCode::UnknownDevice => ShieldCode::UnknownDevice,
        ShieldStateCode::UnsignedDevice => ShieldCode::UnsignedDevice,
        ShieldStateCode::UnverifiedIdentity => ShieldCode::UnverifiedIdentity,
        ShieldStateCode::VerificationViolation => ShieldCode::VerificationViolation,
        ShieldStateCode::MismatchedSender => ShieldCode::MismatchedSender,
    };
    Some(MessageShield { colour, code })
}

fn thread_root_of_content(content: &serde_json::Value) -> Option<OwnedEventId> {
    let relates_to = content.get("m.relates_to")?;
    (relates_to.get("rel_type")?.as_str()? == "m.thread")
        .then(|| relates_to.get("event_id")?.as_str()?.try_into().ok())
        .flatten()
}

/// Names and avatars as of the transaction, each read once however many
/// items show it. Remembers which item each was read for, as that item reads
/// differently once the profile changes.
struct StoredProfiles<'a> {
    tx: &'a ReadTx<'a>,
    room_id: OwnedRoomId,
    read: RefCell<HashMap<OwnedUserId, Option<Profile>>>,
    shown_on: RefCell<Option<ItemId>>,
    shown: RefCell<HashMap<OwnedUserId, BTreeSet<ItemId>>>,
}

impl<'a> StoredProfiles<'a> {
    fn new(tx: &'a ReadTx<'a>, room_id: &RoomId) -> Self {
        Self {
            tx,
            room_id: room_id.to_owned(),
            read: RefCell::default(),
            shown_on: RefCell::default(),
            shown: RefCell::default(),
        }
    }

    /// The profiles asked for from now on show on `item`.
    fn show_on(&self, item: &ItemId) {
        *self.shown_on.borrow_mut() = Some(item.clone());
    }

    /// Whose profile was read, with the items it was read for.
    fn into_shown(self) -> HashMap<OwnedUserId, BTreeSet<ItemId>> {
        self.shown.into_inner()
    }

    fn stored(&self, user_id: &UserId) -> Option<Profile> {
        let member = self.tx.member(&self.room_id, user_id).ok()??;
        Some(Profile {
            display_name: member.display_name,
            avatar_url: member.avatar.map(|avatar| avatar.to_string()),
        })
    }
}

impl Profiles for StoredProfiles<'_> {
    fn profile(&self, user_id: &UserId) -> Option<Profile> {
        if let Some(item) = &*self.shown_on.borrow() {
            let mut shown = self.shown.borrow_mut();
            let items = shown.entry(user_id.to_owned()).or_default();
            items.insert(item.clone());
        }
        if let Some(read) = self.read.borrow().get(user_id) {
            return read.clone();
        }
        let profile = self.stored(user_id);
        self.read
            .borrow_mut()
            .insert(user_id.to_owned(), profile.clone());
        profile
    }
}

struct Details<'a> {
    core: &'a RoomCore,
    entry: &'a Entry,
    profiles: &'a StoredProfiles<'a>,
}

impl ItemDetails for Details<'_> {
    fn reply_details(&self, event_id: &str) -> ChatReplyDetailsData {
        if let Ok(target) = EventId::parse(event_id)
            && self.core.known.contains(&target)
        {
            return match self.core.item(&target) {
                Some(item) => ChatReplyDetailsData::Ready {
                    preview: Box::new(thread_event_preview(&item, self.profiles)),
                },
                None => ChatReplyDetailsData::Error,
            };
        }
        match self.core.reply_fetches.get(event_id) {
            Some(ReplyFetch::Pending) => ChatReplyDetailsData::Pending,
            Some(ReplyFetch::Failed) => ChatReplyDetailsData::Error,
            None => ChatReplyDetailsData::Unavailable,
        }
    }

    fn thread_summary(&self, event_id: &EventId) -> Option<ChatThreadSummaryData> {
        if self.entry.is_thread() {
            return None;
        }
        self.core.summaries.get(event_id).cloned()
    }

    fn read_receipts(&self, event_id: &EventId) -> Vec<ChatReadReceiptData> {
        self.entry
            .placed_receipts
            .get(event_id)
            .cloned()
            .unwrap_or_default()
    }
}

/// Revealed of the stored past.
#[derive(Default)]
pub(super) struct Revealed {
    pub(super) any_shows: bool,
    pub(super) end: OlderEnd,
    /// What came into view without its key.
    pub(super) lacking: Vec<Raw<EncryptedEvent>>,
}

fn lacking_keys(events: &[StoredEvent]) -> Vec<Raw<EncryptedEvent>> {
    events
        .iter()
        .filter(|event| is_undecrypted(event))
        .map(|event| event.raw.clone().cast_unchecked::<EncryptedEvent>())
        .collect()
}
