//! The index against a source held in memory, which every test shapes as it
//! needs. How the real source reads a room is tested with the timelines, in
//! `timelines/tests/search_index.rs`.

mod backfill;
mod criteria;
mod indexing;
mod lifecycle;
mod progress_fixture;
mod rooms;

use super::indexer::AccountSearchIndex;
use super::source::{
    ChunkContent, EncryptedRoom, EventEffect, IndexSource, MessageState, SourceChunk, SourceError,
    SourceEvent, SourcePage,
};
use super::{IndexInbox, index::MessageIndex};
use async_trait::async_trait;
use meteor_net::NetError;
use parking_lot::Mutex;
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId, room_id};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
};
use tokio::sync::{Notify, oneshot, watch};

const ROOM_ID: &str = "!room:localhost";

fn room() -> &'static RoomId {
    room_id!("!room:localhost")
}

fn other_room() -> &'static RoomId {
    room_id!("!other:localhost")
}

fn event_id(id: &str) -> OwnedEventId {
    match EventId::parse(id) {
        Ok(id) => id,
        Err(error) => panic!("{id} should be an event ID: {error}"),
    }
}

fn message(id: &str, text: &str, timestamp: i64) -> FakeEvent {
    FakeEvent {
        event: SourceEvent {
            event_id: event_id(id),
            effect: EventEffect::Message,
        },
        state: Some(MessageState::Readable {
            timestamp,
            texts: vec![text.to_owned()],
            edits: Vec::new(),
        }),
    }
}

/// An event that says nothing before its key arrives.
fn undecrypted(id: &str) -> FakeEvent {
    FakeEvent {
        event: SourceEvent {
            event_id: event_id(id),
            effect: EventEffect::Undecrypted,
        },
        state: Some(MessageState::Undecrypted),
    }
}

fn redaction_of(target: &str, id: &str) -> FakeEvent {
    FakeEvent {
        event: SourceEvent {
            event_id: event_id(id),
            effect: EventEffect::Redacts(event_id(target)),
        },
        state: None,
    }
}

#[derive(Clone)]
struct FakeEvent {
    event: SourceEvent,
    state: Option<MessageState>,
}

struct FakePage {
    /// Newest first, as the server sends them.
    events: Vec<FakeEvent>,
    next: Option<String>,
}

#[derive(Default)]
struct FakeRoom {
    recency: Option<i64>,
    /// Oldest first.
    chunks: Vec<SourceChunk>,
    /// All that it holds, in order or not.
    events: BTreeMap<OwnedEventId, FakeEvent>,
}

/// A source whose rooms are what the test made of them, and whose server
/// answers from `pages` by token.
#[derive(Default)]
struct FakeSource {
    rooms: Mutex<BTreeMap<OwnedRoomId, FakeRoom>>,
    pages: Mutex<HashMap<String, FakePage>>,
    fetched: Mutex<Vec<String>>,
    fetch_seen: Notify,
    /// Pages that are not answered until the test says so.
    held: watch::Sender<HashSet<String>>,
    /// Pages the server refuses.
    refused: Mutex<HashSet<String>>,
    /// Pages that fail like this until the test says otherwise.
    failing: Mutex<HashMap<String, NetError>>,
    /// What a test of several sources wants to see the order of.
    journal: Mutex<Option<Journal>>,
    hung_up: Notify,
    next_read_held: Mutex<Option<ReadHold>>,
    /// Stops a read as it goes on below this chunk.
    read_held_below: Mutex<Option<(u64, ReadHold)>>,
    /// Puts each page in place of the gap it was fetched from, as the
    /// timelines do with a page that fits there.
    places_pages: AtomicBool,
    /// How often a read went on below a chunk.
    reads_below: AtomicUsize,
}

/// How a held read tells that it is under way, and learns to go on.
type ReadHold = (oneshot::Sender<()>, oneshot::Receiver<()>);

/// A read of the store stopped at what it saw of the newest chunk.
struct HeldRead {
    arrived: oneshot::Receiver<()>,
    release: oneshot::Sender<()>,
}

impl HeldRead {
    async fn until_arrived(&mut self) {
        let _ = (&mut self.arrived).await;
    }

    fn release(self) {
        let _ = self.release.send(());
    }
}

type Journal = Arc<Mutex<Vec<String>>>;

/// Tells the test that a request held back went away unanswered.
struct HangUpWatch<'a> {
    source: &'a FakeSource,
    answered: bool,
}

impl Drop for HangUpWatch<'_> {
    fn drop(&mut self) {
        if !self.answered {
            self.source.hung_up.notify_one();
        }
    }
}

