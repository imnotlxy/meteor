//! What is kept per account rather than per room: account data, and the small
//! values the SDK kept by key: drafts, seen knocks, the account's own name.

use super::{ImportError, LegacyHandle};
use crate::accounts::layout::AccountDir;
use crate::rooms::store_seen_knocks;
use crate::send::imported_draft;
use matrix_sdk_base::store::{ComposerDraft, ComposerDraftType};
use meteor_dto::{ComposerDraftData, ComposerDraftSlotData, ComposerDraftTargetData};
use meteor_store::{DraftRow, Store};
use ruma::{OwnedEventId, OwnedRoomId, OwnedUserId, events::GlobalAccountDataEventType};
use std::collections::{BTreeMap, BTreeSet};

const DRAFT_PREFIX: &str = "composer_draft:";
const EDIT_DRAFT_PREFIX: &str = "custom:[\"meteor.composer_edit_draft\"";
const CUSTOM_PREFIX: &str = "custom:";
const SEEN_KNOCKS_PREFIX: &str = "seen_knock_requests:";
const OWN_DISPLAY_NAME: &str = "custom:meteor.own_display_name";

pub(super) async fn import_account_data(
    legacy: &LegacyHandle,
    store: &Store,
) -> Result<(), ImportError> {
    let rows = legacy.read(|legacy| legacy.account_data()).await?;
    store
        .write_replayable(move |tx| {
            for (event_type, data) in &rows {
                let Ok(raw) = serde_json::from_slice(data) else {
                    continue;
                };
                let event_type = GlobalAccountDataEventType::from(event_type.as_str());
                tx.put_account_data(&event_type, &raw)?;
            }
            Ok(())
        })
        .await?;
    Ok(())
}

/// The room and the thread a draft's key names. A room ID can hold a colon of
/// its own, but a thread's root starts with the one character no room's does.
fn draft_place(key: &str) -> Option<(OwnedRoomId, Option<OwnedEventId>)> {
    let (room, thread) = match key.split_once(":$") {
        Some((room, thread)) => (room, Some(format!("${thread}"))),
        None => (key, None),
    };
    let thread = thread.map(|thread| thread.try_into()).transpose().ok()?;
    Some((room.try_into().ok()?, thread))
}

fn message_draft(key: &str, value: &[u8]) -> Option<DraftRow> {
    let (room_id, thread) = draft_place(key)?;
    let draft: ComposerDraft = rmp_serde::from_slice(value).ok()?;
    let (slot, target) = match draft.draft_type {
        ComposerDraftType::NewMessage => (ComposerDraftSlotData::Message, None),
        ComposerDraftType::Reply { event_id } => (
            ComposerDraftSlotData::Message,
            Some(ComposerDraftTargetData::Reply {
                event_id: event_id.to_string(),
            }),
        ),
        ComposerDraftType::Edit { event_id } => (
            ComposerDraftSlotData::Edit,
            Some(ComposerDraftTargetData::Edit {
                event_id: event_id.to_string(),
            }),
        ),
    };
    let data = ComposerDraftData {
        plain_text: draft.plain_text,
        html_text: draft.html_text,
        target,
    };
    imported_draft(room_id, thread, slot, data)
}

/// Meteor kept edits apart from the SDK's drafts, under a key of JSON.
fn edit_draft(key: &str, value: &[u8]) -> Option<DraftRow> {
    let (_, room, thread): (String, OwnedRoomId, Option<OwnedEventId>) =
        serde_json::from_str(key.strip_prefix(CUSTOM_PREFIX)?).ok()?;
    let data = serde_json::from_slice(value).ok()?;
    imported_draft(room, thread, ComposerDraftSlotData::Edit, data)
}

/// The SDK kept the seen requests of a room by event, with who sent them.
fn seen_knocks(value: &[u8]) -> Option<BTreeSet<OwnedEventId>> {
    let seen: BTreeMap<OwnedEventId, OwnedUserId> = rmp_serde::from_slice(value).ok()?;
    Some(seen.into_keys().collect())
}

pub(super) async fn import_small_values(
    dir: &AccountDir,
    legacy: &LegacyHandle,
    store: &Store,
) -> Result<(), ImportError> {
    let values = legacy.read(|legacy| legacy.values()).await?;
    let mut drafts = Vec::new();
    let mut knocks = BTreeMap::new();
    for (key, value) in &values {
        if let Some(place) = key.strip_prefix(DRAFT_PREFIX) {
            drafts.extend(message_draft(place, value));
        } else if key.starts_with(EDIT_DRAFT_PREFIX) {
            drafts.extend(edit_draft(key, value));
        } else if let Some(room) = key.strip_prefix(SEEN_KNOCKS_PREFIX)
            && let (Ok(room_id), Some(seen)) = (OwnedRoomId::try_from(room), seen_knocks(value))
        {
            knocks.insert(room_id, seen);
        }
    }
    store
        .write_durable(move |tx| {
            for draft in &drafts {
                tx.put_draft(draft)?;
            }
            store_seen_knocks(tx, &knocks)
        })
        .await?;
    if let Some(name) = values.get(OWN_DISPLAY_NAME) {
        keep_display_name(dir, name)?;
    }
    Ok(())
}

/// What the account's switcher shows until the server is back. A card that
/// has a name already is newer than this one.
fn keep_display_name(dir: &AccountDir, name: &[u8]) -> Result<(), ImportError> {
    let name = String::from_utf8_lossy(name).into_owned();
    dir.update_card(|card| {
        card.display_name.get_or_insert(name);
        Ok(())
    })?;
    Ok(())
}
