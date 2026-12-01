//! Message search of every room the account is in at once. The clear rooms
//! are searched on the homeserver, or in what the store holds of them when
//! the server is not to be asked, and the encrypted ones in the index, all of
//! them in one query. Each of these gives its results newest first, and a
//! page takes the newest of what they have until it is full.
//!
//! A search goes on from where its last page ended, which is kept here: the
//! cursor a page comes with only names the search. There is one per account,
//! which a new one supersedes.
//!
//! `/search` without rooms is to give the newest results of all rooms, a
//! page at a time. Some servers instead give a page of each room at once and
//! cannot go on from there without losing results, which shows in more
//! results than were asked for. The search then goes on room by room, asking
//! only for the rooms that may have more.
//!
//! What a search holds is of the rooms as they were when it started. Once
//! the account left one, joined one, or one turned out to be encrypted, the
//! next page starts the search over and says so, rather than go on with
//! results and sources that are no longer its to show.

use super::Search;
use super::analyzer::query_groups;
use super::criteria::MessageSearchCriteria;
use super::index::HitPosition;
use super::indexer::AccountSearchIndex;
use crate::error::{OpError, OpResult};
use crate::runtime::Session;
use crate::timelines::{
    AllRoomsSearchPage, AllRoomsSearchRequest, FoundInRoom, HitLoader, StoredPosition,
};
use meteor_dto::{
    ErrorCode, GlobalMessageSearchPage, GlobalMessageSearchResult, MessageSearchFilterData,
};
use ruma::{EventId, OwnedRoomId, OwnedUserId, RoomId, UserId};
use std::{
    collections::{BTreeMap, HashSet, VecDeque},
    sync::Arc,
};
use tokio_util::sync::CancellationToken;

/// How many stored messages one step of a search without the server looks
/// at, of which few match.
const STORED_MESSAGES_PER_STEP: u32 = 500;

/// One page of a search of all rooms.
pub struct GlobalMessageSearchRequest {
    pub query: String,
    pub filter: MessageSearchFilterData,
    pub limit: u32,
    /// Searches the clear rooms on the homeserver rather than in the store.
    pub use_server_search: bool,
    /// Of the page before; `None` starts a search.
    pub cursor: Option<String>,
}

/// The account's search of all rooms.
#[derive(Clone)]
pub(super) struct GlobalRun {
    id: u64,
    cancel: CancellationToken,
    /// `None` until the first page set it up.
    progress: Arc<tokio::sync::Mutex<Option<Progress>>>,
}

impl GlobalRun {
    pub(super) fn cancel(&self) {
        self.cancel.cancel();
    }
}

/// Where results come from, newest first.
enum Source {
    /// All clear rooms in one request.
    Server { next_batch: Option<String> },
    /// One room, after the server turned out to page each room on its own.
    /// Its first results came with those of the other rooms, so it starts
    /// over.
    RoomOnServer {
        room_id: OwnedRoomId,
        next_batch: Option<String>,
    },
    Stored {
        rooms: Arc<HashSet<OwnedRoomId>>,
        position: Option<StoredPosition>,
    },
    Index {
        index: Arc<AccountSearchIndex>,
        rooms: Arc<Vec<String>>,
        groups: Arc<Vec<Vec<String>>>,
        caught_up: bool,
        position: Option<HitPosition>,
    },
}

struct Stream {
    ready: VecDeque<FoundInRoom>,
    /// `None` once it has no more.
    source: Option<Source>,
    /// The cursors the server gave, to tell one that leads back.
    followed: HashSet<String>,
    /// What the server gave, to leave out what it gives again.
    gave: HashSet<String>,
}

impl Stream {
    fn of(source: Source) -> Self {
        Self {
            ready: VecDeque::new(),
            source: Some(source),
            followed: HashSet::new(),
            gave: HashSet::new(),
        }
    }
}

/// What fetching more for a stream came to. Nothing of the search changes
/// before this is there, so that a failure leaves it where it was and the
/// page can be asked for again.
struct Fetched {
    found: Vec<FoundInRoom>,
    source: Option<Source>,
    /// Takes the place of the stream.
    split: Option<Vec<Stream>>,
    index_failed: bool,
}

impl Fetched {
    fn of(found: Vec<FoundInRoom>, source: Option<Source>) -> Self {
        Self {
            found,
            source,
            split: None,
            index_failed: false,
        }
    }
}

