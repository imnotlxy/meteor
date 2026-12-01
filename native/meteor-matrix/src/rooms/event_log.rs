//! The live end of a room's stored timeline: what the room list reads unread
//! counts and previews from.

use super::{account::AccountView, push::RoomPush};
use meteor_rules::{
    edits::{EditCandidate, EditEvent, valid_edits_latest_first},
    verdict::{EventFacts, RelationKind, TypeKind},
};
use meteor_store::{
    ChunkEventPosition, ChunkRow, ReadTx, ReplayableTx, StoreError, StoredEvent, ThreadCountRow,
};
use ruma::{
    CanonicalJsonObject, EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, RoomId,
    RoomVersionId, UserId,
    canonical_json::{RedactedBecause, redact_in_place},
    events::StateEventType,
    events::{AnySyncTimelineEvent, TimelineEventType, relation::RelationType},
    room_version_rules::RedactionRules,
    serde::Raw,
};
use serde::Deserialize;
use serde_json::{
    json,
    value::{RawValue, to_raw_value},
};
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::ControlFlow,
};

/// Keeps a chunk's row of events short enough to read in one go.
const CHUNK_CAPACITY: u32 = 128;
/// Most walks stop after an event or two, and an event can be large.
const FIRST_WALK_PAGE: u32 = 8;

#[derive(Deserialize)]
struct EventHead {
    event_id: OwnedEventId,
    sender: OwnedUserId,
    origin_server_ts: MilliSecondsSinceUnixEpoch,
    #[serde(rename = "type")]
    event_type: TimelineEventType,
    #[serde(default)]
    content: ContentHead,
    #[serde(default)]
    unsigned: UnsignedHead,
}

#[derive(Default, Deserialize)]
struct UnsignedHead {
    redacted_because: Option<serde::de::IgnoredAny>,
}

#[derive(Default, Deserialize)]
struct ContentHead {
    #[serde(rename = "m.relates_to")]
    relation: Option<RelationHead>,
    session_id: Option<String>,
}

#[derive(Deserialize)]
struct RelationHead {
    rel_type: Option<RelationType>,
    event_id: Option<OwnedEventId>,
}

/// An event of a timeline as it first gets stored. Without an ID or a sender
/// it can't be told from any other, so it is left out.
pub(crate) fn stored_event(
    room_id: &RoomId,
    raw: &Raw<AnySyncTimelineEvent>,
) -> Option<StoredEvent> {
    let head = raw.deserialize_as_unchecked::<EventHead>().ok()?;
    let (relates_to, rel_type) = relation_of(head.content.relation);
    let thread_root = thread_root_of(relates_to.as_ref(), rel_type.as_ref());
    let utd_session_id = (head.event_type == TimelineEventType::RoomEncrypted)
        .then_some(head.content.session_id)
        .flatten();
    let mut event = StoredEvent {
        room_id: room_id.to_owned(),
        event_id: head.event_id,
        sender: head.sender,
        ts: head.origin_server_ts,
        event_type: head.event_type,
        raw: raw.clone(),
        decrypted: None,
        utd_session_id,
        encryption_info: None,
        relates_to,
        rel_type,
        thread_root,
        push_actions: None,
        redacted: head.unsigned.redacted_because.is_some(),
    };
    // Listed with what relates to the target: whoever loads the target has to
    // know of the redaction, whichever order the two arrived in.
    event.relates_to = event.relates_to.take().or_else(|| redaction_target(&event));
    Some(event)
}

fn relation_of(relation: Option<RelationHead>) -> (Option<OwnedEventId>, Option<RelationType>) {
    relation.map_or((None, None), |relation| {
        (relation.event_id, relation.rel_type)
    })
}

fn thread_root_of(
    relates_to: Option<&OwnedEventId>,
    rel_type: Option<&RelationType>,
) -> Option<OwnedEventId> {
    relates_to
        .filter(|_| rel_type == Some(&RelationType::Thread))
        .cloned()
}

