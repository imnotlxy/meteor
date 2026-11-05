//! A search index of the messages of encrypted rooms, whose text the
//! homeserver cannot search. Each account has its own, inside its store
//! directory so that everything that removes the store removes the index. It
//! is not encrypted: it holds no more than the event cache next to it, which
//! keeps decrypted events unencrypted too.
//!
//! The index only holds what can be derived from the event cache, and whether
//! and how a message is in it is worked out from the cache's current state of
//! that message and its edits rather than from the order events arrive in.
//! History paginated backwards, edits older than the messages they replace and
//! late decryption thus all end up the same. Losing the index only costs
//! reading the cache again.
//!
//! The cache tells which room changed, not what changed in it, and the index
//! learns of changes from three places:
//! - After an update, the events in memory it did not look at yet. Whatever
//!   sync or pagination brings in is there.
//! - Once per session, the store from its newest chunk back to the newest
//!   event it read last time, and all of it the first time or when that event
//!   is not where it was: messages that reached the cache while nothing was
//!   indexing, and history cached before the index existed.
//! - Events that could not be decrypted when last seen, which are looked at
//!   again on that same occasion if they left memory in the meantime.
//!
//! A search first runs the steps a room still has outstanding, so it never
//! depends on how far indexing in the background has got. It can be cancelled
//! at any point, so a step only counts as done once its batch is committed,
//! and doing one again changes nothing.

mod analyzer;
mod index;
#[cfg(test)]
mod tests;

pub(in crate::client) use analyzer::query_groups;
pub(in crate::client) use index::{HitPosition, IndexHit};

use crate::client::session::{
    layout::AccountDir,
    registry::{Session, SessionLocal},
    tasks::SessionTasks,
};
use index::{IndexChange, IndexProgress, MessageIndex, ReadPosition};
use matrix_sdk::{
    Client, Room,
    deserialized_responses::TimelineEvent,
    event_cache::{EventCacheError, RoomEventCache},
    linked_chunk::{ChunkContent, ChunkIdentifier, LinkedChunkId, RawChunk},
    ruma::{
        EventId, OwnedEventId, OwnedRoomId, RoomId, UserId,
        events::{AnySyncTimelineEvent, relation::RelationType},
        serde::Raw,
    },
};
use serde::Deserialize;
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    path::Path,
    sync::Arc,
};
use tokio::sync::{Mutex, OnceCell, broadcast::error::RecvError};

use super::timeline::projection::search_result_to_chat_message;
use matrix_sdk_base::event_cache::{
    Gap,
    store::{EventCacheStoreLockGuard, EventCacheStoreLockState},
};

type OpenedIndex = OnceCell<Option<Arc<AccountSearchIndex>>>;

/// Opened by the first of the indexer and a search to need it.
static ACCOUNT_INDEX: SessionLocal<Arc<OpenedIndex>> = SessionLocal::new(Default::default);

/// Why indexing a room did not get through. Nothing depends on the difference
/// but the log.
#[derive(Debug)]
pub(in crate::client) enum IndexingError {
    Cache(EventCacheError),
    Store(String),
    Index(tantivy::TantivyError),
    Worker(tokio::task::JoinError),
}

impl std::fmt::Display for IndexingError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Cache(error) => write!(formatter, "event cache: {error}"),
            Self::Store(error) => write!(formatter, "event cache store: {error}"),
            Self::Index(error) => write!(formatter, "index: {error}"),
            Self::Worker(error) => write!(formatter, "index worker: {error}"),
        }
    }
}

impl From<EventCacheError> for IndexingError {
    fn from(error: EventCacheError) -> Self {
        Self::Cache(error)
    }
}

impl From<tantivy::TantivyError> for IndexingError {
    fn from(error: tantivy::TantivyError) -> Self {
        Self::Index(error)
    }
}

impl From<tokio::task::JoinError> for IndexingError {
    fn from(error: tokio::task::JoinError) -> Self {
        Self::Worker(error)
    }
}