struct Progress {
    query: String,
    criteria: MessageSearchCriteria,
    senders: Vec<OwnedUserId>,
    limit: usize,
    clear_rooms: Arc<HashSet<OwnedRoomId>>,
    encrypted_rooms: HashSet<OwnedRoomId>,
    loader: HitLoader,
    streams: Vec<Stream>,
    /// The page under way.
    page: Vec<FoundInRoom>,
    searched_stored_messages: bool,
    skipped_encrypted_rooms: bool,
}

impl Search {
    fn locked_global(&self) -> std::sync::MutexGuard<'_, Option<GlobalRun>> {
        self.global
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// The search the request belongs to: a new one, which supersedes the
    /// account's, or the one its cursor names. `None` for a cursor of a
    /// search that is over.
    fn global_run(&self, cursor: Option<&str>) -> Option<GlobalRun> {
        let mut global = self.locked_global();
        let Some(cursor) = cursor else {
            let run = GlobalRun {
                id: self
                    .next_search_id
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed),
                cancel: CancellationToken::new(),
                progress: Arc::default(),
            };
            if let Some(superseded) = global.replace(run.clone()) {
                superseded.cancel();
            }
            return Some(run);
        };
        global
            .as_ref()
            .filter(|run| run.id.to_string() == cursor)
            .cloned()
    }

    fn end_global_run(&self, id: u64) {
        let mut global = self.locked_global();
        if global.as_ref().is_some_and(|run| run.id == id) {
            *global = None;
        }
    }

    /// Cancels the search of all rooms under way, as when its page closes.
    pub fn cancel_global(&self) {
        if let Some(run) = self.locked_global().take() {
            run.cancel();
        }
    }

    /// A page that failed leaves the search where it was, so asking for it
    /// again with the same cursor goes on. A cancelled search gets an empty
    /// page nobody is waiting for any more.
    async fn search_all_rooms(
        &self,
        request: GlobalMessageSearchRequest,
    ) -> OpResult<GlobalMessageSearchPage> {
        let Some(run) = self.global_run(request.cursor.as_deref()) else {
            return Ok(cancelled_global_page());
        };
        let id = run.id;
        let search = async {
            let mut progress = run.progress.lock().await;
            let mut restarted = false;
            if let Some(under_way) = progress.as_ref()
                && !self.rooms_stand(under_way).await?
            {
                *progress = None;
                restarted = true;
            }
            if progress.is_none() {
                *progress = self.start_global(&request).await?;
            }
            let Some(progress) = progress.as_mut() else {
                return Ok(cancelled_global_page());
            };
            progress.fill_page(self).await?;
            self.timelines
                .name_senders(&mut progress.loader, &mut progress.page)
                .await;
            let mut page = progress.take_page(id);
            page.restarted = restarted;
            Ok::<_, OpError>(page)
        };
        let page = run
            .cancel
            .run_until_cancelled(search)
            .await
            .unwrap_or_else(|| Ok(cancelled_global_page()))?;
        if page.cursor.is_none() {
            self.end_global_run(id);
        }
        Ok(page)
    }

    /// Whether the rooms are still whose and what they were when the search
    /// started.
    async fn rooms_stand(&self, progress: &Progress) -> OpResult<bool> {
        let rooms = self.timelines.searchable_rooms().await?;
        Ok(rooms.clear == progress.clear_rooms
            && rooms.encrypted.len() == progress.encrypted_rooms.len()
            && rooms
                .encrypted
                .iter()
                .all(|room| progress.encrypted_rooms.contains(room)))
    }

    /// `None` when there is nothing to search for: this search needs a term.
    async fn start_global(
        &self,
        request: &GlobalMessageSearchRequest,
    ) -> OpResult<Option<Progress>> {
        let query = request.query.trim();
        let Some(criteria) =
            MessageSearchCriteria::new(query, &request.filter).filter(|_| !query.is_empty())
        else {
            return Ok(None);
        };
        let rooms = self.timelines.searchable_rooms().await?;
        let mut progress = Progress {
            query: query.to_owned(),
            senders: criteria
                .sender_ids()
                .iter()
                .filter_map(|sender| UserId::parse(sender).ok())
                .collect(),
            criteria,
            limit: request.limit.clamp(1, 50) as usize,
            clear_rooms: rooms.clear.clone(),
            encrypted_rooms: rooms.encrypted.iter().cloned().collect(),
            loader: self.timelines.hit_loader().await?,
            streams: Vec::new(),
            page: Vec::new(),
            searched_stored_messages: false,
            skipped_encrypted_rooms: false,
        };
        if !rooms.clear.is_empty() {
            progress.searched_stored_messages = !request.use_server_search;
            progress
                .streams
                .push(Stream::of(if request.use_server_search {
                    Source::Server { next_batch: None }
                } else {
                    Source::Stored {
                        rooms: rooms.clear,
                        position: None,
                    }
                }));
        }
        if !rooms.encrypted.is_empty() {
            let groups = query_groups(query);
            match self.index().await.filter(|_| !groups.is_empty()) {
                Some(index) => progress.streams.push(Stream::of(Source::Index {
                    index,
                    rooms: Arc::new(rooms.encrypted.iter().map(ToString::to_string).collect()),
                    groups: Arc::new(groups),
                    caught_up: false,
                    position: None,
                })),
                None => progress.skipped_encrypted_rooms = true,
            }
        }
        Ok(Some(progress))
    }
}

