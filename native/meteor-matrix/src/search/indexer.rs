//! The search index of the messages of encrypted rooms, whose text the
//! homeserver cannot search. Each account has its own, inside its store
//! directory so that everything that removes the store removes the index. It
//! is not encrypted: it holds no more than the store next to it, which keeps
//! decrypted events unencrypted too.
//!
//! The index only holds what can be derived from its [`IndexSource`], and
//! whether and how a message is in it is worked out from the current state of
//! that message and its edits rather than from the order events arrive in.
//! History paginated backwards, edits older than the messages they replace and
//! late decryption thus all end up the same. Losing the index only costs
//! reading the store again.
//!
//! The index learns of changes from three places:
//! - The [`IndexInbox`], in which whoever writes events notes which ones: what
//!   sync or pagination brought in. What got decrypted later on is noted from
//!   [`Security::events_decrypted`].
//! - Once per session, the ordered history from its newest chunk back to the
//!   newest event it read last time, and all of it the first time or when that
//!   event is not where it was: messages that reached the store while nothing
//!   was indexing, and history stored before the index existed. A read that
//!   gets interrupted goes on where it stopped.
//! - Events that could not be decrypted when last seen, which are looked at
//!   again on that same occasion.
//!
//! What the store does not hold yet comes from the server, see
//! [`super::backfill`].
//!
//! A search first runs the steps a room still has outstanding, so it never
//! depends on how far indexing in the background has got. It can be cancelled
//! at any point, so a step only counts as done once its batch is committed,
//! and doing one again changes nothing.
//!
//! [`Security::events_decrypted`]: crate::crypto::Security::events_decrypted

use super::inbox::IndexInbox;
use super::index::{
    HitPosition, IndexChange, IndexHit, IndexProgress, InterruptedRead, MessageIndex, ReadPosition,
    RoomHit,
};
use super::source::{
    ChunkContent, EventEffect, IndexSource, MessageState, SourceError, SourceEvent, SourcePage,
};
use crate::crypto::DecryptedEvents;
use meteor_dto::{SearchIndexCoverageData, SyncState};
use meteor_net::NetError;
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    path::Path,
    sync::Arc,
};
use tokio::sync::{Mutex, Notify, broadcast, watch};