impl FakeSource {
    /// A room whose history before `$latest` starts at the page `p0`.
    fn with_room_and_pages(pages: Vec<(&str, FakeEvent, Option<&str>)>) -> Arc<Self> {
        let source = Arc::new(Self::default());
        source.add_room(room(), "p0");
        source.add_pages(pages);
        source
    }

    /// `p0` to `p2`, oldest last, each with a word only it has.
    fn of_three_pages() -> Arc<Self> {
        Self::with_room_and_pages(vec![
            ("p0", message("$p0", "newer page", 30), Some("p1")),
            ("p1", message("$p1", "middle page", 20), Some("p2")),
            ("p2", message("$p2", "oldest page", 10), None),
        ])
    }

    fn add_room(&self, room_id: &RoomId, first_page: &str) {
        let latest = message(
            &format!("$latest-{}", room_id.as_str().trim_start_matches('!')),
            "latest message",
            40,
        );
        let mut fake = FakeRoom {
            chunks: vec![SourceChunk {
                id: 0,
                content: ChunkContent::Gap(first_page.to_owned()),
            }],
            ..FakeRoom::default()
        };
        fake.push_chunk(vec![latest]);
        self.rooms.lock().insert(room_id.to_owned(), fake);
    }

    fn add_pages(&self, pages: Vec<(&str, FakeEvent, Option<&str>)>) {
        let mut all = self.pages.lock();
        for (token, event, next) in pages {
            all.insert(
                token.to_owned(),
                FakePage {
                    events: vec![event],
                    next: next.map(str::to_owned),
                },
            );
        }
    }

    /// What the server answers `token` with from now on.
    fn answer(&self, token: &str, events: Vec<FakeEvent>, next: Option<&str>) {
        let next = next.map(str::to_owned);
        let page = FakePage { events, next };
        self.pages.lock().insert(token.to_owned(), page);
    }

    /// A room of one chunk per entry, numbered from 0, oldest first.
    fn with_chunks(chunks: Vec<Vec<FakeEvent>>) -> Arc<Self> {
        let source = Arc::new(Self::default());
        let mut fake = FakeRoom::default();
        for events in chunks {
            fake.push_chunk(events);
        }
        source.rooms.lock().insert(room().to_owned(), fake);
        source
    }

    /// The oldest of the room's chunks, which `add_room` makes its gap.
    fn set_oldest_chunk(&self, content: ChunkContent) {
        if let Some(fake) = self.rooms.lock().get_mut(room()) {
            fake.chunks[0].content = content;
        }
    }

    /// What sync leaves in a room with imported history when it goes on past
    /// what it knew.
    fn deliver_past_a_bridged_gap(&self, events: Vec<FakeEvent>) {
        self.deliver_past(ChunkContent::BridgedGap, events);
    }

    fn close_the_bridged_gap(&self) {
        if let Some(fake) = self.rooms.lock().get_mut(room()) {
            fake.chunks
                .retain(|chunk| chunk.content != ChunkContent::BridgedGap);
        }
    }

    fn deliver_past(&self, gap: ChunkContent, events: Vec<FakeEvent>) {
        if let Some(fake) = self.rooms.lock().get_mut(room()) {
            fake.chunks.push(SourceChunk {
                id: fake.chunks.len() as u64,
                content: gap,
            });
            fake.push_chunk(events);
        }
    }

    fn hold_next_read(&self) -> HeldRead {
        let (arrival, arrived) = oneshot::channel();
        let (release, released) = oneshot::channel();
        *self.next_read_held.lock() = Some((arrival, released));
        HeldRead { arrived, release }
    }

    fn hold_read_below(&self, chunk: u64) -> HeldRead {
        let (arrival, arrived) = oneshot::channel();
        let (release, released) = oneshot::channel();
        *self.read_held_below.lock() = Some((chunk, (arrival, released)));
        HeldRead { arrived, release }
    }

    /// Delivers events as sync does, without telling anyone.
    fn deliver(&self, events: Vec<FakeEvent>) {
        if let Some(fake) = self.rooms.lock().get_mut(room()) {
            fake.push_chunk(events);
        }
    }

    /// The state of an event changed, such as by a key arriving.
    fn replace(&self, event: FakeEvent) {
        if let Some(fake) = self.rooms.lock().get_mut(room()) {
            let id = event.event.event_id.clone();
            for chunk in &mut fake.chunks {
                if let ChunkContent::Events(events) = &mut chunk.content {
                    for held in events.iter_mut().filter(|held| held.event_id == id) {
                        *held = event.event.clone();
                    }
                }
            }
            fake.events.insert(id, event);
        }
    }

