//! The tantivy index of one account's messages: what is stored and how it is
//! queried, knowing nothing of Matrix beyond ids.

use super::analyzer::MessageTokenizer;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    ops::Bound,
    path::Path,
};
use tantivy::{
    DocAddress, DocSet, Index, IndexReader, IndexWriter, Order, ReloadPolicy, Searcher,
    TantivyDocument, Term,
    collector::TopDocs,
    directory::{Directory, MmapDirectory},
    indexer::IndexWriterOptions,
    query::{BooleanQuery, Occur, PhraseQuery, Query, RangeQuery, TermQuery, TermSetQuery},
    schema::{
        FAST, Field, INDEXED, IndexRecordOption, STORED, STRING, Schema, TextFieldIndexing,
        TextOptions, Value,
    },
};

const TOKENIZER: &str = "meteor_message";
const EVENT_ID_FIELD: &str = "event_id";
const ROOM_ID_FIELD: &str = "room_id";
const TIMESTAMP_FIELD: &str = "timestamp";
const TEXT_FIELD: &str = "text";
const EDITS_FIELD: &str = "edits";
/// The writer's threads and the memory of its indexing thread.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct WriterShape {
    pub(super) indexing_threads: usize,
    pub(super) merge_threads: usize,
    pub(super) memory_per_thread: usize,
}

/// 15 MB is the smallest budget tantivy accepts for an indexing thread.
/// Messages are short and committed in small batches, so more would only cost
/// memory. Merging on one thread kept up with backfilling large rooms, several
/// accounts at once, as well as tantivy's default of four: segments, search
/// latency and closing time stayed the same. Every merge thread idles most of
/// the time, and glibc gives each thread that allocates an arena of its own
/// that stays resident, 2 MB where arenas are backed by huge pages.
const WRITER_SHAPE: WriterShape = WriterShape {
    indexing_threads: 1,
    merge_threads: 1,
    memory_per_thread: 15_000_000,
};

impl WriterShape {
    fn options(self) -> IndexWriterOptions {
        IndexWriterOptions::builder()
            .num_worker_threads(self.indexing_threads)
            .memory_budget_per_thread(self.memory_per_thread)
            .num_merge_threads(self.merge_threads)
            .build()
    }
}
const PROGRESS_FILE: &str = "progress.json";

/// How far the index has got through each room's event cache.
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Serialize)]
pub(super) struct IndexProgress {
    pub(super) rooms: BTreeMap<String, RoomProgress>,
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Serialize)]
pub(super) struct RoomProgress {
    /// Where the event cache's newest event was when the whole room was last
    /// read: reading it again from the newest chunk can stop there. `None`
    /// until one read reached the room's oldest cached event.
    pub(super) newest_read: Option<ReadPosition>,
    /// Events seen encrypted, to look at again once their keys may have come.
    #[serde(default)]
    pub(super) undecrypted: BTreeSet<String>,
    /// A read of the store that did not get to its end.
    #[serde(default)]
    pub(super) interrupted_read: Option<InterruptedRead>,
    /// When the oldest message that went into the index was sent.
    #[serde(default)]
    pub(super) oldest_indexed: Option<i64>,
    /// Whether the room's history is here from its very start, so that the
    /// server has nothing older to fetch.
    #[serde(default)]
    pub(super) history_complete: bool,
    /// The gaps in the event cache's store that are still to be filled in from
    /// the server, in the order they get their turn.
    #[serde(default)]
    pub(super) history_walks: Vec<HistoryWalk>,
    /// The gaps that are done, which stay in the store until pagination gets
    /// there.
    #[serde(default)]
    pub(super) walked_gaps: BTreeSet<String>,
}

impl RoomProgress {
    /// Where the next page starts: `None` for a history not begun yet, which
    /// an empty token stands for as well.
    pub(super) fn next_page_from(&self) -> Option<&str> {
        self.history_walks
            .first()
            .map(|walk| walk.from.as_str())
            .filter(|from| !from.is_empty())
    }

    pub(super) fn add_gap(&mut self, gap: String) {
        let known = self.walked_gaps.contains(&gap)
            || self.history_walks.iter().any(|walk| walk.gap == gap);
        if !known {
            self.history_walks.push(HistoryWalk {
                from: gap.clone(),
                gap,
            });
        }
    }