/// Why indexing a room did not get through. Nothing depends on the difference
/// but the log.
#[derive(Debug, thiserror::Error)]
pub(super) enum IndexingError {
    #[error("{0}")]
    Source(#[from] SourceError),
    #[error("index: {0}")]
    Index(#[from] tantivy::TantivyError),
    #[error("index worker: {0}")]
    Worker(#[from] tokio::task::JoinError),
    #[error("the server's page leads back to where the walk has been")]
    WalkStalled,
}

impl IndexingError {
    pub(super) fn net(&self) -> Option<&NetError> {
        match self {
            Self::Source(SourceError::Net(error)) => Some(error),
            _ => None,
        }
    }
}

/// One account's index and how far it got.
pub(super) struct AccountSearchIndex {
    pub(super) index: Arc<MessageIndex>,
    pub(super) source: Arc<dyn IndexSource>,
    inbox: Arc<IndexInbox>,
    /// Keeps indexing to one room's step at a time.
    pub(super) state: Mutex<IndexingState>,
    /// Held through a commit, which goes on when the search that asked for it
    /// is cancelled and must not overtake a newer batch.
    pub(super) commit_turn: Arc<Mutex<()>>,
    /// Tells the backfill that a room may have become worth working on.
    pub(super) backfill_wake: Notify,
    /// The room the backfill is at, the one last searched in, and that one
    /// again until the backfill took note of it. Plain locks, as none is held
    /// across anything.
    pub(super) backfilling: parking_lot::Mutex<Option<OwnedRoomId>>,
    pub(super) searched: parking_lot::Mutex<Option<OwnedRoomId>>,
    pub(super) searched_anew: parking_lot::Mutex<Option<OwnedRoomId>>,
    /// Rooms that the index now reaches further back in, for the search page,
    /// whose note on that would otherwise wait for the backfill's next page.
    pub(super) coverage_changed: parking_lot::Mutex<BTreeSet<OwnedRoomId>>,
    /// Rooms whose history a read of the store found complete or no longer
    /// complete, which the backfill hears nothing of if it is not at them: a
    /// room complete already is none of its work.
    pub(super) completeness_changed: parking_lot::Mutex<BTreeSet<OwnedRoomId>>,
    pub(super) coverage_wake: Notify,
    /// Counts how often the backfill stopped to wait, as what it does not do
    /// leaves nothing else to wait for.
    #[cfg(test)]
    pub(super) backfill_rests: watch::Sender<u64>,
}

pub(super) struct IndexingState {
    pub(super) progress: IndexProgress,
    store_reads: StoreReads,
    walk_trails: WalkTrails,
}

impl IndexingState {
    /// The gaps of the room changed, in what a read found as much as in what
    /// an interrupted one went past.
    fn room_changed(&mut self, room_id: &RoomId) {
        self.store_reads.room_changed(room_id);
        if let Some(progress) = self.progress.rooms.get_mut(room_id.as_str()) {
            progress.interrupted_read = None;
        }
    }
}

/// The tokens the walk under way in each room has been at this session. A
/// server that hands one of them out again would have the walk go round for
/// good, be it by answering a page with the token it was asked with or by a
/// longer way back. A session knows nothing of the trail of the one before,
/// which costs it one round at most.
#[derive(Default)]
struct WalkTrails {
    rooms: HashMap<OwnedRoomId, WalkTrail>,
}

#[derive(Default)]
struct WalkTrail {
    gap: String,
    been_at: HashSet<String>,
}

impl WalkTrails {
    /// Whether `next` is new to the walk of `gap` that a page asked for
    /// `from` gave it.
    fn leads_on(&mut self, room_id: &RoomId, gap: &str, from: Option<&str>, next: &str) -> bool {
        let trail = self.rooms.entry(room_id.to_owned()).or_default();
        if trail.gap != gap {
            *trail = WalkTrail {
                gap: gap.to_owned(),
                been_at: HashSet::new(),
            };
        }
        trail.been_at.extend(from.map(str::to_owned));
        trail.been_at.insert(next.to_owned())
    }

    fn walk_ended(&mut self, room_id: &RoomId) {
        self.rooms.remove(room_id);
    }
}

/// Which rooms' stores were read this session, and what has made a read out
/// of date since. Reads of a room overlap, and a read or a page begun before
/// the room got a gap knows nothing of it, so what it says of the room as a
/// whole only counts if it is still of the [`StoreVersion`] it began at.
/// Whoever changes that goes on to read again.
#[derive(Default)]
struct StoreReads {
    read: HashSet<OwnedRoomId>,
    forgotten: u64,
    changes: HashMap<OwnedRoomId, u64>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct StoreVersion {
    forgotten: u64,
    changes: u64,
}

impl StoreReads {
    fn version(&self, room_id: &RoomId) -> StoreVersion {
        StoreVersion {
            forgotten: self.forgotten,
            changes: self.changes.get(room_id).copied().unwrap_or_default(),
        }
    }

    /// Whether a read begun at `version` has anything left to say: the room
    /// has not changed since, and no read of that version has finished.
    fn is_wanted(&self, room_id: &RoomId, version: StoreVersion) -> bool {
        self.version(room_id) == version && !self.read.contains(room_id)
    }

    fn room_changed(&mut self, room_id: &RoomId) {
        self.read.remove(room_id);
        *self.changes.entry(room_id.to_owned()).or_default() += 1;
    }

    fn forget(&mut self) {
        self.read.clear();
        self.forgotten += 1;
    }
}

impl AccountSearchIndex {
    /// Opens the index at `path`. An index that cannot be read any more,
    /// because its files are damaged or of another format, is started over. One
    /// that is merely locked is in use, which only leaves this session
    /// without it.
    pub(super) fn open(
        path: &Path,
        source: Arc<dyn IndexSource>,
        inbox: Arc<IndexInbox>,
    ) -> Result<Self, tantivy::TantivyError> {
        let index = MessageIndex::open(path).or_else(|error| {
            if matches!(error, tantivy::TantivyError::LockFailure(..)) {
                return Err(error);
            }
            eprintln!("meteor: starting the search index over: {error}");
            match std::fs::remove_dir_all(path) {
                Ok(()) => {}
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(error.into()),
            }
            MessageIndex::open(path)
        })?;
        let progress = index.read_progress();
        Ok(Self {
            index: Arc::new(index),
            source,
            inbox,
            state: Mutex::new(IndexingState {
                progress,
                store_reads: StoreReads::default(),
                walk_trails: WalkTrails::default(),
            }),
            commit_turn: Arc::default(),
            backfill_wake: Notify::new(),
            backfilling: parking_lot::Mutex::default(),
            searched: parking_lot::Mutex::default(),
            searched_anew: parking_lot::Mutex::default(),
            coverage_changed: parking_lot::Mutex::default(),
            completeness_changed: parking_lot::Mutex::default(),
            coverage_wake: Notify::new(),
            #[cfg(test)]
            backfill_rests: watch::channel(0).0,
        })
    }

    /// Runs the outstanding indexing steps of the room, one store chunk per
    /// turn of the lock so that a search of another room gets its turn.
    pub(super) async fn catch_up(&self, room_id: &RoomId) -> Result<(), IndexingError> {
        self.index_notes(room_id).await?;
        self.read_store(room_id).await
    }

    /// The lock goes first: a search finding no notes here must be able to
    /// rely on what they told being in the index.
    async fn index_notes(&self, room_id: &RoomId) -> Result<(), IndexingError> {
        let mut state = self.state.lock().await;
        let Some(notes) = self.inbox.take_room(room_id) else {
            return Ok(());
        };
        let ids = notes.events.iter().cloned().collect();
        let events = self.source.events(room_id, ids).await?;
        let before = state.progress.rooms.get(room_id.as_str()).cloned();
        self.index_events(&mut state, room_id, &events).await?;
        if notes.gap_added {
            state.room_changed(room_id);
        }
        if state.progress.rooms.get(room_id.as_str()) != before.as_ref() {
            self.save_progress(&state).await?;
        }
        notes.done();
        Ok(())
    }

    /// Has everything looked at again that could not be decrypted when it was
    /// indexed.
    async fn note_undecrypted(&self) {
        let state = self.state.lock().await;
        for (room, progress) in &state.progress.rooms {
            let Ok(room_id) = RoomId::parse(room) else {
                continue;
            };
            let undecrypted = progress.undecrypted.iter();
            let events = undecrypted.filter_map(|id| EventId::parse(id).ok());
            self.inbox.note_events(&room_id, events);
        }
    }

    /// `events` less the messages that are in the index already. Going through
    /// history again, as resuming a backfill does, then costs one query per
    /// batch. Whatever changes a message is an event of its own and stays.
    pub(super) async fn without_indexed_messages(
        &self,
        room_id: &RoomId,
        events: Vec<SourceEvent>,
    ) -> Result<Vec<SourceEvent>, IndexingError> {
        let is_message = |event: &SourceEvent| event.effect == EventEffect::Message;
        let message_ids: Vec<String> = events
            .iter()
            .filter(|event| is_message(event))
            .map(|event| event.event_id.to_string())
            .collect();
        let index = self.index.clone();
        let room = room_id.to_string();
        let indexed =
            tokio::task::spawn_blocking(move || index.indexed_messages(&room, &message_ids))
                .await??;
        Ok(events
            .into_iter()
            .filter(|event| !is_message(event) || !indexed.contains(event.event_id.as_str()))
            .collect())
    }

    async fn read_store(&self, room_id: &RoomId) -> Result<(), IndexingError> {
        let (version, stop_at, interrupted) = {
            let mut state = self.state.lock().await;
            if state.store_reads.read.contains(room_id) {
                return Ok(());
            }
            let version = state.store_reads.version(room_id);
            self.index_undecrypted(&mut state, room_id).await?;
            let progress = state.progress.rooms.get(room_id.as_str());
            // Reading only what is new would not show the gaps of a room this
            // knows nothing about yet.
            let knows_its_gaps = progress.is_some_and(|progress| {
                progress.history_complete || !progress.history_walks.is_empty()
            });
            (
                version,
                progress
                    .filter(|_| knows_its_gaps)
                    .and_then(|progress| progress.newest_read.clone()),
                progress.and_then(|progress| progress.interrupted_read.clone()),
            )
        };

        let mut chunk = self.source.newest_chunk(room_id).await?;
        let mut newest = None;
        let mut read_it_all = true;
        while let Some(current) = chunk {
            let identifier = current.id;
            let mut read_before = false;
            let mut joins_interrupted_read = false;
            let mut finished = None;
            match current.content {
                ChunkContent::Events(events) => {
                    newest = newest.or_else(|| newest_position(identifier, &events));
                    finished = newest_position(identifier, &events);
                    read_before = stop_at
                        .as_ref()
                        .is_some_and(|position| is_at(position, identifier, &events));
                    joins_interrupted_read = interrupted
                        .as_ref()
                        .is_some_and(|read| is_at(&read.newest, identifier, &events));
                    let mut state = self.state.lock().await;
                    self.index_events(&mut state, room_id, &events).await?;
                }
                ChunkContent::Gap(gap) => {
                    let mut state = self.state.lock().await;
                    let progress = state.progress.rooms.entry(room_id.to_string()).or_default();
                    progress.add_gap(gap);
                }
            }
            if read_before {
                read_it_all = false;
                break;
            }
            let mut resumed_at = None;
            if joins_interrupted_read && let Some(read) = &interrupted {
                resumed_at = self.chunk_at(room_id, &read.reached).await?;
            }
            finished = resumed_at
                .and(interrupted.as_ref().map(|read| read.reached.clone()))
                .or(finished);
            let before = resumed_at.unwrap_or(identifier);
            if let (Some(newest), Some(reached)) = (newest.clone(), finished) {
                let mut state = self.state.lock().await;
                if !state.store_reads.is_wanted(room_id, version) {
                    return Ok(());
                }
                state
                    .progress
                    .rooms
                    .entry(room_id.to_string())
                    .or_default()
                    .interrupted_read = Some(InterruptedRead { newest, reached });
                self.save_progress(&state).await?;
            }
            chunk = self.source.chunk_before(room_id, before).await?;
        }

        let mut state = self.state.lock().await;
        if !state.store_reads.is_wanted(room_id, version) {
            return Ok(());
        }
        state.store_reads.read.insert(room_id.to_owned());
        let progress = state.progress.rooms.entry(room_id.to_string()).or_default();
        // Events with no gap below them start the room.
        let reached_the_start = read_it_all && newest.is_some();
        progress.newest_read = newest;
        progress.interrupted_read = None;
        let was_complete = progress.history_complete;
        progress.history_complete =
            progress.history_walks.is_empty() && (progress.history_complete || reached_the_start);
        let completeness_changed = progress.history_complete != was_complete;
        let has_walks = !progress.history_walks.is_empty();
        // Before the save: coverage is told from what is held here, which a
        // failed save leaves changed, and no later read would see a change.
        if completeness_changed {
            self.completeness_changed.lock().insert(room_id.to_owned());
            self.coverage_wake.notify_one();
        }
        self.save_progress(&state).await?;
        if has_walks {
            self.backfill_wake.notify_one();
        }
        Ok(())
    }

    /// The chunk `position` names if `position` still holds, which only the
    /// event can tell, see [`ReadPosition`].
    async fn chunk_at(
        &self,
        room_id: &RoomId,
        position: &ReadPosition,
    ) -> Result<Option<u64>, IndexingError> {
        let Ok(event_id) = EventId::parse(&position.event_id) else {
            return Ok(None);
        };
        let chunk = self.source.chunk_of(room_id, event_id).await?;
        Ok(chunk.filter(|chunk| *chunk == position.chunk))
    }

    /// Events can be decrypted while nothing is indexing, and then no note
    /// tells of them.
    async fn index_undecrypted(
        &self,
        state: &mut IndexingState,
        room_id: &RoomId,
    ) -> Result<(), IndexingError> {
        let Some(progress) = state.progress.rooms.get(room_id.as_str()) else {
            return Ok(());
        };
        let undecrypted = progress.undecrypted.clone();
        let parsed = undecrypted
            .iter()
            .filter_map(|id| EventId::parse(id).ok())
            .collect();
        let events = self.source.events(room_id, parsed).await?;
        let still_waiting: HashSet<&str> = events
            .iter()
            .filter(|event| event.effect == EventEffect::Undecrypted)
            .map(|event| event.event_id.as_str())
            .collect();
        let settled: HashSet<String> = undecrypted
            .into_iter()
            .filter(|id| !still_waiting.contains(id.as_str()))
            .collect();
        self.index_events(state, room_id, &events).await?;
        if let Some(progress) = state.progress.rooms.get_mut(room_id.as_str()) {
            progress.undecrypted.retain(|id| !settled.contains(id));
        }
        Ok(())
    }

    async fn index_events(
        &self,
        state: &mut IndexingState,
        room_id: &RoomId,
        events: &[SourceEvent],
    ) -> Result<(), IndexingError> {
        let mut undecrypted = Vec::new();
        let mut decrypted = Vec::new();
        let mut affected = BTreeSet::new();
        let mut taken_away = BTreeSet::new();
        for event in events {
            match &event.effect {
                EventEffect::Undecrypted => {
                    undecrypted.push(event.event_id.to_string());
                    continue;
                }
                EventEffect::Message => {
                    affected.insert(event.event_id.clone());
                }
                EventEffect::Replaces(message) => {
                    affected.insert(message.clone());
                }
                EventEffect::Redacts(target) => {
                    affected.insert(target.clone());
                    taken_away.insert(target.clone());
                }
                EventEffect::None => {}
            }
            decrypted.push(event.event_id.as_str());
        }
        for target in &taken_away {
            affected.extend(self.message_edited_by(room_id, target).await?);
        }
        let changes = self.changes_to(room_id, affected, &taken_away).await?;
        if !undecrypted.is_empty() {
            state
                .progress
                .rooms
                .entry(room_id.to_string())
                .or_default()
                .undecrypted
                .extend(undecrypted);
        }
        let oldest = changes.iter().filter_map(IndexChange::timestamp).min();
        if !changes.is_empty() {
            self.commit(changes).await?;
        }
        let reached_before;
        if let Some(progress) = state.progress.rooms.get_mut(room_id.as_str()) {
            for event_id in decrypted {
                progress.undecrypted.remove(event_id);
            }
            reached_before = progress.oldest_indexed;
            progress.oldest_indexed = progress.oldest_indexed.into_iter().chain(oldest).min();
        } else {
            reached_before = None;
            if oldest.is_some() {
                state
                    .progress
                    .rooms
                    .entry(room_id.to_string())
                    .or_default()
                    .oldest_indexed = oldest;
            }
        }
        let reached = state
            .progress
            .rooms
            .get(room_id.as_str())
            .and_then(|progress| progress.oldest_indexed);
        if reached != reached_before {
            self.coverage_changed.lock().insert(room_id.to_owned());
            self.coverage_wake.notify_one();
        }
        Ok(())
    }

    /// What the index should hold of `messages`, going by the source. A message
    /// it does not hold has nothing to go on yet, unless a redaction names it.
    async fn changes_to(
        &self,
        room_id: &RoomId,
        messages: BTreeSet<OwnedEventId>,
        taken_away: &BTreeSet<OwnedEventId>,
    ) -> Result<Vec<IndexChange>, IndexingError> {
        if messages.is_empty() {
            return Ok(Vec::new());
        }
        let ids = messages.iter().cloned().collect();
        let states: BTreeMap<_, _> = self
            .source
            .messages(room_id, ids)
            .await?
            .into_iter()
            .collect();
        let room = room_id.to_string();
        let change_to = |message: &OwnedEventId| {
            let event_id = message.to_string();
            let room_id = room.clone();
            match states.get(message) {
                Some(MessageState::Undecrypted) => None,
                Some(MessageState::Readable {
                    timestamp,
                    texts,
                    edits,
                }) => Some(IndexChange::Upsert {
                    event_id,
                    room_id,
                    timestamp: *timestamp,
                    texts: texts.clone(),
                    edits: edits.clone(),
                }),
                Some(MessageState::Gone) => Some(IndexChange::Remove { event_id, room_id }),
                None if taken_away.contains(message) => {
                    Some(IndexChange::Remove { event_id, room_id })
                }
                None => None,
            }
        };
        Ok(messages.iter().filter_map(change_to).collect())
    }

    async fn commit(&self, changes: Vec<IndexChange>) -> Result<(), IndexingError> {
        let turn = self.commit_turn.clone().lock_owned().await;
        let index = self.index.clone();
        tokio::task::spawn_blocking(move || {
            let _turn = turn;
            index.apply(changes)
        })
        .await??;
        Ok(())
    }

    async fn message_edited_by(
        &self,
        room_id: &RoomId,
        edit_id: &EventId,
    ) -> Result<Option<OwnedEventId>, IndexingError> {
        let index = self.index.clone();
        let room = room_id.to_string();
        let edit_id = edit_id.to_string();
        let edited =
            tokio::task::spawn_blocking(move || index.message_edited_by(&room, &edit_id)).await??;
        Ok(edited.and_then(|event_id| EventId::parse(event_id).ok()))
    }

    pub(super) async fn save_progress(&self, state: &IndexingState) -> Result<(), IndexingError> {
        let index = self.index.clone();
        let progress = state.progress.clone();
        tokio::task::spawn_blocking(move || index.write_progress(&progress))
            .await?
            .map_err(|error| IndexingError::Index(error.into()))
    }

    pub(super) async fn forget_store_reads(&self) {
        self.state.lock().await.store_reads.forget();
    }

    /// What the store has to still be at for a page asked for now to tell
    /// anything of the room as a whole, see [`StoreReads`].
    pub(super) async fn store_version(&self, room_id: &RoomId) -> StoreVersion {
        self.state.lock().await.store_reads.version(room_id)
    }

    /// The token of the next page of the room: `Some(None)` for its latest
    /// messages, and `None` if it has all of its history.
    pub(super) async fn next_history_page(&self, room_id: &RoomId) -> Option<Option<String>> {
        let state = self.state.lock().await;
        let progress = state.progress.rooms.get(room_id.as_str());
        if progress.is_some_and(|progress| progress.history_complete) {
            return None;
        }
        Some(
            progress
                .and_then(|progress| progress.next_page_from())
                .map(str::to_owned),
        )
    }

    /// Indexes a page fetched `from` a token, the source having stored it on
    /// the way, and moves the room's walk along if it still is where the page
    /// starts. Only a store unchanged since `asked_at` lets the end of the
    /// walk finish the room: a gap that came up meanwhile is no walk of it.
    /// A page that leads to where the walk has been is indexed, and fails
    /// with the walk left where it is: the room's start it is not.
    pub(super) async fn take_history_page(
        &self,
        room_id: &RoomId,
        from: Option<String>,
        page: SourcePage,
        asked_at: StoreVersion,
    ) -> Result<(), IndexingError> {
        let ids = page
            .events
            .iter()
            .map(|event| event.event_id.clone())
            .filter(|event_id| !page.placed.contains(event_id))
            .collect();
        let joins_the_store = from.is_some() && self.source.any_in_order(room_id, ids).await?;
        let new = self.without_indexed_messages(room_id, page.events).await?;

        let mut state = self.state.lock().await;
        let state = &mut *state;
        self.index_events(state, room_id, &new).await?;
        let store_changed = state.store_reads.version(room_id) != asked_at;
        let progress = state.progress.rooms.entry(room_id.to_string()).or_default();
        if progress.next_page_from() != from.as_deref() {
            return self.save_progress(state).await;
        }
        if page.end.is_none() || joins_the_store {
            state.walk_trails.walk_ended(room_id);
        }
        match page.end {
            None if store_changed => {
                progress.finish_walk();
                state.room_changed(room_id);
            }
            None => progress.reached_the_start(),
            Some(_) if joins_the_store => {
                progress.finish_walk();
                // Paginating a timeline moves gaps, so there may be one below
                // these events that no read has seen.
                progress.newest_read = None;
                state.room_changed(room_id);
            }
            Some(next) => {
                let walks = progress.history_walks.first();
                let gap = walks.map_or(next.as_str(), |walk| walk.gap.as_str());
                let trails = &mut state.walk_trails;
                if !trails.leads_on(room_id, gap, from.as_deref(), &next) {
                    self.save_progress(state).await?;
                    return Err(IndexingError::WalkStalled);
                }
                progress.continue_walk(next);
            }
        }
        self.save_progress(state).await
    }

    /// Makes the room the backfill's next one, and tries it again if it
    /// failed: the user is looking for something in its history right now.
    pub(super) fn prefer_for_backfill(&self, room_id: &RoomId) {
        *self.searched.lock() = Some(room_id.to_owned());
        *self.searched_anew.lock() = Some(room_id.to_owned());
        self.backfill_wake.notify_one();
    }

    /// How much of the history of the room a search goes through.
    pub(super) async fn coverage(&self, room_id: &RoomId) -> SearchIndexCoverageData {
        let state = self.state.lock().await;
        let progress = state.progress.rooms.get(room_id.as_str());
        SearchIndexCoverageData {
            oldest_indexed: progress.and_then(|progress| progress.oldest_indexed),
            history_complete: progress.is_some_and(|progress| progress.history_complete),
            backfilling: self.backfilling.lock().as_deref() == Some(room_id),
        }
    }

    /// See [`MessageIndex::search`].
    pub(super) async fn search(
        &self,
        room_id: &RoomId,
        groups: Arc<Vec<Vec<String>>>,
        position: Option<HitPosition>,
        limit: usize,
    ) -> Result<Vec<IndexHit>, IndexingError> {
        let index = self.index.clone();
        let room_id = room_id.to_string();
        let hits = tokio::task::spawn_blocking(move || {
            index.search(&room_id, &groups, position.as_ref(), limit)
        })
        .await??;
        Ok(hits)
    }

    /// See [`MessageIndex::search_rooms`].
    pub(super) async fn search_rooms(
        &self,
        room_ids: Arc<Vec<String>>,
        groups: Arc<Vec<Vec<String>>>,
        position: Option<HitPosition>,
        limit: usize,
    ) -> Result<Vec<RoomHit>, IndexingError> {
        let index = self.index.clone();
        let hits = tokio::task::spawn_blocking(move || {
            index.search_rooms(&room_ids, &groups, position.as_ref(), limit)
        })
        .await??;
        Ok(hits)
    }
}

fn newest_position(chunk: u64, events: &[SourceEvent]) -> Option<ReadPosition> {
    let event = events.last()?;
    Some(ReadPosition {
        chunk,
        event_id: event.event_id.to_string(),
    })
}

fn is_at(position: &ReadPosition, chunk: u64, events: &[SourceEvent]) -> bool {
    position.chunk == chunk
        && events
            .iter()
            .any(|event| event.event_id == position.event_id)
}

/// Indexes what the inbox tells of for as long as sync runs. Rooms that fail
/// keep their notes for the next time something arrives.
pub(super) async fn follow_changes(
    index: &AccountSearchIndex,
    inbox: &IndexInbox,
    sync_states: watch::Receiver<SyncState>,
    decrypted: broadcast::Receiver<DecryptedEvents>,
) {
    tokio::select! {
        () = index_what_the_inbox_tells(index, inbox, sync_states) => {}
        () = note_decrypted_events(index, inbox, decrypted) => {}
    }
}

/// On its own beside the indexing, which takes long enough to fall behind.
pub(super) async fn note_decrypted_events(
    index: &AccountSearchIndex,
    inbox: &IndexInbox,
    mut decrypted: broadcast::Receiver<DecryptedEvents>,
) {
    loop {
        match decrypted.recv().await {
            Ok(events) => inbox.note_events(&events.room_id, events.event_ids),
            Err(broadcast::error::RecvError::Lagged(_)) => index.note_undecrypted().await,
            Err(broadcast::error::RecvError::Closed) => return,
        }
    }
}

async fn index_what_the_inbox_tells(
    index: &AccountSearchIndex,
    inbox: &IndexInbox,
    mut sync_states: watch::Receiver<SyncState>,
) {
    catch_up_encrypted_rooms(index).await;
    loop {
        tokio::select! {
            () = inbox.arrived() => {
                for room_id in inbox.rooms() {
                    catch_up_if_encrypted(&room_id, index, inbox).await;
                }
            }
            changed = sync_states.changed() => {
                if changed.is_err() {
                    break;
                }
                // Catching up after a time offline leaves history out of the
                // store, which only reading it shows.
                if super::backfill::sync_is_up(&mut sync_states) {
                    index.forget_store_reads().await;
                    catch_up_encrypted_rooms(index).await;
                }
            }
        }
    }
}

async fn catch_up_if_encrypted(room_id: &RoomId, index: &AccountSearchIndex, inbox: &IndexInbox) {
    match index.source.is_encrypted(room_id).await {
        Ok(true) => catch_up(room_id, index).await,
        // Should it turn encrypted, the first read of its store takes all of
        // this in.
        Ok(false) => {
            if let Some(notes) = inbox.take_room(room_id) {
                notes.done();
            }
        }
        Err(error) => eprintln!("meteor: indexing {room_id} failed: {error}"),
    }
}

async fn catch_up_encrypted_rooms(index: &AccountSearchIndex) {
    match index.source.encrypted_rooms().await {
        Ok(rooms) => {
            for room in rooms {
                catch_up(&room.room_id, index).await;
            }
        }
        Err(error) => eprintln!("meteor: listing the rooms to index failed: {error}"),
    }
}

async fn catch_up(room_id: &RoomId, index: &AccountSearchIndex) {
    if let Err(error) = index.catch_up(room_id).await {
        eprintln!("meteor: indexing {room_id} failed: {error}");
    }
}