    /// What a timeline going back through the pages leaves in the chain:
    /// their events in order, and the gap on at `token`.
    fn timeline_loaded(&self, pages: &[&str], token: &str) {
        let pages_held = self.pages.lock();
        let mut rooms = self.rooms.lock();
        let Some(fake) = rooms.get_mut(room()) else {
            return;
        };
        let newer = fake.chunks.split_off(1);
        fake.chunks[0].content = ChunkContent::Gap(token.to_owned());
        for page in pages.iter().rev() {
            if let Some(page) = pages_held.get(*page) {
                fake.push_chunk(page.events.clone());
            }
        }
        fake.chunks.extend(newer);
    }

    fn fetched(&self) -> Vec<String> {
        self.fetched.lock().clone()
    }

    async fn until_fetched(&self, token: &str) {
        loop {
            let seen = self.fetch_seen.notified();
            if self.fetched.lock().iter().any(|fetched| fetched == token) {
                return;
            }
            seen.await;
        }
    }

    fn hold(&self, token: &str) {
        self.held.send_modify(|held| {
            held.insert(token.to_owned());
        });
    }

    fn release(&self, token: &str) {
        self.held.send_modify(|held| {
            held.remove(token);
        });
    }

    async fn until_hung_up(&self) {
        self.hung_up.notified().await;
    }
}

impl FakeRoom {
    fn push_chunk(&mut self, events: Vec<FakeEvent>) {
        let id = self.chunks.iter().map(|chunk| chunk.id + 1).max();
        let listed = events.iter().map(|event| event.event.clone()).collect();
        for event in events {
            self.events.insert(event.event.event_id.clone(), event);
        }
        self.chunks.push(SourceChunk {
            id: id.unwrap_or_default(),
            content: ChunkContent::Events(listed),
        });
    }
}

#[async_trait]
impl IndexSource for FakeSource {
    async fn encrypted_rooms(&self) -> Result<Vec<EncryptedRoom>, SourceError> {
        Ok(self
            .rooms
            .lock()
            .iter()
            .map(|(room_id, fake)| EncryptedRoom {
                room_id: room_id.clone(),
                recency: fake.recency,
                is_bridging: fake
                    .chunks
                    .iter()
                    .any(|chunk| chunk.content == ChunkContent::BridgedGap),
            })
            .collect())
    }

    async fn is_encrypted(&self, room_id: &RoomId) -> Result<bool, SourceError> {
        Ok(self.rooms.lock().contains_key(room_id))
    }

    async fn newest_chunk(&self, room_id: &RoomId) -> Result<Option<SourceChunk>, SourceError> {
        let newest = self
            .rooms
            .lock()
            .get(room_id)
            .and_then(|fake| fake.chunks.last().cloned());
        let hold = self.next_read_held.lock().take();
        if let Some((arrival, released)) = hold {
            let _ = arrival.send(());
            let _ = released.await;
        }
        Ok(newest)
    }

    async fn chunk_before(
        &self,
        room_id: &RoomId,
        chunk: u64,
    ) -> Result<Option<SourceChunk>, SourceError> {
        self.reads_below.fetch_add(1, Ordering::Relaxed);
        let hold = {
            let mut held = self.read_held_below.lock();
            held.take_if(|(below, _)| *below == chunk)
        };
        if let Some((_, (arrival, released))) = hold {
            let _ = arrival.send(());
            let _ = released.await;
        }
        let rooms = self.rooms.lock();
        let chunks = rooms.get(room_id).map(|fake| fake.chunks.as_slice());
        let chunks = chunks.unwrap_or_default();
        let at = chunks.iter().position(|held| held.id == chunk);
        Ok(at
            .and_then(|at| at.checked_sub(1))
            .and_then(|before| chunks.get(before).cloned()))
    }

    async fn chunk_of(
        &self,
        room_id: &RoomId,
        event_id: OwnedEventId,
    ) -> Result<Option<u64>, SourceError> {
        let rooms = self.rooms.lock();
        let chunks = rooms.get(room_id).map(|fake| fake.chunks.as_slice());
        let holds = |chunk: &&SourceChunk| match &chunk.content {
            ChunkContent::Events(events) => events.iter().any(|held| held.event_id == event_id),
            ChunkContent::Gap(_) | ChunkContent::BridgedGap => false,
        };
        Ok(chunks
            .unwrap_or_default()
            .iter()
            .find(holds)
            .map(|chunk| chunk.id))
    }

