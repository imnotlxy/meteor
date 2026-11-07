//! Rooms: what the sync of the SDK-based build left of each.

use super::{
    ImportError, LegacyHandle,
    legacy::{LegacyReadReceipts, LegacyReceipt, LegacyRoomInfo, LegacyState},
    timeline,
};
use crate::rooms::{
    RoomRules,
    account::AccountView,
    event_log::{Walked, walk_newest_first},
    power_levels,
    push::RoomPush,
    row::{RowWork, new_room, refresh_rooms},
    unread::walk_unread,
};
use meteor_store::{
    HeroRow, MemberRow, ReceiptRow, ReplayableTx, RoomEncryption, RoomRow, StateRow, Store,
    StoreError, StrippedStateRow, UnreadBaseline,
};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedMxcUri, OwnedRoomId, OwnedUserId, RoomId, UInt,
    UserId,
    events::{
        AnyStrippedStateEvent, AnySyncStateEvent, RoomAccountDataEventType, StateEventType,
        receipt::{ReceiptThread, ReceiptType},
        room::{
            avatar::RoomAvatarEventContent,
            member::{MembershipState, RoomMemberEventContent},
        },
    },
    serde::Raw,
};
use serde::Deserialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::ControlFlow,
    sync::Arc,
};

/// What an imported room still needs once everything of it is stored.
pub(super) struct ImportedRoom {
    pub(super) oldest_event: Option<OwnedEventId>,
    counts: LegacyReadReceipts,
}

pub(super) type ImportedRooms = BTreeMap<OwnedRoomId, ImportedRoom>;

fn membership_of(room_state: &str) -> Option<MembershipState> {
    Some(match room_state {
        "Joined" => MembershipState::Join,
        "Left" => MembershipState::Leave,
        "Invited" => MembershipState::Invite,
        "Knocked" => MembershipState::Knock,
        "Banned" => MembershipState::Ban,
        _ => return None,
    })
}

fn room_row(info: &LegacyRoomInfo) -> Option<RoomRow> {
    let room_id = OwnedRoomId::try_from(info.room_id.as_str()).ok()?;
    Some(RoomRow {
        membership: membership_of(&info.room_state)?,
        bump_stamp: info.recency_stamp,
        members_complete: info.members_synced,
        joined_count: info.summary.joined_member_count,
        invited_count: info.summary.invited_member_count,
        read_up_to: info
            .read_receipts
            .latest_active
            .as_ref()
            .and_then(|read| read.event_id.as_str().try_into().ok()),
        invite_seen_at: info
            .latest_event_value
            .remote_invite
            .as_ref()
            .and_then(|invite| invite.timestamp)
            .and_then(UInt::new)
            .map(MilliSecondsSinceUnixEpoch),
        ..new_room(room_id)
    })
}

fn heroes(info: &LegacyRoomInfo) -> Vec<HeroRow> {
    let heroes = info.summary.room_heroes.iter();
    heroes
        .filter_map(|hero| {
            Some(HeroRow {
                user_id: OwnedUserId::try_from(hero.user_id.as_str()).ok()?,
                name: hero.display_name.clone(),
                avatar: hero.avatar_url.as_deref().map(OwnedMxcUri::from),
            })
        })
        .collect()
}

fn avatar_of<T>(raw: &Raw<T>) -> Option<OwnedMxcUri> {
    let content = raw.get_field::<RoomAvatarEventContent>("content");
    content.ok().flatten().and_then(|content| content.url)
}