/// Takes in what decrypting `event` gave. The clear event says what it relates
/// to, as the wire event need not: reactions and edits can be anything once
/// decrypted. Where the wire event names a relation the clear one lost, the
/// wire's stands, so that decrypting never takes an event out of its thread.
pub(crate) fn with_decrypted(
    event: &StoredEvent,
    decrypted: Raw<AnySyncTimelineEvent>,
    encryption_info: Vec<u8>,
) -> StoredEvent {
    let relation = decrypted
        .deserialize_as_unchecked::<EventHead>()
        .ok()
        .and_then(|head| head.content.relation);
    let (relates_to, rel_type) = match relation_of(relation) {
        (Some(relates_to), rel_type) => (Some(relates_to), rel_type),
        (None, _) => (event.relates_to.clone(), event.rel_type.clone()),
    };
    StoredEvent {
        thread_root: thread_root_of(relates_to.as_ref(), rel_type.as_ref()),
        relates_to,
        rel_type,
        decrypted: Some(decrypted),
        utd_session_id: None,
        encryption_info: Some(encryption_info),
        ..event.clone()
    }
}

/// The event as readers should see it: decrypted where that worked.
pub(crate) fn effective_raw(event: &StoredEvent) -> &Raw<AnySyncTimelineEvent> {
    event.decrypted.as_ref().unwrap_or(&event.raw)
}

/// The type the event has once decrypted.
pub(crate) fn effective_type(event: &StoredEvent) -> TimelineEventType {
    event
        .decrypted
        .as_ref()
        .and_then(|raw| raw.get_field::<TimelineEventType>("type").ok().flatten())
        .unwrap_or_else(|| event.event_type.clone())
}

/// The key to the event has not arrived, or never will.
pub(crate) fn is_undecrypted(event: &StoredEvent) -> bool {
    event.event_type == TimelineEventType::RoomEncrypted && event.decrypted.is_none()
}

/// What judging `event` takes, read off the store's form of it. `redacts`
/// is whether [`redaction_target`] names something, and `known_redacted`
/// what the reader knows beyond the stored copy, such as a redaction it met
/// on its way to the event.
pub(crate) fn stored_facts(
    event: &StoredEvent,
    redacts: bool,
    known_redacted: bool,
    sender_ignored: bool,
) -> EventFacts {
    EventFacts {
        kind: TypeKind::of(&effective_type(event)),
        undecrypted: is_undecrypted(event),
        relation: event.rel_type.as_ref().map(RelationKind::of),
        redacts,
        redacted: event.redacted || known_redacted,
        in_thread: event.thread_root.is_some(),
        sender_ignored,
    }
}

/// The event as the rules for edits take it.
pub(crate) fn edit_event(event: &StoredEvent) -> EditEvent<'_> {
    EditEvent {
        raw: effective_raw(event),
        encrypted: event.decrypted.is_some(),
    }
}

/// Those of `standing` that are valid edits of `original`, the latest
/// first, by the same choice as the timeline's. `standing` leaves out what
/// a redaction took back.
pub(crate) fn valid_edits<'e>(
    original: EditEvent<'_>,
    standing: impl IntoIterator<Item = &'e StoredEvent>,
) -> impl Iterator<Item = &'e StoredEvent> {
    valid_edits_latest_first(original, standing, |edit: &StoredEvent| EditCandidate {
        event: edit_event(edit),
        ts: edit.ts,
        event_id: &edit.event_id,
    })
}

/// The event a redaction takes away.
pub(crate) fn redaction_target(event: &StoredEvent) -> Option<OwnedEventId> {
    if event.event_type != TimelineEventType::RoomRedaction {
        return None;
    }
    redacts(&event.raw)
}

/// [`redaction_target`] of an event as sync sent it.
pub(super) fn raw_redaction_target<T>(event: &Raw<T>) -> Option<OwnedEventId> {
    let event_type = event.get_field::<TimelineEventType>("type").ok().flatten();
    (event_type? == TimelineEventType::RoomRedaction)
        .then(|| redacts(event))
        .flatten()
}

/// Older rooms name the event next to the content, newer ones inside it.
fn redacts<T>(event: &Raw<T>) -> Option<OwnedEventId> {
    let beside_content = event.get_field::<OwnedEventId>("redacts").ok().flatten();
    beside_content.or_else(|| {
        let content = event
            .get_field::<serde_json::Value>("content")
            .ok()
            .flatten()?;
        EventId::parse(content.get("redacts")?.as_str()?).ok()
    })
}

