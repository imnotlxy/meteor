//! Works a room's stored row out again from what it depends on.

use super::{
    account::AccountView,
    name::display_name,
    preview::{self, PreviewChoice},
    push::RoomPush,
    rules::RoomRules,
    state::RoomStateView,
    unread, upgrades,
};
use meteor_store::{
    PreviewStatus, ReadTx, ReplayableTx, RoomEncryption, RoomRow as StoredRoom, StoreError,
    StoredEvent,
};
use ruma::{
    OwnedEventId, OwnedRoomId, RoomId,
    events::{
        RoomAccountDataEventType, StateEventType,
        room::member::{MembershipState, RoomMemberEventContent},
    },
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

/// How much of the unread state a change reaches.
#[derive(Default)]
pub(crate) enum UnreadWork {
    #[default]
    Keep,
    /// Events came in behind everything counted so far, oldest first.
    Append(Vec<StoredEvent>),
    /// What decides about stored events changed.
    Recount,
}

/// What of a room's row a change reaches. Sync brings mostly messages, and
/// they must not cost what a room's whole history or member list costs.
#[derive(Default)]
pub(crate) struct RowWork {
    /// Name, kind, marks and upgrade links, which come from state and account
    /// data.
    pub(crate) details: bool,
    pub(crate) unread: UnreadWork,
    /// The oldest event of the room's first history: what the server sent
    /// along counts, and what comes in behind it later does not.
    pub(crate) unread_floor: Option<OwnedEventId>,
    pub(crate) preview: bool,
}

impl RowWork {
    pub(crate) fn everything() -> Self {
        Self {
            details: true,
            unread: UnreadWork::Recount,
            unread_floor: None,
            preview: true,
        }
    }

    pub(crate) fn recount(&mut self) {
        self.unread = UnreadWork::Recount;
    }

    /// A recount asked for already covers `fresh`.
    pub(crate) fn add_fresh(&mut self, fresh: Vec<StoredEvent>) {
        if !matches!(self.unread, UnreadWork::Recount) {
            self.unread = UnreadWork::Append(fresh);
        }
    }

    /// Nothing narrower holds any more, but where a count starts still does.
    pub(crate) fn reach_everything(&mut self) {
        *self = Self {
            unread_floor: self.unread_floor.take(),
            ..Self::everything()
        };
    }
}

#[derive(Deserialize)]
pub(crate) struct UnreadFlag {
    pub(crate) unread: bool,
}

pub const UNSTABLE_MARKED_UNREAD: &str = "com.famedly.marked_unread";
pub const MARKED_UNREAD: &str = "m.marked_unread";

/// The stable flag settles it once there is one, as clients on the unstable
/// name may leave theirs behind.
fn is_marked_unread(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<bool, StoreError> {
    for name in [MARKED_UNREAD, UNSTABLE_MARKED_UNREAD] {
        let event_type = RoomAccountDataEventType::from(name);
        if let Some(raw) = tx.room_account_data(room_id, &event_type)? {
            let flag = raw.get_field::<UnreadFlag>("content").ok().flatten();
            return Ok(flag.is_some_and(|flag| flag.unread));
        }
    }
    Ok(false)
}

/// An invite says so in the stripped member event, and everything else is
/// direct when `m.direct` names the room.
fn is_direct(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    account: &AccountView,
) -> Result<bool, StoreError> {
    match room.membership {
        MembershipState::Invite => {
            let own_member = tx.stripped_state(&room.room_id)?.into_iter().find(|row| {
                row.event_type == StateEventType::RoomMember
                    && row.state_key == account.user_id.as_str()
            });
            Ok(own_member
                .and_then(|row| {
                    row.raw
                        .get_field::<RoomMemberEventContent>("content")
                        .ok()
                        .flatten()
                })
                .and_then(|content| content.is_direct)
                .unwrap_or(false))
        }
        MembershipState::Knock => Ok(false),
        _ => Ok(account.direct_targets(&room.room_id).is_some()),
    }
}

/// Stores what the room's state, events, push rules and receipts add up to,
/// as far as `work` reaches. Nothing but these inputs goes in, so it can run
/// at any time, and running it again changes nothing. Tells whether the room's
/// upgrade links changed, which other rooms' rows read through.
fn refresh_room(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    work: RowWork,
    rules: &RoomRules,
    account: &AccountView,
) -> Result<bool, StoreError> {
    let Some(before) = tx.room(room_id)? else {
        return Ok(false);
    };
    let mut room = before.clone();
    if work.details {
        let view = RoomStateView::read(tx, room_id, &room.membership)?;
        room.name = Some(display_name(tx, &room, &view, &account.user_id)?);
        room.is_space = view.is_space();
        room.is_direct = is_direct(tx, &room, account)?;
        room.marked_unread = is_marked_unread(tx, room_id)?;
        room.successor = upgrades::successor_of(&view);
        room.predecessor = upgrades::predecessor_of(&view);
    }

    let starts_counting = work.unread_floor.is_some();
    if starts_counting {
        room.unread_floor = work.unread_floor.clone();
    }
    let unread_state = match (starts_counting, &work.unread) {
        (true, _) => {
            let push = RoomPush::of(tx, &room, account)?;
            Some(unread::recount(tx, &room, &push, account)?)
        }
        (false, UnreadWork::Keep) => None,
        (false, UnreadWork::Append(fresh)) => {
            let push = RoomPush::of(tx, &room, account)?;
            Some(unread::advance(tx, &room, fresh, &push, account)?)
        }
        (false, UnreadWork::Recount) => {
            let push = RoomPush::of(tx, &room, account)?;
            Some(unread::recount(tx, &room, &push, account)?)
        }
    };
    if let Some(unread_state) = unread_state {
        unread_state.store_in(&mut room);
    }

    if work.preview {
        let PreviewChoice { source, status } = preview::choose(tx, &room, rules, account)?;
        room.preview = source.as_ref().map(encoded).transpose()?;
        room.preview_status = status;
    }

    let links_changed =
        room.successor != before.successor || room.predecessor != before.predecessor;
    if room != before {
        tx.put_room(&room)?;
    }
    Ok(links_changed)
}

/// Refreshes the rooms in `work`. `moved` are rooms whose membership changed;
/// together with rooms whose links changed they reach the rows that read
/// through them, so the rooms to publish can be more than those worked on.
pub(crate) fn refresh_rooms(
    tx: &mut ReplayableTx<'_>,
    work: BTreeMap<OwnedRoomId, RowWork>,
    mut moved: BTreeSet<OwnedRoomId>,
    rules: &RoomRules,
    account: &AccountView,
) -> Result<BTreeSet<OwnedRoomId>, StoreError> {
    let mut touched = BTreeSet::new();
    for (room_id, work) in work {
        if refresh_room(tx, &room_id, work, rules, account)? {
            moved.insert(room_id.clone());
        }
        touched.insert(room_id);
    }
    touched.extend(upgrades::dependents(tx, &moved)?);
    touched.extend(moved);
    Ok(touched)
}

pub(crate) fn active_members(room: &StoredRoom) -> u64 {
    room.joined_count.saturating_add(room.invited_count)
}

pub(crate) fn encoded(value: &impl Serialize) -> Result<Vec<u8>, StoreError> {
    serde_json::to_vec(value).map_err(|error| StoreError::Io(error.into()))
}

/// The user is in the room now, which they may have stayed out of for long.
/// That it wasn't encrypted then says nothing of what it is by now.
pub(crate) fn entered_room(room: &mut StoredRoom) {
    room.membership = MembershipState::Join;
    room.members_complete = false;
    if room.encryption == RoomEncryption::NotEncrypted {
        room.encryption = RoomEncryption::Unknown;
    }
}

/// A room seen for the first time.
pub(crate) fn new_room(room_id: OwnedRoomId) -> StoredRoom {
    StoredRoom {
        room_id,
        membership: MembershipState::Join,
        name: None,
        avatar: None,
        encryption: RoomEncryption::Unknown,
        is_direct: false,
        is_space: false,
        bump_stamp: None,
        members_complete: false,
        joined_count: 0,
        invited_count: 0,
        notification_count: 0,
        highlight_count: 0,
        unread_messages: 0,
        marked_unread: false,
        read_up_to: None,
        local_read_echo: None,
        unread_floor: None,
        notifies_after: None,
        own_member_known: false,
        invite_seen_at: None,
        sync_generation: 0,
        successor: None,
        predecessor: None,
        preview: None,
        preview_status: PreviewStatus::Unset,
    }
}