impl Progress {
    /// Takes the newest result any stream has until the page is full or they
    /// all ran out. A stream with nothing ready fetches first, as its next
    /// result may be the newest.
    async fn fill_page(&mut self, search: &Search) -> OpResult<()> {
        while self.page.len() < self.limit {
            while let Some(at) = self.streams.iter().position(Stream::wants_more) {
                let fetched = self.fetch(search, at).await?;
                self.take(at, fetched);
            }
            let newest = self
                .streams
                .iter_mut()
                .filter(|stream| !stream.ready.is_empty())
                .max_by(|a, b| order_of(&a.ready[0]).cmp(&order_of(&b.ready[0])));
            match newest.and_then(|stream| stream.ready.pop_front()) {
                Some(found) => self.page.push(found),
                None => break,
            }
        }
        Ok(())
    }

    fn take(&mut self, at: usize, fetched: Fetched) {
        if let Some(split) = fetched.split {
            self.streams.splice(at..=at, split);
            return;
        }
        self.skipped_encrypted_rooms |= fetched.index_failed;
        let stream = &mut self.streams[at];
        if stream.source.as_ref().is_some_and(Source::is_server) {
            let ids = fetched.found.iter().map(|found| found.message.id.clone());
            stream.gave.extend(ids);
        }
        stream.ready.extend(fetched.found);
        if let Some(
            Source::Server {
                next_batch: Some(next_batch),
            }
            | Source::RoomOnServer {
                next_batch: Some(next_batch),
                ..
            },
        ) = &fetched.source
        {
            stream.followed.insert(next_batch.clone());
        }
        stream.source = fetched.source;
    }

    fn take_page(&mut self, id: u64) -> GlobalMessageSearchPage {
        let has_more = self
            .streams
            .iter()
            .any(|stream| stream.source.is_some() || !stream.ready.is_empty());
        GlobalMessageSearchPage {
            results: std::mem::take(&mut self.page)
                .into_iter()
                .map(|found| GlobalMessageSearchResult {
                    room_id: found.room_id.to_string(),
                    message: found.message,
                })
                .collect(),
            cursor: has_more.then(|| id.to_string()),
            searched_stored_messages: self.searched_stored_messages,
            skipped_encrypted_rooms: self.skipped_encrypted_rooms,
            restarted: false,
        }
    }

    async fn fetch(&self, search: &Search, at: usize) -> OpResult<Fetched> {
        let stream = &self.streams[at];
        match stream.source.as_ref() {
            Some(Source::Server { next_batch }) => {
                let page = self.ask_server(search, None, next_batch.clone()).await?;
                Ok(self.server_page(page, stream))
            }
            Some(Source::RoomOnServer {
                room_id,
                next_batch,
            }) => {
                let page = self
                    .ask_server(search, Some(room_id.clone()), next_batch.clone())
                    .await;
                match page {
                    Ok(page) => Ok(self.room_page(room_id, page, stream)),
                    // The server knows before this device does that the
                    // account is out of the room, and the other rooms are
                    // still to be searched.
                    // A stream asks only once it has nothing left to give,
                    // so nothing of the room is waiting to be shown.
                    Err(error) if error.code == ErrorCode::Forbidden => {
                        Ok(Fetched::of(Vec::new(), None))
                    }
                    Err(error) => Err(error),
                }
            }
            Some(Source::Stored { rooms, position }) => {
                self.read_stored(search, rooms, position.clone()).await
            }
            Some(Source::Index {
                index,
                rooms,
                groups,
                caught_up,
                position,
            }) => {
                if !caught_up {
                    catch_up(index, rooms).await;
                }
                Ok(self
                    .search_index(search, index, rooms, groups, position.clone())
                    .await)
            }
            None => Ok(Fetched::of(Vec::new(), None)),
        }
    }