    pub(super) fn finish_walk(&mut self) {
        if !self.history_walks.is_empty() {
            let walk = self.history_walks.remove(0);
            self.walked_gaps.insert(walk.gap);
        }
    }

    /// A gap noted since this walk began can be above it, so the others get
    /// their walk too.
    pub(super) fn reached_the_start(&mut self) {
        self.finish_walk();
        self.history_complete = self.history_walks.is_empty();
    }

    /// Without a walk, the page was the first of a room with no gaps yet.
    pub(super) fn continue_walk(&mut self, from: String) {
        match self.history_walks.first_mut() {
            Some(walk) => walk.from = from,
            None => self.add_gap(from),
        }
    }
}

/// How far the history below a gap has been fetched.
#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub(super) struct HistoryWalk {
    /// The token of the gap, which tells it from the others.
    pub(super) gap: String,
    /// The token of the next page.
    pub(super) from: String,
}

/// Lets the next read of the store skip what this one read: from `newest`,
/// where it began, down to `reached`, the last chunk it finished.
#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub(super) struct InterruptedRead {
    pub(super) newest: ReadPosition,
    pub(super) reached: ReadPosition,
    /// The next read does not get to see the gap this stands for.
    #[serde(default)]
    pub(super) crossed_bridged_gap: bool,
}

/// An event and the chunk it was in. Chunk numbers start over when the cache
/// does, so only the event tells that a chunk is still the one that was read.
#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub(super) struct ReadPosition {
    pub(super) chunk: u64,
    pub(super) event_id: String,
}

/// What a batch does to a message.
#[derive(Debug, PartialEq)]
pub(super) enum IndexChange {
    Upsert {
        event_id: String,
        room_id: String,
        timestamp: i64,
        /// Separate texts, which a phrase cannot span.
        texts: Vec<String>,
        /// The edits of the message, whose redaction changes it although
        /// the cache no longer tells what a redacted edit belonged to.
        edits: Vec<String>,
    },
    Remove {
        event_id: String,
        room_id: String,
    },
}

impl IndexChange {
    /// When the message this writes was sent.
    pub(super) fn timestamp(&self) -> Option<i64> {
        match self {
            Self::Upsert { timestamp, .. } => Some(*timestamp),
            Self::Remove { .. } => None,
        }
    }
}

/// One result, in the order of the search.
#[derive(Debug, PartialEq)]
pub(super) struct IndexHit {
    pub(super) event_id: String,
    pub(super) timestamp: i64,
}

/// A result of a search of several rooms, and the room it is in.
#[derive(Debug, PartialEq)]
pub(super) struct RoomHit {
    pub(super) room_id: String,
    pub(super) hit: IndexHit,
}

/// Where a search goes on: at this time, past the results already handed out.
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Serialize)]
pub(super) struct HitPosition {
    pub(super) timestamp: i64,
    pub(super) seen_at_timestamp: Vec<String>,
}

#[derive(Clone, Copy)]
struct Fields {
    event_id: Field,
    room_id: Field,
    timestamp: Field,
    text: Field,
    edits: Field,
}

pub(super) struct MessageIndex {
    directory: MmapDirectory,
    reader: IndexReader,
    /// `None` once closed.
    writer: Mutex<Option<IndexWriter>>,
    #[cfg(test)]
    shape: WriterShape,
    fields: Fields,
}

fn schema() -> (Schema, Fields) {
    let mut builder = Schema::builder();
    let event_id = builder.add_text_field(EVENT_ID_FIELD, STRING | STORED);
    let room_id = builder.add_text_field(ROOM_ID_FIELD, STRING);
    let timestamp = builder.add_i64_field(TIMESTAMP_FIELD, INDEXED | FAST | STORED);
    let text_indexing = TextFieldIndexing::default()
        .set_tokenizer(TOKENIZER)
        .set_index_option(IndexRecordOption::WithFreqsAndPositions);
    let text = builder.add_text_field(
        TEXT_FIELD,
        TextOptions::default().set_indexing_options(text_indexing),
    );
    let edits = builder.add_text_field(EDITS_FIELD, STRING);
    let fields = Fields {
        event_id,
        room_id,
        timestamp,
        text,
        edits,
    };
    (builder.build(), fields)
}

