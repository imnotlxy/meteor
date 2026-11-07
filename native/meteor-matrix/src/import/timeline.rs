//! The event cache becomes the room's event log. Chunks keep their ids and
//! events their positions, so what points into the timeline from elsewhere,
//! the search index's progress above all, stays right.

use super::{ImportError, LegacyHandle};
use crate::rooms::event_log::{stored_event, with_decrypted};
use matrix_sdk_common::deserialized_responses::{AlgorithmInfo, TimelineEvent, TimelineEventKind};
use meteor_store::{ChunkEventPosition, ChunkRow, ReplayableTx, Store, StoreError, StoredEvent};
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId, events::AnySyncTimelineEvent, serde::Raw};
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, BTreeSet};

/// The wire form of an event only the clear one is left of. The SDK's cache
/// kept nothing of the ciphertext, and nothing asks for it of an event that is
/// decrypted, but the store has to know the event as encrypted: that is what
/// the shields go by.
fn wire_stand_in(
    clear: &Raw<AnySyncTimelineEvent>,
    algorithm: &AlgorithmInfo,
    device_id: Option<&str>,
) -> Option<Raw<AnySyncTimelineEvent>> {
    let event: Map<String, Value> = clear.deserialize_as_unchecked().ok()?;
    let relation = event
        .get("content")
        .and_then(|content| content.get("m.relates_to"));
    let AlgorithmInfo::MegolmV1AesSha2 {
        curve25519_key,
        session_id,
        ..
    } = algorithm
    else {
        return None;
    };
    let mut content = json!({
        "algorithm": "m.megolm.v1.aes-sha2",
        "ciphertext": "",
        "session_id": session_id,
        "sender_key": curve25519_key,
        "device_id": device_id,
    });
    if let Some(relation) = relation {
        content["m.relates_to"] = relation.clone();
    }
    let mut wire: Map<String, Value> = ["event_id", "sender", "origin_server_ts", "unsigned"]
        .into_iter()
        .filter_map(|key| Some((key.to_owned(), event.get(key)?.clone())))
        .collect();
    wire.insert("type".to_owned(), json!("m.room.encrypted"));
    wire.insert("content".to_owned(), content);
    Raw::new(&wire).ok().map(Raw::cast_unchecked)
}

fn imported_event(room_id: &RoomId, cached: &TimelineEvent) -> Option<StoredEvent> {
    let mut event = cached_event(room_id, cached)?;
    if event.redacted {
        event.push_actions = cached
            .push_actions()
            .and_then(|actions| serde_json::to_vec(actions).ok());
    }
    Some(event)
}

fn cached_event(room_id: &RoomId, cached: &TimelineEvent) -> Option<StoredEvent> {
    match &cached.kind {
        TimelineEventKind::PlainText { event } => stored_event(room_id, event),
        TimelineEventKind::UnableToDecrypt { event, .. } => stored_event(room_id, event),
        TimelineEventKind::Decrypted(decrypted) => {
            let clear: Raw<AnySyncTimelineEvent> = decrypted.event.clone().cast_unchecked();
            let info = &decrypted.encryption_info;
            let device_id = info.sender_device.as_ref().map(|device| device.as_str());
            let wire = wire_stand_in(&clear, &info.algorithm_info, device_id)?;
            let event = stored_event(room_id, &wire)?;
            let info = serde_json::to_vec(info.as_ref()).ok()?;
            Some(with_decrypted(&event, clear, info))
        }
    }
}

/// Stores the cached events of `rooms`. An event of a room that went, or one
/// that no longer reads, is an event the server still has.
pub(super) async fn import_events(
    legacy: &LegacyHandle,
    store: &Store,
    rooms: &BTreeSet<OwnedRoomId>,
) -> Result<(), ImportError> {
    let mut after = String::new();
    loop {
        let from = std::mem::take(&mut after);
        let page = legacy
            .read(move |legacy| legacy.events_after(&from))
            .await?;
        let Some(last) = page.last() else {
            return Ok(());
        };
        after.clone_from(&last.event_id);
        let events: Vec<_> = page
            .iter()
            .filter_map(|cached| {
                let room_id = OwnedRoomId::try_from(cached.room_id.as_str()).ok()?;
                rooms.contains(&room_id).then_some(())?;
                let event = serde_json::from_slice(&cached.content).ok()?;
                imported_event(&room_id, &event)
            })
            .collect();
        store
            .write_replayable(move |tx| events.iter().try_for_each(|event| tx.put_event(event)))
            .await?;
    }
}

