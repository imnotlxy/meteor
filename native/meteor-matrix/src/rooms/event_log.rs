//! The live end of a room's stored timeline: what the room list reads unread
//! counts and previews from.

use meteor_store::{ChunkEventPosition, ChunkRow, ReadTx, ReplayableTx, StoreError, StoredEvent};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, RoomId,
    events::StateEventType,
    events::{AnySyncTimelineEvent, TimelineEventType, relation::RelationType},
    serde::Raw,
};
use serde::Deserialize;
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
    let relation = head.content.relation;
    let (relates_to, rel_type) = relation.map_or((None, None), |relation| {
        (relation.event_id, relation.rel_type)
    });
    let thread_root = relates_to
        .clone()
        .filter(|_| rel_type == Some(RelationType::Thread));
    let utd_session_id = (head.event_type == TimelineEventType::RoomEncrypted)
        .then_some(head.content.session_id)
        .flatten();
    Some(StoredEvent {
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
    })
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

/// What became of a copy of an event on reaching the store.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Merged {
    /// The store did not hold the event.
    New,
    /// The store has the event, and what it has stands.
    Known,
    /// The copy is what a redaction left of the event the store held, which
    /// takes the place of it and of what decrypting it gave.
    Redacted,
}

/// Merges the content of a copy, wherever in the timeline it ends up. Which
/// copies may replace which has nothing to do with whether the event needs a
/// new place, so a repeated event can still carry its redaction.
fn merge_content(tx: &mut ReplayableTx<'_>, copy: &StoredEvent) -> Result<Merged, StoreError> {
    if tx.insert_event(copy)? {
        return Ok(Merged::New);
    }
    if copy.redacted && tx.redact_event(copy)? {
        return Ok(Merged::Redacted);
    }
    Ok(Merged::Known)
}

/// What a sync response did to the room's timeline.
#[derive(Default)]
pub(crate) struct LiveAppend {
    /// Events new to the timeline, oldest first.
    pub(crate) fresh: Vec<StoredEvent>,
    /// Something other than the end of the timeline changed: an event moved
    /// or lost its content.
    pub(crate) rewritten: bool,
    pub(crate) gap_added: bool,
}

/// Adds what a sync response brought to the end of the room's timeline.
/// Events it knows already move to the end, as the server now puts them
/// there, and keep what decrypting them gave. A `limited` answer skipped
/// events, which `prev_batch` leads back to. A batch of nothing but known
/// events keeps their places: servers repeat the latest events on reconnecting.
pub(crate) fn append_live(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    timeline: &[Raw<AnySyncTimelineEvent>],
    prev_batch: Option<&str>,
    limited: bool,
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
        let merged = merge_content(tx, &copy)?;
        appended.rewritten |= merged == Merged::Redacted;
        if merged != Merged::New {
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
    for position in &known {
        tx.remove_chunk_event(room_id, *position)?;
    }
    appended.rewritten |= !known.is_empty();

    let gap = prev_batch.filter(|_| limited || copies.is_empty());
    if let Some(token) = gap {
        append_gap(tx, room_id, token)?;
        appended.gap_added = true;
    }
    for copy in copies {
        let at = next_position(tx, room_id)?;
        tx.put_chunk_event(room_id, at, &copy.event_id)?;
        if !stored_before.contains(&copy.event_id) {
            appended.fresh.push(copy);
        } else if positions.get(&copy.event_id) == Some(&None) {
            // Fetched on its own earlier, so what the store holds may be more
            // than this copy.
            appended.rewritten = true;
        }
    }
    Ok(appended)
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

fn append_gap(tx: &mut ReplayableTx<'_>, room_id: &RoomId, token: &str) -> Result<(), StoreError> {
    let tail = tx.last_chunk(room_id)?;
    if let Some(mut tail) = tail.filter(|chunk| chunk.gap_token.is_some()) {
        tail.gap_token = Some(token.to_owned());
        return tx.put_chunk(&tail);
    }
    append_chunk(tx, room_id, Some(token.to_owned())).map(|_| ())
}

fn next_position(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
) -> Result<ChunkEventPosition, StoreError> {
    if let Some(tail) = tx.last_chunk(room_id)?.filter(|c| c.gap_token.is_none()) {
        let (events, after_last) = tx.chunk_fill(room_id, tail.chunk_id)?;
        if events < u64::from(CHUNK_CAPACITY) {
            return Ok(ChunkEventPosition {
                chunk_id: tail.chunk_id,
                position: after_last,
            });
        }
    }
    Ok(ChunkEventPosition {
        chunk_id: append_chunk(tx, room_id, None)?,
        position: 0,
    })
}

/// How a walk over the timeline ended.
pub(crate) enum Walked<B> {
    Stopped(B),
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
                    return Ok(Walked::Stopped(stopped));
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
pub(crate) fn store_unplaced(
    tx: &mut ReplayableTx<'_>,
    event: &StoredEvent,
) -> Result<(), StoreError> {
    merge_content(tx, event).map(|_| ())
}

/// Puts a page of history in place of `gap`, its events given newest first
/// as `/messages` lists them, and a new gap in front while `end` leads
/// further back.
pub(crate) fn fill_gap(
    tx: &mut ReplayableTx<'_>,
    gap: &ChunkRow,
    newest_first: &[Raw<AnySyncTimelineEvent>],
    end: Option<&str>,
) -> Result<(), StoreError> {
    let room_id = gap.room_id.as_ref();
    let mut filled = gap.clone();
    filled.gap_token = None;
    tx.put_chunk(&filled)?;
    let mut position = 0;
    for raw in newest_first.iter().rev() {
        let Some(event) = stored_event(room_id, raw) else {
            continue;
        };
        let placed = tx.event_position(room_id, &event.event_id)?.is_some();
        merge_content(tx, &event)?;
        if placed {
            continue;
        }
        let at = ChunkEventPosition {
            chunk_id: filled.chunk_id,
            position,
        };
        tx.put_chunk_event(room_id, at, &event.event_id)?;
        position += 1;
    }
    let Some(end) = end else {
        return Ok(());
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
    tx.put_chunk(&filled)
}