/// The type, state key and ID of a state event as sync sent it.
pub(super) fn state_head<T>(event: &Raw<T>) -> Option<(StateEventType, String, OwnedEventId)> {
    Some((
        event.get_field("type").ok().flatten()?,
        event.get_field("state_key").ok().flatten()?,
        event.get_field("event_id").ok().flatten()?,
    ))
}

/// What the server bundled of the thread an event starts.
#[derive(Clone, Debug, Default)]
pub(crate) struct BundledThread {
    pub(crate) count: u64,
    /// When the latest reply it knew of was sent. Some homeservers only give
    /// that reply's content.
    pub(crate) latest: Option<MilliSecondsSinceUnixEpoch>,
    pub(crate) latest_id: Option<OwnedEventId>,
}

#[derive(Deserialize)]
struct BundledHead {
    unsigned: Option<BundledUnsigned>,
}

#[derive(Deserialize)]
struct BundledUnsigned {
    #[serde(rename = "m.relations")]
    relations: Option<BundledRelations>,
}

#[derive(Deserialize)]
struct BundledRelations {
    #[serde(rename = "m.thread")]
    thread: Option<BundledSummary>,
}

#[derive(Deserialize)]
struct BundledSummary {
    count: Option<u64>,
    latest_event: Option<BundledLatest>,
}

#[derive(Deserialize)]
struct BundledLatest {
    event_id: Option<OwnedEventId>,
    origin_server_ts: Option<MilliSecondsSinceUnixEpoch>,
}

pub(crate) fn bundled_thread_of(raw: &Raw<AnySyncTimelineEvent>) -> Option<BundledThread> {
    let summary = raw
        .deserialize_as_unchecked::<BundledHead>()
        .ok()?
        .unsigned?
        .relations?
        .thread?;
    let (latest_id, latest) = summary.latest_event.map_or((None, None), |latest| {
        (latest.event_id, latest.origin_server_ts)
    });
    Some(BundledThread {
        count: summary.count.unwrap_or_default(),
        latest,
        latest_id,
    })
}

/// What `bundled` says of the thread of `thread_root`. Which redactions the
/// server knew of when it answered is not known.
pub(crate) fn thread_count_of(
    room_id: &RoomId,
    thread_root: &EventId,
    bundled: BundledThread,
) -> ThreadCountRow {
    ThreadCountRow {
        room_id: room_id.to_owned(),
        thread_root: thread_root.to_owned(),
        replies: bundled.count,
        until: bundled.latest,
        redacted: None,
        listed: Vec::new(),
    }
}

/// What became of a copy of an event on reaching the store.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Merged {
    /// The store did not hold the event.
    New,
    /// The store did not hold the event, and held its redaction: what is
    /// stored of it now is what that leaves, not the copy.
    NewRedacted,
    /// The store has the event, and what it has stands.
    Known,
    /// The copy is what a redaction left of the event the store held, which
    /// takes the place of it and of what decrypting it gave.
    Redacted,
}

/// Merges the content of a copy, wherever in the timeline it ends up. Which
/// copies may replace which has nothing to do with whether the event needs a
/// new place, so a repeated event can still carry its redaction.
fn merge_content(
    tx: &mut ReplayableTx<'_>,
    copy: &StoredEvent,
    own_user: &UserId,
) -> Result<Merged, StoreError> {
    if tx.insert_event(copy)? {
        if let Some(bundled) = bundled_thread_of(&copy.raw) {
            tx.put_thread_count(&thread_count_of(&copy.room_id, &copy.event_id, bundled))?;
        }
        let taken_back = apply_stored_redaction(tx, copy, own_user)?;
        return Ok(if taken_back {
            Merged::NewRedacted
        } else {
            Merged::New
        });
    }
    if copy.redacted
        && let Some(held) = tx.event(&copy.room_id, &copy.event_id)?
        && !held.redacted
    {
        let judged = StoredEvent {
            push_actions: last_judgement(tx, &held, own_user)?,
            ..copy.clone()
        };
        if tx.redact_event(&judged)? {
            return Ok(Merged::Redacted);
        }
    }
    Ok(Merged::Known)
}

