//! Works a room's stored row out again from what it depends on.

use super::{
    account::AccountView,
    list,
    name::display_name,
    preview::{self, PreviewChoice},
    push::RoomPush,
    rules::RoomRules,
    state::RoomStateView,
    unread, upgrades,
};
use meteor_dto::{AccountUnreadData, RoomSummaryData};
use meteor_store::{
    ListedSummary, PreviewStatus, ReadTx, ReplayableTx, RoomEncryption, RoomRow as StoredRoom,
    Staleness, StoreError, StoredEvent,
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
    /// Stored events read differently now, as decrypting them does, and
    /// nothing else that decides about them changed. These are the events as
    /// they were counted.
    Rejudge(Vec<StoredEvent>),
    /// What decides about stored events changed.
    Recount,
}

/// What of a room's row a change reaches. Sync brings mostly messages, and
/// they must not cost what a room's whole history or member list costs.
///
/// Anything less than [`Self::everything`] is a claim that the rest of the
/// row still stands, which only holds for whoever knows all that was written
/// of the room since the row was last worked out. Sync and decryption know
/// that of their own writes and say so with [`Self::covers_writes`]; for
/// anyone else, a room written to in the same transaction is worked out
/// whole, and so is a row the store marks as waiting for that.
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
    /// The work takes in all that this transaction wrote of the room.
    pub(crate) covers_writes: bool,
}

impl RowWork {
    pub(crate) fn everything() -> Self {
        Self {
            details: true,
            unread: UnreadWork::Recount,
            unread_floor: None,
            preview: true,
            covers_writes: true,
        }
    }

    /// For the write that takes in a sync response, which adds to this what
    /// each part of the response reaches.
    pub(crate) fn of_sync() -> Self {
        Self {
            covers_writes: true,
            ..Self::default()
        }
    }