    async fn any_in_order(
        &self,
        room_id: &RoomId,
        events: Vec<OwnedEventId>,
    ) -> Result<bool, SourceError> {
        for event_id in events {
            if self.chunk_of(room_id, event_id).await?.is_some() {
                return Ok(true);
            }
        }
        Ok(false)
    }

    async fn events(
        &self,
        room_id: &RoomId,
        events: Vec<OwnedEventId>,
    ) -> Result<Vec<SourceEvent>, SourceError> {
        let rooms = self.rooms.lock();
        let Some(fake) = rooms.get(room_id) else {
            return Ok(Vec::new());
        };
        Ok(events
            .iter()
            .filter_map(|event_id| fake.events.get(event_id))
            .map(|held| held.event.clone())
            .collect())
    }

    async fn messages(
        &self,
        room_id: &RoomId,
        messages: Vec<OwnedEventId>,
    ) -> Result<Vec<(OwnedEventId, MessageState)>, SourceError> {
        let rooms = self.rooms.lock();
        let Some(fake) = rooms.get(room_id) else {
            return Ok(Vec::new());
        };
        Ok(messages
            .into_iter()
            .filter_map(|id| {
                let state = fake.events.get(&id)?.state.clone()?;
                Some((id, state))
            })
            .collect())
    }

    async fn history_page(
        &self,
        room_id: &RoomId,
        from: Option<&str>,
        _limit: u16,
    ) -> Result<SourcePage, SourceError> {
        let token = from.unwrap_or_default().to_owned();
        self.fetched.lock().push(token.clone());
        if let Some(journal) = &*self.journal.lock() {
            journal.lock().push(token.clone());
        }
        self.fetch_seen.notify_waiters();
        if self.refused.lock().contains(&token) {
            return Err(NetError::NotSignedIn.into());
        }
        if let Some(failure) = self.failing.lock().get(&token) {
            return Err(failure.clone().into());
        }
        let mut hang_up = HangUpWatch {
            source: self,
            answered: false,
        };
        let mut held = self.held.subscribe();
        let _ = held.wait_for(|held| !held.contains(&token)).await;
        hang_up.answered = true;
        let pages = self.pages.lock();
        let Some(page) = pages.get(&token) else {
            return Ok(SourcePage::default());
        };
        let mut rooms = self.rooms.lock();
        let mut placed = Vec::new();
        if let Some(fake) = rooms.get_mut(room_id) {
            for event in &page.events {
                fake.events
                    .insert(event.event.event_id.clone(), event.clone());
            }
            if self.places_pages.load(Ordering::Relaxed)
                && fake.chunks[0].content == ChunkContent::Gap(token.clone())
            {
                let id = fake.chunks.iter().map(|chunk| chunk.id + 1).max();
                let newer = fake.chunks.split_off(1);
                match &page.next {
                    Some(next) => fake.chunks[0].content = ChunkContent::Gap(next.clone()),
                    None => fake.chunks.clear(),
                }
                fake.push_chunk(page.events.clone());
                if let Some(pushed) = fake.chunks.last_mut() {
                    pushed.id = id.unwrap_or_default();
                }
                fake.chunks.extend(newer);
                placed = page
                    .events
                    .iter()
                    .map(|event| event.event.event_id.clone())
                    .collect();
            }
        }
        Ok(SourcePage {
            events: page
                .events
                .iter()
                .rev()
                .map(|event| event.event.clone())
                .collect(),
            end: page.next.clone(),
            placed,
        })
    }
}

/// An index over `source` and the inbox that tells it what changed.
fn account_search_index(
    path: &Path,
    source: &Arc<FakeSource>,
) -> (Arc<AccountSearchIndex>, Arc<IndexInbox>) {
    let inbox = Arc::<IndexInbox>::default();
    let source: Arc<dyn IndexSource> = source.clone();
    match AccountSearchIndex::open(path, source, inbox.clone()) {
        Ok(index) => (Arc::new(index), inbox),
        Err(error) => panic!("the index should open: {error}"),
    }
}

async fn indexed(index: &AccountSearchIndex) {
    if let Err(error) = index.catch_up(room()).await {
        panic!("indexing should work: {error}");
    }
}

fn hits(index: &MessageIndex, room_id: &str, query: &str) -> Vec<String> {
    match index.search(room_id, &super::analyzer::query_groups(query), None, 50) {
        Ok(hits) => hits.into_iter().map(|hit| hit.event_id).collect(),
        Err(error) => panic!("the search should run: {error}"),
    }
}