    async fn ask_server(
        &self,
        search: &Search,
        room: Option<OwnedRoomId>,
        next_batch: Option<String>,
    ) -> OpResult<AllRoomsSearchPage> {
        let request = AllRoomsSearchRequest {
            room,
            query: self.query.clone(),
            senders: self.senders.clone(),
            limit: self.limit as u32,
            next_batch,
        };
        let clear_rooms = &self.clear_rooms;
        search
            .timelines
            .search_all_rooms_on_server(request, &self.loader, |room_id: &RoomId| {
                clear_rooms.contains(room_id)
            })
            .await
    }

    fn server_page(&self, page: AllRoomsSearchPage, stream: &Stream) -> Fetched {
        if page.returned > self.limit {
            return self.split_by_room(page);
        }
        let next_batch = page
            .next_batch
            .filter(|next| !stream.followed.contains(next));
        let (found, passed_range) = self.newest_first(page.found, &stream.gave);
        let source = next_batch
            .filter(|_| !passed_range)
            .map(|next_batch| Source::Server {
                next_batch: Some(next_batch),
            });
        Fetched::of(found, source)
    }

    /// Every room with results is on this page, with at most as many of them
    /// as were asked for, so only a room with that many can have more. That
    /// counts what the server sent: a room of which nothing is left to show,
    /// all of it being of ignored users, may have more as well.
    fn split_by_room(&self, page: AllRoomsSearchPage) -> Fetched {
        let mut by_room: BTreeMap<OwnedRoomId, Vec<FoundInRoom>> = page
            .returned_in
            .keys()
            .map(|room_id| (room_id.clone(), Vec::new()))
            .collect();
        for found in page.found {
            by_room
                .entry(found.room_id.clone())
                .or_default()
                .push(found);
        }
        let mut streams = Vec::new();
        for (room_id, of_room) in by_room {
            let may_have_more = page
                .returned_in
                .get(&room_id)
                .is_some_and(|returned| *returned >= self.limit);
            let gave = of_room
                .iter()
                .map(|found| found.message.id.clone())
                .collect();
            let (found, passed_range) = self.newest_first(of_room, &HashSet::new());
            streams.push(Stream {
                ready: found.into(),
                source: (may_have_more && !passed_range).then_some(Source::RoomOnServer {
                    room_id,
                    next_batch: None,
                }),
                followed: HashSet::new(),
                gave,
            });
        }
        Fetched {
            split: Some(streams),
            ..Fetched::of(Vec::new(), None)
        }
    }

    fn room_page(&self, room_id: &RoomId, page: AllRoomsSearchPage, stream: &Stream) -> Fetched {
        let next_batch = page
            .next_batch
            .filter(|next| !stream.followed.contains(next));
        let (found, passed_range) = self.newest_first(page.found, &stream.gave);
        let source = next_batch
            .filter(|_| !passed_range)
            .map(|next_batch| Source::RoomOnServer {
                room_id: room_id.to_owned(),
                next_batch: Some(next_batch),
            });
        Fetched::of(found, source)
    }

    /// What is new of a server's page and passes the filters the server
    /// cannot apply, and whether the page reached past the date range: the
    /// server gives the newest first, so that none after it is in range.
    fn newest_first(
        &self,
        found: Vec<FoundInRoom>,
        gave: &HashSet<String>,
    ) -> (Vec<FoundInRoom>, bool) {
        let passed_range = found
            .iter()
            .any(|found| self.criteria.precedes_date_range(&found.message));
        let mut kept: Vec<FoundInRoom> = found
            .into_iter()
            .filter(|found| !gave.contains(&found.message.id))
            .filter(|found| self.criteria.matches_filters(&found.message))
            .collect();
        kept.sort_by(|a, b| order_of(b).cmp(&order_of(a)));
        (kept, passed_range)
    }