    /// `counted` took in what decrypting them gave, which words the preview
    /// and may judge them differently.
    pub(crate) fn decrypted(counted: Vec<StoredEvent>) -> Self {
        Self {
            unread: UnreadWork::Rejudge(counted),
            preview: true,
            covers_writes: true,
            ..Self::default()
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

    /// Nothing of the row is left as it was found.
    fn reaches_everything(&self) -> bool {
        let recounts = self.unread_floor.is_some() || matches!(self.unread, UnreadWork::Recount);
        self.details && recounts && self.preview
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

/// A room on its way through a write that changes it, with the row the store
/// holds of it, which is `None` for a room new to the store.
pub(crate) struct Carried {
    pub(crate) room: StoredRoom,
    pub(crate) stored: Option<StoredRoom>,
}

impl Carried {
    fn read(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<Option<Self>, StoreError> {
        Ok(tx.room(room_id)?.map(|room| Self {
            stored: Some(room.clone()),
            room,
        }))
    }
}

/// What the room's state, events, push rules and receipts add up to, as far
/// as `work` reaches. Nothing but these inputs and the row itself goes in,
/// and nothing is written: with [`RowWork::everything`] this is what the row
/// has to be, which a stored row is held against.
pub(crate) fn worked_out(
    tx: &ReadTx<'_>,
    mut room: StoredRoom,
    work: &RowWork,
    rules: &RoomRules,
    account: &AccountView,
) -> Result<StoredRoom, StoreError> {
    let room_id = room.room_id.clone();
    if work.details {
        let view = RoomStateView::read(tx, &room_id, &room.membership)?;
        room.name = Some(display_name(tx, &room, &view, &account.user_id)?);
        room.is_space = view.is_space();
        room.is_direct = is_direct(tx, &room, account)?;
        room.marked_unread = is_marked_unread(tx, &room_id)?;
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
        (false, UnreadWork::Rejudge(counted)) => {
            let push = RoomPush::of(tx, &room, account)?;
            Some(unread::rejudge(tx, &room, counted, &push, account)?)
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
    Ok(room)
}

/// Stores what [`worked_out`] gives of the room, which can run at any time,
/// and running it again changes nothing. Returns the room as it stands now,
/// and whether its upgrade links changed, which other rooms' rows read
/// through.
fn refresh_room(
    tx: &mut ReplayableTx<'_>,
    carried: Carried,
    mut work: RowWork,
    rules: &RoomRules,
    account: &AccountView,
) -> Result<(StoredRoom, bool), StoreError> {
    let Carried { room, stored } = carried;
    let room_id = room.room_id.clone();
    let waits = room.stale == Staleness::Row;
    let written_unseen = !work.covers_writes && tx.row_is_behind(&room_id);
    if waits || written_unseen {
        work.reach_everything();
    }
    let mut room = worked_out(tx, room, &work, rules, account)?;
    #[cfg(test)]
    checks::whole_work_changes_nothing(tx, &room, &work, rules, account)?;

    let stored_links = stored
        .as_ref()
        .map(|stored| (&stored.successor, &stored.predecessor));
    let links_changed =
        stored_links.unwrap_or((&None, &None)) != (&room.successor, &room.predecessor);
    if stored.as_ref() != Some(&room) {
        tx.put_room(&room)?;
    }
    if work.reaches_everything() {
        tx.row_worked_out(&room_id);
        if waits {
            room.stale = Staleness::Summary;
        }
        #[cfg(test)]
        checks::taken_over(&room_id);
    } else {
        tx.row_follows_writes(&room_id);
    }
    Ok((room, links_changed))
}

/// Encodes what the list shows of the room as of this transaction, and stores
/// it with the row. A row that reads differently as time passes stays stale,
/// so that whoever hands it out reads it anew, and so does a row that waits
/// to be worked out: the store keeps that mark whatever is stored here.
fn list_room(
    tx: &mut ReplayableTx<'_>,
    room: &StoredRoom,
    rules: &RoomRules,
    account: &AccountView,
) -> Result<(), StoreError> {
    let listed = Listed::of(tx, room, rules, account)?;
    tx.set_listed_row(&room.room_id, &listed.to_store())
}

/// What the list shows of a room, encoded.
pub(crate) struct Listed {
    pub(crate) summary: Option<Vec<u8>>,
    pub(crate) unread: AccountUnreadData,
    lasts: bool,
}

impl Listed {
    pub(crate) fn of(
        tx: &ReadTx<'_>,
        room: &StoredRoom,
        rules: &RoomRules,
        account: &AccountView,
    ) -> Result<Self, StoreError> {
        let summary = list::summary(tx, room, rules, account)?;
        Self::of_summary(summary.as_ref())
    }

    pub(crate) fn of_summary(summary: Option<&RoomSummaryData>) -> Result<Self, StoreError> {
        Ok(Self {
            summary: summary.map(encoded).transpose()?,
            unread: summary.map(list::unread_of).unwrap_or_default(),
            lasts: summary.is_none_or(|summary| !list::reads_differently_in_time(summary)),
        })
    }

    fn to_store(&self) -> ListedSummary<'_> {
        ListedSummary {
            summary: self.summary.as_deref(),
            unread: self.unread.unread_count,
            mentions: self.unread.unread_mentions_count,
            stale: if self.lasts {
                Staleness::Fresh
            } else {
                Staleness::Summary
            },
        }
    }
}

/// Refreshes the rooms in `work`, those in `carried` from the row carried
/// there rather than the stored one. `moved` are rooms whose membership
/// changed; together with rooms whose links changed they reach the rows that
/// read through them, so the rooms to publish can be more than those worked
/// on. What the list shows of each of them is stored along.
pub(crate) fn refresh_rooms(
    tx: &mut ReplayableTx<'_>,
    work: BTreeMap<OwnedRoomId, RowWork>,
    mut carried: BTreeMap<OwnedRoomId, Carried>,
    mut moved: BTreeSet<OwnedRoomId>,
    rules: &RoomRules,
    account: &AccountView,
) -> Result<BTreeSet<OwnedRoomId>, StoreError> {
    let mut touched = BTreeSet::new();
    let mut refreshed = BTreeMap::new();
    for (room_id, work) in work {
        let carried = match carried.remove(&room_id) {
            Some(carried) => Some(carried),
            None => Carried::read(tx, &room_id)?,
        };
        if let Some(carried) = carried {
            let (room, links_changed) = refresh_room(tx, carried, work, rules, account)?;
            if links_changed {
                moved.insert(room_id.clone());
            }
            refreshed.insert(room_id.clone(), room);
        }
        touched.insert(room_id);
    }
    touched.extend(upgrades::dependents(tx, &moved)?);
    touched.extend(moved);
    // Only now, with every room of this write stored: a row reads through
    // its links to other rooms.
    for room_id in &touched {
        let room = match refreshed.remove(room_id) {
            Some(room) => Some(room),
            None => tx.room(room_id)?,
        };
        if let Some(room) = room {
            list_room(tx, &room, rules, account)?;
        }
    }
    Ok(touched)
}

/// Encodes anew what the list shows of rooms, from their rows as they are
/// stored: for rooms that read through a room that changed, and for rows
/// written by hand. This works no row out, so a row that waits for that
/// still does after.
pub(crate) fn list_rooms(
    tx: &mut ReplayableTx<'_>,
    rooms: &BTreeSet<OwnedRoomId>,
    rules: &RoomRules,
    account: &AccountView,
) -> Result<(), StoreError> {
    for room_id in rooms {
        if let Some(room) = tx.room(room_id)? {
            list_room(tx, &room, rules, account)?;
        }
    }
    Ok(())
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
        stale: Staleness::Summary,
    }
}

#[cfg(test)]
pub(crate) mod checks {
    //! Tests hold every narrow way of working a row out to what the whole
    //! way gives, wherever a test takes it: each time a row is worked out
    //! and each time one is handed out. Tests that count statements turn
    //! this off.
    //!
    //! A row written by hand ahead of sync is not what its inputs add up to,
    //! by design: the room a command just created has its name before any
    //! state. Such rows are left out until something works them out whole.

    use super::{AccountView, Listed, RoomRules, RowWork, StoredRoom, worked_out};
    use crate::testing::scope;
    use meteor_store::{ListedRow, ReadTx, Staleness, StoreError};
    use ruma::{OwnedRoomId, RoomId};
    use std::{
        collections::BTreeSet,
        sync::{
            Mutex, PoisonError,
            atomic::{AtomicBool, Ordering},
        },
    };

    #[derive(Default)]
    pub(crate) struct Unchecked(AtomicBool);

    #[derive(Default)]
    pub(crate) struct ByHand(Mutex<BTreeSet<OwnedRoomId>>);

    pub(crate) fn turn_off() {
        scope::part::<Unchecked>().0.store(true, Ordering::SeqCst);
    }

    pub(crate) fn are_on() -> bool {
        !scope::part::<Unchecked>().0.load(Ordering::SeqCst)
    }

    fn by_hand<T>(read: impl FnOnce(&mut BTreeSet<OwnedRoomId>) -> T) -> T {
        let rooms = scope::part::<ByHand>();
        let mut rooms = rooms.0.lock().unwrap_or_else(PoisonError::into_inner);
        read(&mut rooms)
    }

    pub(in crate::rooms) fn written_by_hand(room_id: &RoomId) {
        by_hand(|rooms| rooms.insert(room_id.to_owned()));
    }

    pub(super) fn taken_over(room_id: &RoomId) {
        by_hand(|rooms| rooms.remove(room_id));
    }

    pub(crate) fn is_by_hand(room_id: &RoomId) -> bool {
        by_hand(|rooms| rooms.contains(room_id))
    }

    /// What working the whole row out would change of `room`, if anything.
    pub(crate) fn behind_whole_work(
        tx: &ReadTx<'_>,
        room: &StoredRoom,
        rules: &RoomRules,
        account: &AccountView,
    ) -> Result<Option<String>, StoreError> {
        let whole = worked_out(tx, room.clone(), &RowWork::everything(), rules, account)?;
        Ok((whole != *room).then(|| {
            let preview = |room: &StoredRoom| {
                room.preview
                    .as_deref()
                    .map(|bytes| String::from_utf8_lossy(bytes).into_owned())
            };
            format!(
                "the row of {} is not what its inputs add up to\n   row: {room:?}\n        previewed by {:?}\n whole: {whole:?}\n        previewed by {:?}",
                room.room_id,
                preview(room),
                preview(&whole),
            )
        }))
    }

    /// A row worked out in part is what working it out whole gives.
    pub(super) fn whole_work_changes_nothing(
        tx: &ReadTx<'_>,
        room: &StoredRoom,
        work: &RowWork,
        rules: &RoomRules,
        account: &AccountView,
    ) -> Result<(), StoreError> {
        if !are_on() || work.reaches_everything() || is_by_hand(&room.room_id) {
            return Ok(());
        }
        if let Some(difference) = behind_whole_work(tx, room, rules, account)? {
            fail(&difference);
        }
        Ok(())
    }

    /// A stored row that does not wait to be worked out is what its inputs
    /// add up to, and a summary the store calls fresh is what reading the
    /// room gives.
    pub(in crate::rooms) fn stored_is_current(
        tx: &ReadTx<'_>,
        room_id: &RoomId,
        stored: &ListedRow,
        rules: &RoomRules,
        user_id: &ruma::UserId,
    ) -> Result<(), StoreError> {
        if !are_on() || stored.stale == Staleness::Row {
            return Ok(());
        }
        let account = AccountView::read(tx, user_id)?;
        let Some(room) = tx.room(room_id)? else {
            return Ok(());
        };
        if !is_by_hand(room_id)
            && let Some(difference) = behind_whole_work(tx, &room, rules, &account)?
        {
            fail(&difference);
        }
        if stored.stale != Staleness::Fresh {
            return Ok(());
        }
        let read = Listed::of(tx, &room, rules, &account)?;
        let text = |bytes: &Option<Vec<u8>>| {
            bytes
                .as_deref()
                .map(|bytes| String::from_utf8_lossy(bytes).into_owned())
        };
        let stored = (text(&stored.summary), stored.unread, stored.mentions);
        let read = (
            text(&read.summary),
            read.unread.unread_count,
            read.unread.unread_mentions_count,
        );
        if stored != read {
            fail(&format!(
                "the stored row of {room_id} is not what the room reads as\n stored: {stored:?}\n   read: {read:?}"
            ));
        }
        Ok(())
    }

    /// Whoever reads rows may log an error and go on, which no test would
    /// notice, so this ends the test whatever the caller does.
    fn fail(what: &str) -> ! {
        eprintln!("meteor: {what}");
        std::process::abort()
    }
}