/// What this session did for a room so far.
#[derive(Default)]
struct RoomSession {
    /// Events in memory that need no further look, which takes their batch
    /// being committed. Those that could not be decrypted stay out of it,
    /// which is what finds them once they can.
    seen: HashSet<OwnedEventId>,
    /// Whether the store was read this session.
    read_store: bool,
}

/// One account's index and how far it got.
pub(in crate::client) struct AccountSearchIndex {
    index: Arc<MessageIndex>,
    /// Keeps indexing to one room's step at a time.
    state: Mutex<IndexingState>,
    /// Held through a commit, which goes on when the search that asked for it
    /// is cancelled and must not overtake a newer batch.
    commit_turn: Arc<Mutex<()>>,
}

struct IndexingState {
    progress: IndexProgress,
    rooms: HashMap<OwnedRoomId, RoomSession>,
}

impl AccountSearchIndex {
    /// Opens the index at `path`. An index that cannot be read any more,
    /// because its files are damaged or of another format, is started over. One
    /// that is merely locked is in use, which only leaves this session
    /// without it.
    fn open(path: &Path) -> Result<Self, tantivy::TantivyError> {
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
            state: Mutex::new(IndexingState {
                progress,
                rooms: HashMap::new(),
            }),
            commit_turn: Arc::default(),
        })
    }

    /// Runs the outstanding indexing steps of `room`, one store chunk per
    /// turn of the lock so that a search of another room gets its turn.
    pub(in crate::client) async fn catch_up(&self, room: &Room) -> Result<(), IndexingError> {
        let (cache, _drop_handles) = room.event_cache().await?;
        self.index_events_in_memory(room, &cache).await?;
        self.read_store(room, &cache).await
    }

    async fn index_events_in_memory(
        &self,
        room: &Room,
        cache: &RoomEventCache,
    ) -> Result<(), IndexingError> {
        let mut state = self.state.lock().await;
        let mut unseen = Vec::new();
        let seen = &state
            .rooms
            .entry(room.room_id().to_owned())
            .or_default()
            .seen;
        cache
            .rfind_map_event_in_memory_by(|event| {
                if event.event_id().is_none_or(|id| !seen.contains(&id)) {
                    unseen.push(event.clone());
                }
                None::<()>
            })
            .await?;
        // Oldest first, which is the order events happened in.
        unseen.reverse();
        self.index_events(&mut state, room, cache, &unseen).await?;
        let seen_now = unseen
            .iter()
            .filter(|event| !event.kind.is_utd())
            .filter_map(TimelineEvent::event_id);
        state
            .rooms
            .entry(room.room_id().to_owned())
            .or_default()
            .seen
            .extend(seen_now);
        Ok(())
    }

    async fn read_store(&self, room: &Room, cache: &RoomEventCache) -> Result<(), IndexingError> {
        let room_id = room.room_id().to_owned();
        let stop_at = {
            let mut state = self.state.lock().await;
            if state.rooms.entry(room_id.clone()).or_default().read_store {
                return Ok(());
            }
            self.index_undecrypted(&mut state, room, cache).await?;
            state
                .progress
                .rooms
                .get(room_id.as_str())
                .and_then(|progress| progress.newest_read.clone())
        };

        let mut chunk = last_chunk(room).await?;
        let mut newest = None;
        while let Some(current) = chunk {
            let identifier = current.identifier;
            let mut read_before = false;
            if let ChunkContent::Items(events) = current.content {
                newest = newest.or_else(|| newest_position(identifier, &events));
                read_before = stop_at
                    .as_ref()
                    .is_some_and(|position| is_at(position, identifier, &events));
                let mut state = self.state.lock().await;
                self.index_events(&mut state, room, cache, &events).await?;
            }
            if read_before {
                break;
            }
            chunk = previous_chunk(room, identifier).await?;
        }

        let mut state = self.state.lock().await;
        state.rooms.entry(room_id.clone()).or_default().read_store = true;
        state
            .progress
            .rooms
            .entry(room_id.to_string())
            .or_default()
            .newest_read = newest;
        self.save_progress(&state).await
    }

    /// Events can be decrypted outside memory, where nothing reports them.
    async fn index_undecrypted(
        &self,
        state: &mut IndexingState,
        room: &Room,
        cache: &RoomEventCache,
    ) -> Result<(), IndexingError> {
        let Some(progress) = state.progress.rooms.get_mut(room.room_id().as_str()) else {
            return Ok(());
        };
        let undecrypted = progress.undecrypted.clone();
        let mut events = Vec::with_capacity(undecrypted.len());
        let mut settled = HashSet::new();
        for id in undecrypted {
            let found = match EventId::parse(&id) {
                Ok(event_id) => cache.find_event(&event_id).await?,
                Err(_) => None,
            };
            if found.as_ref().is_none_or(|event| !event.kind.is_utd()) {
                settled.insert(id);
            }
            events.extend(found);
        }
        self.index_events(state, room, cache, &events).await?;
        if let Some(progress) = state.progress.rooms.get_mut(room.room_id().as_str()) {
            progress.undecrypted.retain(|id| !settled.contains(id));
        }
        Ok(())
    }

    async fn index_events(
        &self,
        state: &mut IndexingState,
        room: &Room,
        cache: &RoomEventCache,
        events: &[TimelineEvent],
    ) -> Result<(), IndexingError> {
        let own_user_id = room.own_user_id();
        let mut changes = Vec::new();
        let mut undecrypted = Vec::new();
        for event in events {
            if event.kind.is_utd() {
                undecrypted.extend(event.event_id().map(|id| id.to_string()));
                continue;
            }
            let Some((message_id, kind)) = affected_message(event) else {
                continue;
            };
            let change = message_change(room, cache, own_user_id, &message_id).await?;
            match change {
                Some(change) => changes.push(change),
                None if kind == Affects::Redaction => changes.push(IndexChange::Remove {
                    event_id: message_id.to_string(),
                    room_id: room.room_id().to_string(),
                }),
                None => {}
            }
            if kind == Affects::Redaction
                && let Some(edited) = self.message_edited_by(room, &message_id).await?
            {
                changes.extend(message_change(room, cache, own_user_id, &edited).await?);
            }
        }
        if !undecrypted.is_empty() {
            let progress = state
                .progress
                .rooms
                .entry(room.room_id().to_string())
                .or_default();
            for event_id in undecrypted {
                if !progress.undecrypted.contains(&event_id) {
                    progress.undecrypted.push(event_id);
                }
            }
        }
        if changes.is_empty() {
            return Ok(());
        }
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
        room: &Room,
        edit_id: &EventId,
    ) -> Result<Option<OwnedEventId>, IndexingError> {
        let index = self.index.clone();
        let room_id = room.room_id().to_string();
        let edit_id = edit_id.to_string();
        let edited =
            tokio::task::spawn_blocking(move || index.message_edited_by(&room_id, &edit_id))
                .await??;
        Ok(edited.and_then(|event_id| EventId::parse(event_id).ok()))
    }

    async fn save_progress(&self, state: &IndexingState) -> Result<(), IndexingError> {
        let index = self.index.clone();
        let progress = state.progress.clone();
        tokio::task::spawn_blocking(move || index.write_progress(&progress))
            .await?
            .map_err(|error| IndexingError::Index(error.into()))
    }

    async fn forget_store_reads(&self) {
        for room in self.state.lock().await.rooms.values_mut() {
            room.read_store = false;
        }
    }

    /// See [`MessageIndex::search`].
    pub(in crate::client) async fn search(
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
}