impl MessageIndex {
    /// Opens the index at `path`, creating it when there is none. Fails on
    /// files that do not read as an index, and when the folder that holds the
    /// index is gone, as that means the account is.
    pub(super) fn open(path: &Path) -> tantivy::Result<Self> {
        match std::fs::create_dir(path) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error.into()),
        }
        let directory = MmapDirectory::open(path)?;
        let (schema, fields) = schema();
        let index = Index::open_or_create(directory.clone(), schema)?;
        index.tokenizers().register(TOKENIZER, MessageTokenizer);
        let shape = WRITER_SHAPE;
        let writer = index.writer_with_options(shape.options())?;
        let reader = index
            .reader_builder()
            .reload_policy(ReloadPolicy::Manual)
            .try_into()?;
        Ok(Self {
            directory,
            reader,
            writer: Mutex::new(Some(writer)),
            #[cfg(test)]
            shape,
            fields,
        })
    }

    /// How the writer was set up.
    #[cfg(test)]
    pub(super) fn writer_shape(&self) -> WriterShape {
        self.shape
    }

    /// Applies `changes` in order, visible to searches once this returns. A
    /// closed index ignores them. After a failure none of them took effect,
    /// and applying them again is what makes up for that.
    pub(super) fn apply(&self, changes: Vec<IndexChange>) -> tantivy::Result<()> {
        if changes.is_empty() {
            return Ok(());
        }
        let mut writer = self.writer.lock();
        let Some(writer) = writer.as_mut() else {
            return Ok(());
        };
        if let Err(error) = self.write(writer, changes) {
            writer.rollback()?;
            return Err(error);
        }
        self.reader.reload()
    }

    fn write(&self, writer: &mut IndexWriter, changes: Vec<IndexChange>) -> tantivy::Result<()> {
        for change in changes {
            match change {
                IndexChange::Remove { event_id, room_id } => {
                    writer.delete_query(Box::new(self.message_query(&room_id, &event_id)))?;
                }
                IndexChange::Upsert {
                    event_id,
                    room_id,
                    timestamp,
                    texts,
                    edits,
                } => {
                    writer.delete_term(self.event_term(&event_id));
                    let mut document = TantivyDocument::default();
                    document.add_text(self.fields.event_id, event_id);
                    document.add_text(self.fields.room_id, room_id);
                    document.add_i64(self.fields.timestamp, timestamp);
                    for text in texts {
                        document.add_text(self.fields.text, text);
                    }
                    for edit in edits {
                        document.add_text(self.fields.edits, edit);
                    }
                    writer.add_document(document)?;
                }
            }
        }
        writer.commit()?;
        Ok(())
    }

    fn event_term(&self, event_id: &str) -> Term {
        Term::from_field_text(self.fields.event_id, event_id)
    }

    /// A redaction names any event id it likes, so it only reaches into its
    /// own room.
    fn message_query(&self, room_id: &str, event_id: &str) -> BooleanQuery {
        BooleanQuery::new(vec![
            (Occur::Must, self.room_query(room_id)),
            (
                Occur::Must,
                Box::new(TermQuery::new(
                    self.event_term(event_id),
                    IndexRecordOption::Basic,
                )),
            ),
        ])
    }

    fn room_term(&self, room_id: &str) -> Term {
        Term::from_field_text(self.fields.room_id, room_id)
    }

    fn room_query(&self, room_id: &str) -> Box<dyn Query> {
        Box::new(TermQuery::new(
            self.room_term(room_id),
            IndexRecordOption::Basic,
        ))
    }

    /// The message of the room that `edit_id` edits, as far as it was indexed
    /// with that edit.
    pub(super) fn message_edited_by(
        &self,
        room_id: &str,
        edit_id: &str,
    ) -> tantivy::Result<Option<String>> {
        let query = BooleanQuery::new(vec![
            (Occur::Must, self.room_query(room_id)),
            (
                Occur::Must,
                Box::new(TermQuery::new(
                    Term::from_field_text(self.fields.edits, edit_id),
                    IndexRecordOption::Basic,
                )),
            ),
        ]);
        let searcher = self.reader.searcher();
        let found: Vec<(Option<i64>, DocAddress)> = searcher.search(
            &query,
            &TopDocs::with_limit(1).order_by_fast_field::<i64>(TIMESTAMP_FIELD, Order::Desc),
        )?;
        let Some((_, address)) = found.first() else {
            return Ok(None);
        };
        let document: TantivyDocument = searcher.doc(*address)?;
        Ok(document
            .get_first(self.fields.event_id)
            .and_then(|value| value.as_str())
            .map(str::to_owned))
    }

    /// Those of `event_ids` that are in the index as messages of the room.
    pub(super) fn indexed_messages(
        &self,
        room_id: &str,
        event_ids: &[String],
    ) -> tantivy::Result<HashSet<String>> {
        if event_ids.is_empty() {
            return Ok(HashSet::new());
        }
        let terms = event_ids.iter().map(|id| self.event_term(id));
        let query = BooleanQuery::new(vec![
            (Occur::Must, self.room_query(room_id)),
            (Occur::Must, Box::new(TermSetQuery::new(terms))),
        ]);
        let searcher = self.reader.searcher();
        let found: Vec<(Option<i64>, DocAddress)> = searcher.search(
            &query,
            &TopDocs::with_limit(event_ids.len())
                .order_by_fast_field::<i64>(TIMESTAMP_FIELD, Order::Desc),
        )?;
        found
            .into_iter()
            .map(|(_, address)| {
                let document: TantivyDocument = searcher.doc(address)?;
                Ok(document
                    .get_first(self.fields.event_id)
                    .and_then(|value| value.as_str())
                    .map(str::to_owned))
            })
            .filter_map(Result::transpose)
            .collect()
    }

    /// The newest `limit` messages of the room that have all of `groups`,
    /// from `position` on.
    pub(super) fn search(
        &self,
        room_id: &str,
        groups: &[Vec<String>],
        position: Option<&HitPosition>,
        limit: usize,
    ) -> tantivy::Result<Vec<IndexHit>> {
        let query = self.query(self.room_query(room_id), groups, position);
        let found = self.newest(&self.reader.searcher(), &query, position, limit)?;
        Ok(found.into_iter().map(|(_, hit)| hit).collect())
    }

    /// The newest `limit` messages of any of the rooms that have all of
    /// `groups`, from `position` on, in one query whatever the number of
    /// rooms.
    pub(super) fn search_rooms(
        &self,
        room_ids: &[String],
        groups: &[Vec<String>],
        position: Option<&HitPosition>,
        limit: usize,
    ) -> tantivy::Result<Vec<RoomHit>> {
        let rooms = room_ids.iter().map(|room_id| self.room_term(room_id));
        let query = self.query(Box::new(TermSetQuery::new(rooms)), groups, position);
        let searcher = self.reader.searcher();
        let found = self.newest(&searcher, &query, position, limit)?;
        let addresses: Vec<DocAddress> = found.iter().map(|(address, _)| *address).collect();
        let mut rooms = self.rooms_of(&searcher, room_ids, &addresses)?;
        Ok(found
            .into_iter()
            .filter_map(|(address, hit)| {
                Some(RoomHit {
                    room_id: rooms.remove(&address)?,
                    hit,
                })
            })
            .collect())
    }

    fn newest(
        &self,
        searcher: &Searcher,
        query: &BooleanQuery,
        position: Option<&HitPosition>,
        limit: usize,
    ) -> tantivy::Result<Vec<(DocAddress, IndexHit)>> {
        let seen = position.map_or(0, |position| position.seen_at_timestamp.len());
        let found: Vec<(Option<i64>, DocAddress)> = searcher.search(
            query,
            &TopDocs::with_limit(limit + seen)
                .order_by_fast_field::<i64>(TIMESTAMP_FIELD, Order::Desc),
        )?;
        let mut hits = Vec::with_capacity(found.len());
        for (timestamp, address) in found {
            let document: TantivyDocument = searcher.doc(address)?;
            let event_id = document
                .get_first(self.fields.event_id)
                .and_then(|value| value.as_str())
                .map(str::to_owned);
            let (Some(event_id), Some(timestamp)) = (event_id, timestamp) else {
                continue;
            };
            let was_seen = position.is_some_and(|position| {
                position.timestamp == timestamp && position.seen_at_timestamp.contains(&event_id)
            });
            if !was_seen {
                let hit = IndexHit {
                    event_id,
                    timestamp,
                };
                hits.push((address, hit));
            }
        }
        hits.truncate(limit);
        Ok(hits)
    }

    /// Which of the rooms each document is in. A document does not store its
    /// room, so this asks each room's postings for the documents instead,
    /// which takes one pass over them per room and segment.
    fn rooms_of(
        &self,
        searcher: &Searcher,
        room_ids: &[String],
        addresses: &[DocAddress],
    ) -> tantivy::Result<HashMap<DocAddress, String>> {
        let mut by_segment: BTreeMap<u32, Vec<u32>> = BTreeMap::new();
        for address in addresses {
            by_segment
                .entry(address.segment_ord)
                .or_default()
                .push(address.doc_id);
        }
        let mut rooms = HashMap::with_capacity(addresses.len());
        for (segment_ord, mut documents) in by_segment {
            documents.sort_unstable();
            let postings = searcher
                .segment_reader(segment_ord)
                .inverted_index(self.fields.room_id)?;
            for room_id in room_ids {
                if rooms.len() == addresses.len() {
                    return Ok(rooms);
                }
                let term = self.room_term(room_id);
                let Some(mut of_room) = postings.read_postings(&term, IndexRecordOption::Basic)?
                else {
                    continue;
                };
                for doc_id in &documents {
                    if of_room.doc() <= *doc_id && of_room.seek(*doc_id) == *doc_id {
                        rooms.insert(DocAddress::new(segment_ord, *doc_id), room_id.clone());
                    }
                }
            }
        }
        Ok(rooms)
    }

    fn query(
        &self,
        rooms: Box<dyn Query>,
        groups: &[Vec<String>],
        position: Option<&HitPosition>,
    ) -> BooleanQuery {
        let mut clauses: Vec<(Occur, Box<dyn Query>)> = vec![(Occur::Must, rooms)];
        for group in groups {
            clauses.push((Occur::Must, self.group_query(group)));
        }
        if let Some(position) = position {
            let until = Term::from_field_i64(self.fields.timestamp, position.timestamp);
            clauses.push((
                Occur::Must,
                Box::new(RangeQuery::new(Bound::Unbounded, Bound::Included(until))),
            ));
        }
        BooleanQuery::new(clauses)
    }

    fn group_query(&self, group: &[String]) -> Box<dyn Query> {
        let mut terms: Vec<Term> = group
            .iter()
            .map(|term| Term::from_field_text(self.fields.text, term))
            .collect();
        match (terms.pop(), terms.is_empty()) {
            (Some(only), true) => Box::new(TermQuery::new(
                only,
                IndexRecordOption::WithFreqsAndPositions,
            )),
            (Some(last), false) => {
                terms.push(last);
                Box::new(PhraseQuery::new(terms))
            }
            (None, _) => Box::new(BooleanQuery::new(Vec::new())),
        }
    }

    pub(super) fn read_progress(&self) -> IndexProgress {
        // Windows refuses to replace a file another handle has open, so a read
        // and `write_progress` must not overlap.
        let _writer = self.writer.lock();
        self.directory
            .atomic_read(Path::new(PROGRESS_FILE))
            .ok()
            .and_then(|contents| serde_json::from_slice(&contents).ok())
            .unwrap_or_default()
    }

    pub(super) fn write_progress(&self, progress: &IndexProgress) -> std::io::Result<()> {
        let contents = serde_json::to_vec(progress).map_err(std::io::Error::other)?;
        let writer = self.writer.lock();
        if writer.is_none() {
            return Ok(());
        }
        self.directory
            .atomic_write(Path::new(PROGRESS_FILE), &contents)
    }

    /// Ends the writer's threads and releases its lock, waiting for a write
    /// in progress. Blocks.
    pub(super) fn close(&self) {
        if let Some(writer) = self.writer.lock().take()
            && let Err(error) = writer.wait_merging_threads()
        {
            eprintln!("meteor: closing the search index failed: {error}");
        }
    }
}

impl Drop for MessageIndex {
    fn drop(&mut self) {
        self.close();
    }
}