    async fn read_stored(
        &self,
        search: &Search,
        rooms: &Arc<HashSet<OwnedRoomId>>,
        position: Option<StoredPosition>,
    ) -> OpResult<Fetched> {
        let page = search
            .timelines
            .stored_messages_page(
                rooms.clone(),
                position,
                STORED_MESSAGES_PER_STEP,
                &self.loader,
                |message| self.criteria.matches(message),
            )
            .await?;
        // The store gives them newest first, so none after one that old is
        // in range.
        let next = page
            .next
            .filter(|next| !self.criteria.starts_after(next.timestamp_millis()));
        let source = next.map(|position| Source::Stored {
            rooms: rooms.clone(),
            position: Some(position),
        });
        Ok(Fetched::of(page.found, source))
    }

    /// The index failing ends its part of the search, which the page tells.
    async fn search_index(
        &self,
        search: &Search,
        index: &Arc<AccountSearchIndex>,
        rooms: &Arc<Vec<String>>,
        groups: &Arc<Vec<Vec<String>>>,
        position: Option<HitPosition>,
    ) -> Fetched {
        let hits = index
            .search_rooms(rooms.clone(), groups.clone(), position.clone(), self.limit)
            .await;
        let hits = match hits {
            Ok(hits) => hits,
            Err(error) => {
                eprintln!("meteor: searching the index failed: {error}");
                return Fetched {
                    index_failed: true,
                    ..Fetched::of(Vec::new(), None)
                };
            }
        };
        let mut position = position;
        let mut passed_range = false;
        let ran_out = hits.len() < self.limit;
        let mut found = Vec::new();
        for hit in hits {
            let at = position.get_or_insert_with(HitPosition::default);
            if at.timestamp != hit.hit.timestamp {
                at.timestamp = hit.hit.timestamp;
                at.seen_at_timestamp.clear();
            }
            at.seen_at_timestamp.push(hit.hit.event_id.clone());

            let (Ok(room_id), Ok(event_id)) = (
                RoomId::parse(&hit.room_id),
                EventId::parse(&hit.hit.event_id),
            ) else {
                continue;
            };
            let loaded = self
                .loader
                .load_unnamed(&search.timelines, &room_id, &event_id)
                .await;
            let Some((message, _)) = loaded else {
                continue;
            };
            // Hits come newest first, so none after this is in range.
            if self.criteria.precedes_date_range(&message) {
                passed_range = true;
                break;
            }
            if self.criteria.matches_filters(&message) {
                found.push(FoundInRoom {
                    room_id,
                    message,
                    unnamed: Some(BTreeMap::new()),
                });
            }
        }
        let source = (!ran_out && !passed_range).then(|| Source::Index {
            index: index.clone(),
            rooms: rooms.clone(),
            groups: groups.clone(),
            caught_up: true,
            position,
        });
        Fetched::of(found, source)
    }
}

impl Source {
    fn is_server(&self) -> bool {
        matches!(self, Self::Server { .. } | Self::RoomOnServer { .. })
    }
}

impl Stream {
    fn wants_more(&self) -> bool {
        self.ready.is_empty() && self.source.is_some()
    }
}

/// A room that fails to catch up is searched as far as it is indexed.
async fn catch_up(index: &AccountSearchIndex, rooms: &[String]) {
    for room in rooms {
        let Ok(room_id) = RoomId::parse(room) else {
            continue;
        };
        if let Err(error) = index.catch_up(&room_id).await {
            eprintln!("meteor: indexing {room_id} before a search failed: {error}");
        }
    }
}

/// Greater for what a page shows first.
fn order_of(found: &FoundInRoom) -> (i64, &str) {
    (found.message.timestamp_millis, &found.message.id)
}

fn cancelled_global_page() -> GlobalMessageSearchPage {
    GlobalMessageSearchPage {
        results: Vec::new(),
        cursor: None,
        searched_stored_messages: false,
        skipped_encrypted_rooms: false,
        restarted: false,
    }
}

impl Session {
    /// See the introduction of [`crate::search`]'s search of all rooms. As
    /// with the search of a room, the search registers before anything else.
    pub async fn search_all_messages(
        &self,
        request: GlobalMessageSearchRequest,
    ) -> OpResult<GlobalMessageSearchPage> {
        self.search.search_all_rooms(request).await
    }
}