/// The push rules can't judge what a redaction leaves, and the counts go on
/// by what they said of the event until the user reads it.
fn last_judgement(
    tx: &ReadTx<'_>,
    event: &StoredEvent,
    own_user: &UserId,
) -> Result<Option<Vec<u8>>, StoreError> {
    let Some(room) = tx.room(&event.room_id)? else {
        return Ok(None);
    };
    let account = AccountView::read(tx, own_user)?;
    let push = RoomPush::of(tx, &room, &account)?;
    Ok(serde_json::to_vec(&push.actions(effective_raw(event))).ok())
}

/// A redaction takes the words of its target off the disk at once, in
/// whichever order the two reach the store. What shows goes by the redaction
/// event, which reaches the timeline as any other. Tells whether `new` is
/// the event that lost its words.
fn apply_stored_redaction(
    tx: &mut ReplayableTx<'_>,
    new: &StoredEvent,
    own_user: &UserId,
) -> Result<bool, StoreError> {
    let room_id = &new.room_id;
    let (target, redaction) = match redaction_target(new) {
        Some(target_id) => (tx.event(room_id, &target_id)?, Some(new.clone())),
        None if new.redacted => return Ok(false),
        None => (Some(new.clone()), tx.redaction_of(room_id, &new.event_id)?),
    };
    let mut new_was_redacted = false;
    if let (Some(target), Some(redaction)) = (target, redaction) {
        let copy = StoredEvent {
            push_actions: last_judgement(tx, &target, own_user)?,
            ..redacted_copy(tx, &target, &redaction)?
        };
        new_was_redacted = tx.redact_event(&copy)? && copy.event_id == new.event_id;
    }
    Ok(new_was_redacted)
}

/// What `redaction` leaves of `target`, as a server would send it.
fn redacted_copy(
    tx: &ReadTx<'_>,
    target: &StoredEvent,
    redaction: &StoredEvent,
) -> Result<StoredEvent, StoreError> {
    let rules = redaction_rules_of(tx, &target.room_id)?;
    let because = redaction
        .raw
        .deserialize_as_unchecked::<CanonicalJsonObject>();
    let copy = target
        .raw
        .deserialize_as_unchecked::<CanonicalJsonObject>()
        .ok()
        .zip(because.ok())
        .and_then(|(mut event, because)| {
            let because = RedactedBecause::from_json(because);
            redact_in_place(&mut event, &rules, Some(because)).ok()?;
            Raw::new(&event).ok().map(Raw::cast_unchecked)
        });
    let raw = copy.unwrap_or_else(|| bare_copy(target, redaction));
    Ok(StoredEvent {
        raw,
        redacted: true,
        ..target.clone()
    })
}

/// For an event outside canonical JSON, whose copy keeps what tells it from
/// other events and nothing that anyone wrote.
fn bare_copy(target: &StoredEvent, redaction: &StoredEvent) -> Raw<AnySyncTimelineEvent> {
    let copy = json!({
        "event_id": target.event_id,
        "sender": target.sender,
        "origin_server_ts": target.ts,
        "type": target.event_type.to_string(),
        "content": {},
        "unsigned": { "redacted_because": redaction.raw },
    });
    Raw::from_json(to_raw_value(&copy).unwrap_or_else(|_| RawValue::NULL.to_owned()))
}