async fn locked_store(room: &Room) -> Result<EventCacheStoreLockGuard, IndexingError> {
    let client = room.client();
    let state = client
        .event_cache_store()
        .lock()
        .await
        .map_err(store_error)?;
    // Being dirty only matters to what caches the store's contents in memory,
    // so it is left for the event cache to see.
    Ok(match state {
        EventCacheStoreLockState::Clean(store) | EventCacheStoreLockState::Dirty(store) => store,
    })
}

async fn last_chunk(room: &Room) -> Result<Option<Chunk>, IndexingError> {
    let (chunk, _) = locked_store(room)
        .await?
        .load_last_chunk(LinkedChunkId::Room(room.room_id()))
        .await
        .map_err(store_error)?;
    Ok(chunk)
}

async fn previous_chunk(
    room: &Room,
    before: ChunkIdentifier,
) -> Result<Option<Chunk>, IndexingError> {
    locked_store(room)
        .await?
        .load_previous_chunk(LinkedChunkId::Room(room.room_id()), before)
        .await
        .map_err(store_error)
}

type Chunk = RawChunk<TimelineEvent, Gap>;

fn newest_position(chunk: ChunkIdentifier, events: &[TimelineEvent]) -> Option<ReadPosition> {
    let event_id = events.iter().rev().find_map(TimelineEvent::event_id)?;
    Some(ReadPosition {
        chunk: chunk.index(),
        event_id: event_id.to_string(),
    })
}