fn put_state(
    tx: &mut ReplayableTx<'_>,
    room: &mut RoomRow,
    rows: &[LegacyState],
) -> Result<(), StoreError> {
    let room_id = room.room_id.clone();
    let mut encrypted = false;
    for row in rows {
        let event_type = StateEventType::from(row.event_type.as_str());
        let avatar = if row.stripped {
            let Ok(raw) = serde_json::from_slice::<Raw<AnyStrippedStateEvent>>(&row.data) else {
                continue;
            };
            let avatar = avatar_of(&raw);
            tx.put_stripped_state(&StrippedStateRow {
                room_id: room_id.clone(),
                event_type: event_type.clone(),
                state_key: row.state_key.clone(),
                raw,
            })?;
            avatar
        } else {
            let Ok(raw) = serde_json::from_slice::<Raw<AnySyncStateEvent>>(&row.data) else {
                continue;
            };
            let Ok(Some(event_id)) = raw.get_field::<OwnedEventId>("event_id") else {
                continue;
            };
            let avatar = avatar_of(&raw);
            tx.put_state_event(&StateRow {
                room_id: room_id.clone(),
                event_type: event_type.clone(),
                state_key: row.state_key.clone(),
                event_id,
                raw,
            })?;
            avatar
        };
        match event_type {
            StateEventType::RoomEncryption => encrypted = true,
            StateEventType::RoomAvatar => room.avatar = avatar,
            _ => {}
        }
    }
    room.encryption = match encrypted {
        true => RoomEncryption::Encrypted,
        false => room.encryption,
    };
    Ok(())
}

fn put_members(tx: &mut ReplayableTx<'_>, room_id: &RoomId) -> Result<(), StoreError> {
    let levels = power_levels(tx, room_id)?;
    for row in tx.state_events_of_type(room_id, &StateEventType::RoomMember)? {
        let Ok(user_id) = UserId::parse(&row.state_key) else {
            continue;
        };
        let Ok(Some(content)) = row.raw.get_field::<RoomMemberEventContent>("content") else {
            continue;
        };
        tx.put_member(&MemberRow {
            room_id: room_id.to_owned(),
            power: crate::rooms::member_power(&levels, &user_id),
            user_id,
            membership: content.membership,
            display_name: content.displayname,
            avatar: content.avatar_url,
        })?;
    }
    Ok(())
}

#[derive(Deserialize)]
struct ReceiptData {
    receipt: ReceiptTime,
}

#[derive(Deserialize)]
struct ReceiptTime {
    ts: Option<MilliSecondsSinceUnixEpoch>,
}

fn receipt_row(room_id: &RoomId, receipt: &LegacyReceipt) -> Option<ReceiptRow> {
    let thread = rmp_serde::from_slice::<Option<String>>(&receipt.thread).ok()?;
    let thread = ReceiptThread::try_from(thread.as_deref()).ok()?;
    let data = serde_json::from_slice::<ReceiptData>(&receipt.data);
    Some(ReceiptRow {
        room_id: room_id.to_owned(),
        thread,
        receipt_type: ReceiptType::from(receipt.receipt_type.as_str()),
        user_id: receipt.user_id.as_str().try_into().ok()?,
        event_id: receipt.event_id.as_str().try_into().ok()?,
        ts: data.ok().and_then(|data| data.receipt.ts),
    })
}

/// A room's own rows, and the room's order in the list. The events follow for
/// all rooms at once.
async fn import_room(
    legacy: &LegacyHandle,
    store: &Store,
    info: LegacyRoomInfo,
) -> Result<Option<OwnedRoomId>, ImportError> {
    let Some(mut room) = room_row(&info) else {
        return Ok(None);
    };
    let room_id = room.room_id.clone();
    let heroes = heroes(&info);
    let read_room = room_id.clone();
    let (state, account_data, receipts) = legacy
        .read(move |legacy| {
            let room_id = read_room.as_str();
            Ok((
                legacy.room_state(room_id)?,
                legacy.room_account_data(room_id)?,
                legacy.receipts(room_id)?,
            ))
        })
        .await?;
    if info.encryption_state_synced {
        room.encryption = RoomEncryption::NotEncrypted;
    }
    store
        .write_replayable(move |tx| {
            let room_id = room.room_id.clone();
            tx.put_room(&room)?;
            put_state(tx, &mut room, &state)?;
            tx.put_room(&room)?;
            tx.set_room_heroes(&room_id, &heroes)?;
            put_members(tx, &room_id)?;
            for (event_type, data) in &account_data {
                let Ok(raw) = serde_json::from_slice(data) else {
                    continue;
                };
                let event_type = RoomAccountDataEventType::from(event_type.as_str());
                tx.put_room_account_data(&room_id, &event_type, &raw)?;
            }
            for receipt in &receipts {
                if let Some(row) = receipt_row(&room_id, receipt) {
                    tx.put_receipt(&row)?;
                }
            }
            Ok(())
        })
        .await?;
    Ok(Some(room_id))
}