/// The oldest event of the room's chain, if it has one. The chunks get numbers
/// below zero, which sets them apart for good, see `ReadTx::is_old_history_gap`.
pub(super) async fn import_chain(
    legacy: &LegacyHandle,
    store: &Store,
    room_id: &OwnedRoomId,
) -> Result<Option<OwnedEventId>, ImportError> {
    let read_room = room_id.clone();
    let (chunks, positions) = legacy
        .read(move |legacy| {
            Ok((
                legacy.chain(read_room.as_str())?,
                legacy.chain_positions(read_room.as_str())?,
            ))
        })
        .await?;
    let room_id = room_id.clone();
    let shift = chunks
        .iter()
        .map(|chunk| chunk.id)
        .max()
        .map_or(0, |id| id + 1);
    let oldest = store
        .write_replayable(move |tx| {
            for chunk in &chunks {
                tx.put_chunk(&ChunkRow {
                    room_id: room_id.clone(),
                    chunk_id: chunk.id - shift,
                    prev: chunk.previous.map(|id| id - shift),
                    next: chunk.next.map(|id| id - shift),
                    gap_token: chunk.gap_token.clone(),
                })?;
            }
            let order = chain_order(&chunks);
            let mut placed = BTreeMap::new();
            for position in &positions {
                let Ok(event_id) = EventId::parse(&position.event_id) else {
                    continue;
                };
                let at = ChunkEventPosition {
                    chunk_id: position.chunk_id - shift,
                    position: position.position,
                };
                let along = order.get(&position.chunk_id).copied();
                place(tx, &room_id, &event_id, at, along, &mut placed)?;
            }
            Ok(placed.into_values().next())
        })
        .await?;
    Ok(oldest)
}

/// How far along the chain each chunk is.
fn chain_order(chunks: &[super::legacy::LegacyChunk]) -> BTreeMap<i64, usize> {
    let next_of: BTreeMap<_, _> = chunks.iter().map(|chunk| (chunk.id, chunk.next)).collect();
    let mut current = chunks
        .iter()
        .find(|chunk| chunk.previous.is_none())
        .map(|chunk| chunk.id);
    let mut order = BTreeMap::new();
    while let Some(id) = current {
        if order.contains_key(&id) {
            break;
        }
        order.insert(id, order.len());
        current = next_of.get(&id).copied().flatten();
    }
    order
}

/// An event the cache lost, or holds twice, gets no place: what is left keeps
/// its own.
fn place(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    event_id: &EventId,
    at: ChunkEventPosition,
    along: Option<usize>,
    placed: &mut BTreeMap<(usize, i64), OwnedEventId>,
) -> Result<(), StoreError> {
    if tx.event(room_id, event_id)?.is_none() || tx.event_position(room_id, event_id)?.is_some() {
        return Ok(());
    }
    tx.put_chunk_event(room_id, at, event_id)?;
    placed.insert(
        (along.unwrap_or(usize::MAX), at.position),
        event_id.to_owned(),
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::rooms::push::Verdict;
    use ruma::{push::Action, room_id};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn imported(unsigned: Value) -> Result<StoredEvent, Box<dyn std::error::Error>> {
        let event = json!({
            "event_id": "$a:localhost",
            "sender": "@bob:localhost",
            "origin_server_ts": 1,
            "type": "m.room.message",
            "content": {},
            "unsigned": unsigned,
        });
        let raw = Raw::new(&event)?.cast_unchecked();
        let mut cached = TimelineEvent::from_plaintext(raw);
        cached.set_push_actions(vec![Action::Notify]);
        imported_event(room_id!("!a:localhost"), &cached).ok_or("no event came over".into())
    }

    #[test]
    fn what_the_sdk_judged_of_a_redacted_event_comes_over() -> TestResult {
        let event = imported(json!({ "redacted_because": {} }))?;
        assert!(Verdict::kept_of(&event).is_some_and(|verdict| verdict.notifies));
        Ok(())
    }

    #[test]
    fn an_event_with_its_words_gets_judged_anew() -> TestResult {
        assert_eq!(imported(json!({}))?.push_actions, None);
        Ok(())
    }
}