fn is_at(position: &ReadPosition, chunk: ChunkIdentifier, events: &[TimelineEvent]) -> bool {
    position.chunk == chunk.index()
        && events
            .iter()
            .any(|event| event.event_id().is_some_and(|id| id == position.event_id))
}

fn store_error(error: impl std::fmt::Display) -> IndexingError {
    IndexingError::Store(error.to_string())
}

#[derive(Clone, Copy, PartialEq)]
enum Affects {
    Message,
    Replacement,
    Redaction,
}

#[derive(Deserialize)]
struct EventRelations {
    #[serde(rename = "type")]
    event_type: String,
    #[serde(default)]
    redacts: Option<OwnedEventId>,
    #[serde(default)]
    content: RelationContent,
    event_id: OwnedEventId,
}

#[derive(Default, Deserialize)]
struct RelationContent {
    #[serde(default)]
    redacts: Option<OwnedEventId>,
    #[serde(default, rename = "m.relates_to")]
    relates_to: Option<RelatesTo>,
}

#[derive(Deserialize)]
struct RelatesTo {
    #[serde(default)]
    rel_type: Option<String>,
    #[serde(default)]
    event_id: Option<OwnedEventId>,
}

/// The message whose entry in the index `event` may change.
fn affected_message(event: &TimelineEvent) -> Option<(OwnedEventId, Affects)> {
    let relations: EventRelations = event.raw().deserialize_as_unchecked().ok()?;
    match relations.event_type.as_str() {
        "m.room.redaction" => relations
            .content
            .redacts
            .or(relations.redacts)
            .map(|target| (target, Affects::Redaction)),
        "m.room.message" => match relations.content.relates_to {
            Some(RelatesTo {
                rel_type: Some(rel_type),
                event_id: Some(target),
            }) if rel_type == "m.replace" => Some((target, Affects::Replacement)),
            _ => Some((relations.event_id, Affects::Message)),
        },
        _ => None,
    }
}

/// What the index should hold for `message_id` given the cache's state of it.
/// `None` when the message is not in the cache, and so its edit or redaction
/// has nothing to go on yet.
async fn message_change(
    room: &Room,
    cache: &RoomEventCache,
    own_user_id: &UserId,
    message_id: &EventId,
) -> Result<Option<IndexChange>, IndexingError> {
    let Some((message, edits)) = cache
        .find_event_with_relations(message_id, Some(vec![RelationType::Replacement]))
        .await?
    else {
        return Ok(None);
    };
    let event_id = message_id.to_string();
    let room_id = room.room_id().to_string();
    if message.kind.is_utd() {
        return Ok(None);
    }
    let texts = latest_version(&message, &edits)
        .and_then(|latest| search_result_to_chat_message(&latest, String::new(), None, own_user_id))
        .map(|message| {
            std::iter::once(message.body)
                .chain(message.file_name)
                .collect::<Vec<_>>()
        });
    Ok(Some(match (texts, message.timestamp()) {
        (Some(texts), Some(timestamp)) => IndexChange::Upsert {
            event_id,
            room_id,
            timestamp: i64::from(timestamp.get()),
            texts,
            edits: edits
                .iter()
                .filter_map(TimelineEvent::event_id)
                .map(|id| id.to_string())
                .collect(),
        },
        _ => IndexChange::Remove { event_id, room_id },
    }))
}