pub(super) async fn import_rooms(
    legacy: &LegacyHandle,
    store: &Store,
) -> Result<ImportedRooms, ImportError> {
    let infos = legacy.read(|legacy| legacy.room_infos()).await?;
    let mut known = BTreeSet::new();
    let mut counts = BTreeMap::new();
    for info in infos {
        let read_receipts = info.read_receipts.clone();
        if let Some(room_id) = import_room(legacy, store, info).await? {
            counts.insert(room_id.clone(), read_receipts);
            known.insert(room_id);
        }
    }
    timeline::import_events(legacy, store, &known).await?;
    let mut rooms = ImportedRooms::new();
    for room_id in known {
        let oldest_event = timeline::import_chain(legacy, store, &room_id).await?;
        let counts = counts.remove(&room_id).unwrap_or_default();
        rooms.insert(
            room_id,
            ImportedRoom {
                oldest_event,
                counts,
            },
        );
    }
    Ok(rooms)
}

/// What the SDK stored of the user decided what it judged, and goes on doing so.
fn note_own_member(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    user_id: &UserId,
) -> Result<(), StoreError> {
    let Some(mut room) = tx.room(room_id)? else {
        return Ok(());
    };
    room.own_member_known = tx
        .state_event(room_id, &StateEventType::RoomMember, user_id.as_str())?
        .is_some();
    tx.put_room(&room)
}

/// Puts the SDK's counts under a room whose read marker the stored events
/// don't lead to: counted from those alone it would lose what lies beyond them,
/// or show as unread what the marker covers.
fn keep_counts_of_sdk(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    counts: &LegacyReadReceipts,
    account: &AccountView,
) -> Result<(), StoreError> {
    let Some(mut room) = tx.room(room_id)? else {
        return Ok(());
    };
    let push = RoomPush::of(tx, &room, account)?;
    if walk_unread(tx, &room, &push, account)?.read_is_connected {
        return Ok(());
    }
    let newest = walk_newest_first(tx, room_id, |event| {
        Ok(ControlFlow::Break(event.event_id.clone()))
    })?;
    let counted_up_to = match newest {
        Walked::Stopped { stopped, .. } => Some(stopped),
        Walked::Finished { .. } => None,
    };
    tx.put_unread_baseline(
        room_id,
        &UnreadBaseline {
            read_up_to: room.read_up_to.clone(),
            counted_up_to,
            notifications: counts.num_notifications,
            highlights: counts.num_mentions,
            messages: counts.num_unread,
        },
    )?;
    room.notification_count = counts.num_notifications;
    room.highlight_count = counts.num_mentions;
    room.unread_messages = counts.num_unread;
    tx.put_room(&room)?;
    Ok(())
}

/// Works each row out from its inputs, the way sync leaves it. History that
/// comes in behind the oldest stored event was never counted as unread, here
/// no more than in the SDK.
pub(super) async fn refresh_imported(
    store: &Store,
    rooms: ImportedRooms,
    user_id: &UserId,
    rules: &Arc<RoomRules>,
) -> Result<(), ImportError> {
    for (room_id, room) in rooms {
        let user_id = user_id.to_owned();
        let rules = rules.clone();
        store
            .write_replayable(move |tx| {
                let account = AccountView::read(tx, &user_id)?;
                note_own_member(tx, &room_id, &user_id)?;
                let mut work = RowWork::everything();
                work.unread_floor = room.oldest_event;
                let work = BTreeMap::from([(room_id.clone(), work)]);
                refresh_rooms(tx, work, BTreeSet::new(), &rules, &account)?;
                keep_counts_of_sdk(tx, &room_id, &room.counts, &account)
            })
            .await?;
    }
    Ok(())
}