/// A room that does not say goes by the rules of the current versions.
fn redaction_rules_of(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<RedactionRules, StoreError> {
    let create = tx.state_event(room_id, &StateEventType::RoomCreate, "")?;
    let version = create.and_then(|create| {
        let content = create
            .raw
            .get_field::<serde_json::Value>("content")
            .ok()??;
        RoomVersionId::try_from(content.get("room_version")?.as_str()?).ok()
    });
    let rules = version.and_then(|version| version.rules());
    Ok(rules.map_or(RedactionRules::V11, |rules| rules.redaction))
}

/// What a sync response did to the room's timeline.
#[derive(Default)]
pub(crate) struct LiveAppend {
    /// Events new to the timeline, oldest first.
    pub(crate) fresh: Vec<StoredEvent>,
    /// Events stood elsewhere in the timeline than they do now.
    pub(crate) moved: bool,
    /// Stored events that a copy showed to have been redacted.
    pub(crate) redacted: Vec<OwnedEventId>,
    /// An event of `fresh` came after its redaction, so what the store holds
    /// of it is not the copy listed there.
    pub(crate) fresh_taken_back: bool,
    pub(crate) gap_added: bool,
}

/// Adds what a sync response brought to the end of the room's timeline.
/// Events it knows already move to the end, as the server now puts them
/// there, and keep what decrypting them gave. A `limited` answer skipped
/// events, which `prev_batch` leads back to, as it does to all of a history
/// not begun yet. Without either it skipped nothing: an answer for the receipts
/// of a room carries the token too. Neither did one starting on a known event,
/// as the first answer of a new connection does. A batch of nothing but known
/// events keeps their places: servers repeat the latest events on reconnecting.
pub(crate) fn append_live(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    timeline: &[Raw<AnySyncTimelineEvent>],
    prev_batch: Option<&str>,
    limited: bool,
    own_user: &UserId,
) -> Result<LiveAppend, StoreError> {
    let mut appended = LiveAppend::default();
    let mut positions = BTreeMap::new();
    let mut stored_before = BTreeSet::new();
    let mut copies = Vec::new();
    for raw in timeline {
        let Some(copy) = stored_event(room_id, raw) else {
            continue;
        };
        if !positions.contains_key(&copy.event_id) {
            let position = tx.event_position(room_id, &copy.event_id)?;
            positions.insert(copy.event_id.clone(), position);
        }
        let merged = merge_content(tx, &copy, own_user)?;
        match merged {
            Merged::Redacted => appended.redacted.push(copy.event_id.clone()),
            Merged::NewRedacted => appended.fresh_taken_back = true,
            Merged::New | Merged::Known => {}
        }
        if matches!(merged, Merged::Known | Merged::Redacted) {
            stored_before.insert(copy.event_id.clone());
        }
        copies.push(copy);
    }

    let mut seen = BTreeSet::new();
    copies.reverse();
    copies.retain(|copy| seen.insert(copy.event_id.clone()));
    copies.reverse();

    let known: Vec<ChunkEventPosition> = positions.values().copied().flatten().collect();
    if !copies.is_empty() && known.len() == copies.len() {
        return Ok(appended);
    }
    let starts_on_known_event = copies
        .first()
        .is_some_and(|oldest| matches!(positions.get(&oldest.event_id), Some(Some(_))));
    for position in &known {
        tx.remove_chunk_event(room_id, *position)?;
    }
    appended.moved |= !known.is_empty();

    let history_unknown = copies.is_empty() && tx.last_chunk(room_id)?.is_none();
    let skipped = limited && !(starts_on_known_event && ends_on_an_event(tx, room_id)?);
    let gap = prev_batch.filter(|_| skipped || history_unknown);
    if let Some(token) = gap {
        append_gap(tx, room_id, token)?;
        appended.gap_added = true;
    }
    let mut tail = None;
    for copy in copies {
        let at = next_position(tx, room_id, &mut tail)?;
        tx.put_chunk_event(room_id, at, &copy.event_id)?;
        if !stored_before.contains(&copy.event_id) {
            appended.fresh.push(copy);
        } else if positions.get(&copy.event_id) == Some(&None) {
            // Fetched on its own earlier, so what the store holds may be more
            // than this copy.
            appended.moved = true;
        }
    }
    Ok(appended)
}

/// Whether what comes next directly follows an event, rather than a gap or
/// the beginning of what is known.
fn ends_on_an_event(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<bool, StoreError> {
    let mut tail = tx.last_chunk(room_id)?;
    while let Some(chunk) = tail {
        if chunk.gap_token.is_some() {
            return Ok(false);
        }
        if tx.chunk_fill(room_id, chunk.chunk_id)?.0 > 0 {
            return Ok(true);
        }
        tail = chunk
            .prev
            .map(|prev| tx.chunk(room_id, prev))
            .transpose()?
            .flatten();
    }
    Ok(false)
}

fn fresh_chunk_id(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<i64, StoreError> {
    Ok(tx.last_chunk_id(room_id)?.map_or(0, |last| last + 1))
}

fn append_chunk(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    gap_token: Option<String>,
) -> Result<i64, StoreError> {
    let chunk_id = fresh_chunk_id(tx, room_id)?;
    let last = tx.last_chunk(room_id)?;
    tx.put_chunk(&ChunkRow {
        room_id: room_id.to_owned(),
        chunk_id,
        prev: last.as_ref().map(|chunk| chunk.chunk_id),
        next: None,
        gap_token,
    })?;
    if let Some(mut last) = last {
        last.next = Some(chunk_id);
        tx.put_chunk(&last)?;
    }
    Ok(chunk_id)
}

/// What stands at the end with nothing after it is one hole with the new gap:
/// events moved out of it, and its tokens only lead over them again.
fn append_gap(tx: &mut ReplayableTx<'_>, room_id: &RoomId, token: &str) -> Result<(), StoreError> {
    while let Some(tail) = tx.last_chunk(room_id)? {
        if tail.gap_token.is_none() && tx.chunk_fill(room_id, tail.chunk_id)?.0 > 0 {
            break;
        }
        if let Some(mut before) = tail
            .prev
            .map(|prev| tx.chunk(room_id, prev))
            .transpose()?
            .flatten()
        {
            before.next = None;
            tx.put_chunk(&before)?;
        }
        tx.remove_chunk(room_id, tail.chunk_id)?;
    }
    append_chunk(tx, room_id, Some(token.to_owned())).map(|_| ())
}

/// The end of the timeline while a batch is appended to it, which nothing
/// else writes to meanwhile.
struct Tail {
    chunk_id: i64,
    events: u64,
    after_last: i64,
}

/// Where the next event of a batch goes. The end is read for the first of
/// them, and from then on it is where the last one went.
fn next_position(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    tail: &mut Option<Tail>,
) -> Result<ChunkEventPosition, StoreError> {
    if tail.is_none()
        && let Some(last) = tx.last_chunk(room_id)?.filter(|c| c.gap_token.is_none())
    {
        let (events, after_last) = tx.chunk_fill(room_id, last.chunk_id)?;
        *tail = Some(Tail {
            chunk_id: last.chunk_id,
            events,
            after_last,
        });
    }
    let tail = match tail {
        Some(tail) if tail.events < u64::from(CHUNK_CAPACITY) => tail,
        _ => tail.insert(Tail {
            chunk_id: append_chunk(tx, room_id, None)?,
            events: 0,
            after_last: 0,
        }),
    };
    let at = ChunkEventPosition {
        chunk_id: tail.chunk_id,
        position: tail.after_last,
    };
    tail.events += 1;
    tail.after_last += 1;
    Ok(at)
}

/// How a walk over the timeline ended.
pub(crate) enum Walked<B> {
    Stopped {
        stopped: B,
        /// The walk passed a gap on its way.
        history_missing: bool,
    },
    /// Every stored event was visited.
    Finished {
        /// The stored events are not all there is: a gap stands somewhere.
        history_missing: bool,
    },
}

/// Visits the stored events from the newest on, reading them in pages that
/// grow with the walk.
pub(crate) fn walk_newest_first<B>(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    mut visit: impl FnMut(&StoredEvent) -> Result<ControlFlow<B>, StoreError>,
) -> Result<Walked<B>, StoreError> {
    let mut history_missing = false;
    let mut page_size = FIRST_WALK_PAGE;
    let mut next = tx.last_chunk(room_id)?;
    while let Some(chunk) = next {
        history_missing |= chunk.gap_token.is_some();
        let mut before = None;
        while chunk.gap_token.is_none() {
            let page = tx.chunk_events_newest_first(room_id, chunk.chunk_id, before, page_size)?;
            let is_last_page = page.len() < page_size as usize;
            before = page.last().map(|(position, _)| *position);
            for (_, event) in &page {
                if let ControlFlow::Break(stopped) = visit(event)? {
                    return Ok(Walked::Stopped {
                        stopped,
                        history_missing,
                    });
                }
            }
            page_size = (page_size * 2).min(CHUNK_CAPACITY);
            if is_last_page {
                break;
            }
        }
        next = match chunk.prev {
            Some(prev) => tx.chunk(room_id, prev)?,
            None => None,
        };
    }
    Ok(Walked::Finished { history_missing })
}

/// The oldest gap, where looking further back has to start.
pub(crate) fn oldest_gap(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
) -> Result<Option<ChunkRow>, StoreError> {
    let chunks: BTreeMap<i64, ChunkRow> = tx
        .chunks(room_id)?
        .into_iter()
        .map(|chunk| (chunk.chunk_id, chunk))
        .collect();
    let mut oldest = None;
    let mut next = chunks.values().find(|chunk| chunk.next.is_none());
    while let Some(chunk) = next {
        if chunk.gap_token.is_some() {
            oldest = Some(chunk.clone());
        }
        next = chunk.prev.and_then(|prev| chunks.get(&prev));
    }
    Ok(oldest)
}

/// Stores an event on its own, outside of the timeline's order, for what
/// relates to it. Its place comes when the timeline gets that far.
///
/// Returns whether the event turned out to have been redacted.
pub(crate) fn store_unplaced(
    tx: &mut ReplayableTx<'_>,
    event: &StoredEvent,
    own_user: &UserId,
) -> Result<bool, StoreError> {
    Ok(merge_content(tx, event, own_user)? == Merged::Redacted)
}

/// The gap standing for all of a room's history, for a room whose log hasn't
/// started: its token is empty, as the server starts from the end.
pub(crate) fn gap_of_empty_log(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
) -> Result<ChunkRow, StoreError> {
    let chunk_id = fresh_chunk_id(tx, room_id)?;
    let gap = ChunkRow {
        room_id: room_id.to_owned(),
        chunk_id,
        prev: None,
        next: None,
        gap_token: Some(String::new()),
    };
    tx.put_chunk(&gap)?;
    Ok(gap)
}

/// Puts a page of history that was fetched for some other reason than
/// closing a gap where the timeline would have put it, so that paginating
/// there later costs no request. The page fits behind a gap that it was
/// fetched `from`, or behind one whose next event the page holds: `/messages`
/// hands out an unbroken run of history, so what follows that event in the
/// page is what lies behind the gap. A page that fits nowhere stays unplaced.
///
/// Returns the events the page added to the timeline.
pub(crate) fn place_history_page(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    from: Option<&str>,
    newest_first: &[Raw<AnySyncTimelineEvent>],
    end: Option<&str>,
    own_user: &UserId,
) -> Result<Vec<OwnedEventId>, StoreError> {
    let Some((gap, behind)) = gap_the_page_fits(tx, room_id, from, newest_first)? else {
        return Ok(Vec::new());
    };
    let behind_gap = &newest_first[behind..];
    if behind_gap.is_empty()
        && let Some(end) = end
    {
        // Nothing new to place, but the gap now leads on from where the page
        // ended, which is where whoever fetched it goes on from.
        tx.put_chunk(&ChunkRow {
            gap_token: Some(end.to_owned()),
            ..gap
        })?;
        return Ok(Vec::new());
    }
    Ok(fill_gap(tx, &gap, behind_gap, end, own_user)?.placed)
}

/// The gap a page fits behind, and where in the page that begins.
fn gap_the_page_fits(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    from: Option<&str>,
    newest_first: &[Raw<AnySyncTimelineEvent>],
) -> Result<Option<(ChunkRow, usize)>, StoreError> {
    let is_open_gap = |chunk: &ChunkRow| {
        chunk
            .gap_token
            .as_deref()
            .is_some_and(|token| !token.is_empty())
    };
    if let Some(from) = from.filter(|from| !from.is_empty()) {
        for chunk in tx.gaps_with_token(room_id, from)? {
            if is_open_gap(&chunk) {
                return Ok(Some((chunk, 0)));
            }
        }
    }
    for (index, raw) in newest_first.iter().enumerate() {
        let Some(event) = stored_event(room_id, raw) else {
            continue;
        };
        let Some(placed) = tx.event_position(room_id, &event.event_id)? else {
            continue;
        };
        let is_oldest_of_chunk = tx
            .chunk_events_newest_first(room_id, placed.chunk_id, Some(placed.position), 1)?
            .is_empty();
        if !is_oldest_of_chunk {
            continue;
        }
        let gap = match tx
            .chunk(room_id, placed.chunk_id)?
            .and_then(|chunk| chunk.prev)
        {
            Some(prev) => tx.chunk(room_id, prev)?,
            None => None,
        };
        if let Some(gap) = gap
            && is_open_gap(&gap)
        {
            return Ok(Some((gap, index + 1)));
        }
    }
    Ok(None)
}

/// Where in the page the chunks before `gap` begin.
fn first_of_older_chunks(
    tx: &ReadTx<'_>,
    gap: &ChunkRow,
    newest_first: &[Raw<AnySyncTimelineEvent>],
) -> Result<Option<usize>, StoreError> {
    let room_id = gap.room_id.as_ref();
    let mut placed_in = BTreeMap::new();
    for (index, raw) in newest_first.iter().enumerate() {
        let Some(event) = stored_event(room_id, raw) else {
            continue;
        };
        if let Some(placed) = tx.event_position(room_id, &event.event_id)? {
            placed_in.entry(placed.chunk_id).or_insert(index);
        }
    }
    // The chain before the gap is walked only as far as the page needs, so
    // backfilling a long history from its oldest gap reads none of it.
    let mut reached: Option<usize> = None;
    let mut next = gap.prev;
    while let Some(prev) = next {
        let still_earlier = placed_in.values().min();
        if still_earlier.is_none_or(|earlier| reached.is_some_and(|found| found <= *earlier)) {
            break;
        }
        let Some(chunk) = tx.chunk(room_id, prev)? else {
            break;
        };
        if let Some(index) = placed_in.remove(&chunk.chunk_id) {
            reached = Some(reached.map_or(index, |found| found.min(index)));
        }
        next = chunk.prev;
    }
    Ok(reached)
}

/// Whether the log still is as it was when `gap` was read from it, `None`
/// standing for a log with nothing in it. A page asked for then fits nowhere
/// else: sync moves and removes gaps while the request is under way.
pub(crate) fn gap_stands(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    gap: Option<&ChunkRow>,
) -> Result<bool, StoreError> {
    Ok(match gap {
        Some(gap) => tx.chunk(room_id, gap.chunk_id)?.as_ref() == Some(gap),
        None => tx.last_chunk(room_id)?.is_none(),
    })
}

/// What became of a page of history.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct FilledGap {
    /// Stored events that the page showed to have been redacted.
    pub(crate) redacted: Vec<OwnedEventId>,
    /// Events the page added to the timeline.
    pub(crate) placed: Vec<OwnedEventId>,
}

/// Puts a page of history in place of `gap`, its events given newest first
/// as `/messages` lists them, and a new gap in front while `end` leads
/// further back. An event of the page that older chunks already hold closes
/// the gap: what the page has beyond it belongs before those chunks, where
/// the log gets to it on its own. A gap that no longer stands leaves the page
/// unused.
pub(crate) fn fill_gap(
    tx: &mut ReplayableTx<'_>,
    gap: &ChunkRow,
    newest_first: &[Raw<AnySyncTimelineEvent>],
    end: Option<&str>,
    own_user: &UserId,
) -> Result<FilledGap, StoreError> {
    let room_id = gap.room_id.as_ref();
    let mut outcome = FilledGap::default();
    if !gap_stands(tx, room_id, Some(gap))? {
        return Ok(outcome);
    }
    let mut filled = gap.clone();
    filled.gap_token = None;
    tx.put_chunk(&filled)?;
    let reached_known = first_of_older_chunks(tx, gap, newest_first)?;
    let inside_gap = reached_known.map_or(newest_first.len(), |index| index + 1);
    let mut position = 0;
    for raw in newest_first[..inside_gap].iter().rev() {
        let Some(event) = stored_event(room_id, raw) else {
            continue;
        };
        let placed = tx.event_position(room_id, &event.event_id)?;
        if merge_content(tx, &event, own_user)? == Merged::Redacted {
            outcome.redacted.push(event.event_id.clone());
        }
        if placed.is_some() {
            continue;
        }
        let at = ChunkEventPosition {
            chunk_id: filled.chunk_id,
            position,
        };
        tx.put_chunk_event(room_id, at, &event.event_id)?;
        outcome.placed.push(event.event_id);
        position += 1;
    }
    let Some(end) = end.filter(|_| reached_known.is_none()) else {
        return Ok(outcome);
    };
    let older_id = fresh_chunk_id(tx, room_id)?;
    tx.put_chunk(&ChunkRow {
        room_id: room_id.to_owned(),
        chunk_id: older_id,
        prev: filled.prev,
        next: Some(filled.chunk_id),
        gap_token: Some(end.to_owned()),
    })?;
    if let Some(prev) = filled.prev
        && let Some(mut before) = tx.chunk(room_id, prev)?
    {
        before.next = Some(older_id);
        tx.put_chunk(&before)?;
    }
    filled.prev = Some(older_id);
    tx.put_chunk(&filled)?;
    Ok(outcome)
}