/// `message` with the content of its newest valid edit, as if it had been sent
/// that way. Only the sender can edit a message, and `edits` come in the order
/// of the room.
pub(in crate::client) fn latest_version(
    message: &TimelineEvent,
    edits: &[TimelineEvent],
) -> Option<Raw<AnySyncTimelineEvent>> {
    let newest = edits
        .iter()
        .filter(|edit| !edit.kind.is_utd() && edit.sender() == message.sender())
        .filter_map(|edit| {
            let content = edit
                .raw()
                .get_field::<Value>("content")
                .ok()??
                .get("m.new_content")?
                .clone();
            Some((edit.timestamp(), content))
        })
        .max_by_key(|(timestamp, _)| *timestamp);
    let Some((_, new_content)) = newest else {
        return Some(message.raw().clone());
    };
    let mut event: Value = message.raw().deserialize_as_unchecked().ok()?;
    *event.get_mut("content")? = new_content;
    Raw::from_json_string(event.to_string()).ok()
}

async fn open_account_index(account: &AccountDir) -> Option<Arc<AccountSearchIndex>> {
    let path = account.search_index();
    let opened = tokio::task::spawn_blocking(move || AccountSearchIndex::open(&path)).await;
    match opened {
        Ok(Ok(index)) => Some(Arc::new(index)),
        Ok(Err(error)) => {
            eprintln!("meteor: opening the search index failed: {error}");
            None
        }
        Err(error) => {
            eprintln!("meteor: opening the search index failed: {error}");
            None
        }
    }
}

/// The index of the session's account. `None` while there is none to open,
/// when searches do without it.
pub(in crate::client) async fn account_index(session: &Session) -> Option<Arc<AccountSearchIndex>> {
    let account = session.account_dir()?.clone();
    let opened = ACCOUNT_INDEX.of(session);
    opened
        .get_or_init(|| open_account_index(&account))
        .await
        .clone()
}

/// Releases the index's files, which the end of a session may be about to
/// delete. Indexing has stopped by now.
pub(in crate::client) async fn close_account_index(session: &Session) {
    let Some(Some(account_index)) = ACCOUNT_INDEX.of(session).get().cloned() else {
        return;
    };
    let index = account_index.index.clone();
    if let Err(error) = tokio::task::spawn_blocking(move || index.close()).await {
        eprintln!("meteor: closing the search index failed: {error}");
    }
}

/// Keeps the index of the encrypted rooms up to date for as long as `tasks`
/// run.
pub(in crate::client) fn spawn_search_indexer(
    client: Arc<Client>,
    session: Arc<Session>,
    tasks: &SessionTasks,
) {
    let mut updates = client.event_cache().subscribe_to_room_generic_updates();
    tasks.spawn(async move {
        let Some(index) = account_index(&session).await else {
            return;
        };
        drop(session);
        catch_up_encrypted_rooms(&client, &index).await;
        loop {
            match updates.recv().await {
                Ok(update) => {
                    if let Some(room) = client.get_room(&update.room_id) {
                        catch_up_if_encrypted(&room, &index).await;
                    }
                }
                Err(RecvError::Lagged(_)) => {
                    index.forget_store_reads().await;
                    catch_up_encrypted_rooms(&client, &index).await;
                }
                Err(RecvError::Closed) => break,
            }
        }
    });
}

async fn catch_up_encrypted_rooms(client: &Client, index: &AccountSearchIndex) {
    for room in client.joined_rooms() {
        catch_up_if_encrypted(&room, index).await;
    }
}

async fn catch_up_if_encrypted(room: &Room, index: &AccountSearchIndex) {
    if !room.encryption_state().is_encrypted() {
        return;
    }
    if let Err(error) = index.catch_up(room).await {
        eprintln!(
            "meteor: indexing {room_id} failed: {error}",
            room_id = room.room_id()
        );
    }
}
