//! Brings a sync response into the store. Everything here runs in the one
//! transaction that also moves the connection's `pos`, so a crash leaves
//! either all of a response or none of it.

use super::{
    accepted::AcceptedWrites,
    account::AccountView,
    event_log::{self, redaction_target},
    media_previews,
    packs::{PackRevisions, apply_timeline_packs},
    row::{Carried, RowWork, new_room, refresh_rooms},
    rules::RoomRules,
    settings::stored_encryption,
    state::{self, is_stripped},
    sticky::apply_sticky_events,
    unread::is_main_timeline_receipt,
};
use crate::crypto::changes_key_recipients;
use meteor_rules::calls::CALL_MEMBER;
use meteor_rules::raw::TypeHead;
use meteor_store::{
    HeroRow, MemberRow, ReadTx, ReceiptRow, ReplayableTx, RoomEncryption, RoomRow as StoredRoom,
    Staleness, StateRow, StoreError, StoredEvent, StrippedStateRow,
};
use meteor_sync::{RoomBatch, StateCoverage, SyncBatch};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, UserId,
    api::client::sync::sync_events::v5,
    events::{
        AnyStrippedStateEvent, GlobalAccountDataEventType, RoomAccountDataEventType,
        StateEventType,
        receipt::ReceiptEventContent,
        room::{
            avatar::RoomAvatarEventContent,
            member::{MembershipState, RoomMemberEvent, RoomMemberEventContent},
            power_levels::{RoomPowerLevels, UserPowerLevel},
        },
    },
    serde::Raw,
};
use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet};

/// What a response changed, for those who act on it after the commit.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct ApplyOutcome {
    /// Rooms whose list row may read differently now.
    pub changed_rooms: BTreeSet<OwnedRoomId>,
    /// Users of encrypted rooms whose devices are to be tracked.
    pub tracked_users: BTreeSet<OwnedUserId>,
    pub newly_encrypted: BTreeSet<OwnedRoomId>,
    /// Rooms whose own membership changed, and what to.
    pub membership_changes: BTreeMap<OwnedRoomId, MembershipState>,
    /// Global account data that differs from what was stored.
    pub changed_account_data: Vec<GlobalAccountDataEventType>,
    /// Rooms whose stored image packs changed.
    pub changed_packs: BTreeSet<OwnedRoomId>,
    /// What each room's timeline took in.
    pub appended: BTreeMap<OwnedRoomId, Appended>,
    /// Who reads differently in each room. Servers repeat the member events of
    /// senders with their messages, so that one came says nothing yet.
    pub changed_members: BTreeMap<OwnedRoomId, BTreeSet<OwnedUserId>>,
    /// Rooms that got sticky events or lost some to redactions.
    pub sticky_rooms: BTreeSet<OwnedRoomId>,
    /// Rows the response reaches were left for after its commit, marked as
    /// stale: [`RoomsModel::apply_held`](super::RoomsModel::apply_held) works
    /// them out before it returns.
    pub rows_left_stale: bool,
}

impl ApplyOutcome {
    pub(crate) fn brought_encrypted(&self, room_id: &RoomId) -> bool {
        self.appended
            .get(room_id)
            .is_some_and(|appended| !appended.encrypted.is_empty())
    }
}

/// What a response did to a room's timeline, for the views on it.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Appended {
    /// New to the room, oldest first.
    pub fresh: Vec<OwnedEventId>,
    /// Of `fresh`, those waiting to be decrypted.
    pub encrypted: Vec<OwnedEventId>,
    /// Events stood elsewhere in the timeline than they do now.
    pub moved: bool,
    /// Stored events that a copy showed to have been redacted.
    pub redacted: Vec<OwnedEventId>,
    /// What the redactions among `fresh` take away.
    pub taken_back: Vec<OwnedEventId>,
    pub gap_added: bool,
}

impl Appended {
    fn of(appended: &event_log::LiveAppend) -> Self {
        let ids = |events: &mut dyn Iterator<Item = &StoredEvent>| {
            events.map(|event| event.event_id.clone()).collect()
        };
        Self {
            fresh: ids(&mut appended.fresh.iter()),
            encrypted: ids(&mut appended
                .fresh
                .iter()
                .filter(|event| event_log::is_undecrypted(event))),
            moved: appended.moved,
            redacted: appended.redacted.clone(),
            taken_back: appended
                .fresh
                .iter()
                .filter_map(event_log::redaction_target)
                .collect(),
            gap_added: appended.gap_added,
        }
    }
}

/// The inputs of one application of a response.
pub struct ApplyContext<'a> {
    pub user_id: &'a UserId,
    pub rules: &'a RoomRules,
    /// When the response came in, the time of an invite without any of its own.
    pub received_at: MilliSecondsSinceUnixEpoch,
    pub pack_revisions: &'a PackRevisions,
    pub accepted: &'a AcceptedWrites,
}

#[derive(Deserialize)]
struct StateHead {
    #[serde(rename = "type")]
    event_type: StateEventType,
    state_key: String,
    event_id: Option<OwnedEventId>,
}

pub fn apply_batch(
    tx: &mut ReplayableTx<'_>,
    batch: &SyncBatch,
    context: &ApplyContext<'_>,
) -> Result<ApplyOutcome, StoreError> {
    let earlier = if batch.account_data.is_empty() {
        None
    } else {
        Some(AccountView::read(tx, context.user_id)?)
    };
    let mut outcome = ApplyOutcome {
        changed_account_data: apply_account_data(tx, batch)?,
        ..ApplyOutcome::default()
    };
    if outcome
        .changed_account_data
        .contains(&GlobalAccountDataEventType::IgnoredUserList)
    {
        // Servers count no replies of those ignored, so no count stored
        // goes by the list as it is now.
        tx.unbound_thread_counts()?;
    }
    let account = AccountView::read(tx, context.user_id)?;
    let reach = AccountReach::of(earlier.as_ref(), &account, &outcome.changed_account_data);
    if let Some(stale) = reach.every_row {
        // Every row waits to be worked out again, which is too much for the
        // write that holds everyone else up: the rows say so from this
        // commit on, and get their turn after it, a few at a time.
        tx.mark_rooms_stale(stale)?;
        outcome.rows_left_stale = true;
    }
    tx.remove_expired_sticky_events(context.received_at)?;

    let mut work = BTreeMap::new();
    let mut carried = BTreeMap::new();
    for (room_id, room_batch) in &batch.rooms {
        let (mut room_work, mut room) = apply_room(tx, room_id, room_batch, context, &mut outcome)?;
        if context.accepted.covers(room_id) {
            // What is put back is none of what the response was seen to
            // change.
            room_work.reach_everything();
            // What restoring reads and changes is the stored row.
            if let Some(room) = room.take() {
                tx.put_room(&room.room)?;
            }
            if context.accepted.restore(tx, room_id)? {
                outcome.membership_changes.remove(room_id);
            }
        }
        carried.extend(room.map(|room| (room_id.clone(), room)));
        work.insert(room_id.clone(), room_work);
    }
    for room_id in reach.direct {
        work.entry(room_id)
            .or_insert_with(RowWork::of_sync)
            .reach_everything();
    }
    let moved = outcome.membership_changes.keys().cloned().collect();
    outcome.changed_rooms = refresh_rooms(tx, work, carried, moved, context.rules, &account)?;
    Ok(outcome)
}

/// How far a change of the account's data reaches into the rows.
#[derive(Default)]
struct AccountReach {
    /// Every row has to be worked out again, this far.
    every_row: Option<Staleness>,
    /// Rooms `m.direct` says something else of than before.
    direct: BTreeSet<OwnedRoomId>,
}

impl AccountReach {
    /// Servers write the same rules and lists out in other words, and
    /// `m.direct` changes with every direct chat made, so what counts is what
    /// the events say, and of which rooms.
    fn of(
        earlier: Option<&AccountView>,
        account: &AccountView,
        changed: &[GlobalAccountDataEventType],
    ) -> Self {
        let Some(earlier) = earlier else {
            return Self::default();
        };
        let every_row = if !earlier.judges_like(account) {
            Some(Staleness::Row)
        } else if changed.iter().any(is_media_preview_config) {
            // Nothing stored reads differently, but every row is read anew.
            Some(Staleness::Summary)
        } else {
            None
        };
        Self {
            every_row,
            direct: earlier.rooms_direct_differs_in(account),
        }
    }
}

fn is_media_preview_config(event_type: &GlobalAccountDataEventType) -> bool {
    media_previews::MEDIA_PREVIEW_CONFIG_TYPES.contains(&event_type.to_string().as_str())
}

/// What the response really changed. Servers repeat account data on
/// reconnecting, which must not cost a recount of every room or tell the user
/// interface anything.
fn apply_account_data(
    tx: &mut ReplayableTx<'_>,
    batch: &SyncBatch,
) -> Result<Vec<GlobalAccountDataEventType>, StoreError> {
    let mut changed = Vec::new();
    for raw in &batch.account_data {
        let Some(head) = TypeHead::of(raw) else {
            continue;
        };
        let event_type = GlobalAccountDataEventType::from(head.event_type);
        let stored = tx.account_data(&event_type)?;
        if stored.is_none_or(|stored| stored.json().get() != raw.json().get()) {
            tx.put_account_data(&event_type, raw)?;
            changed.push(event_type);
        }
    }
    Ok(changed)
}

fn apply_room(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    batch: &RoomBatch,
    context: &ApplyContext<'_>,
    outcome: &mut ApplyOutcome,
) -> Result<(RowWork, Option<Carried>), StoreError> {
    let mut work = RowWork {
        details: apply_room_account_data(tx, room_id, batch)?,
        ..RowWork::of_sync()
    };
    if apply_receipts(tx, room_id, batch, context.user_id)? {
        work.recount();
    }
    if apply_sticky_events(tx, room_id, batch, context.received_at)? {
        outcome.sticky_rooms.insert(room_id.to_owned());
    }
    // An entry from the extensions alone says nothing of the room itself: it
    // may well be one the user is not in.
    let Some(entry) = &batch.room else {
        return Ok((work, None));
    };
    let stored = tx.room(room_id)?;
    let before = stored.as_ref().map(|room| room.membership.clone());
    let mut room = stored
        .clone()
        .unwrap_or_else(|| new_room(room_id.to_owned()));
    room.sync_generation += 1;

    match &entry.invite_state {
        Some(invite_state) => {
            apply_invite(tx, &mut room, invite_state, context)?;
            work.reach_everything();
        }
        None => {
            let state = apply_required_state(
                tx,
                &mut room,
                entry,
                batch.state.as_ref(),
                context.user_id,
                outcome,
            )?;
            work.details |= state.changed;
            let rejoined = before != Some(MembershipState::Join);
            room.own_member_known = state.names_own_member || (room.own_member_known && !rejoined);
            if state.reaches_push_rules {
                work.recount();
            }
            work.details |= apply_timeline_members(tx, room_id, &entry.timeline, outcome)?;
            if apply_timeline_packs(tx, room_id, &entry.timeline, context.pack_revisions)? {
                outcome.changed_packs.insert(room_id.to_owned());
            }
            let first_history =
                before != Some(MembershipState::Join) && tx.last_chunk_id(room_id)?.is_none();
            let appended = event_log::append_live(
                tx,
                room_id,
                &entry.timeline,
                entry.prev_batch.as_deref(),
                entry.limited,
                context.user_id,
            )?;
            if !room.own_member_known
                && let Some(newest) = appended.fresh.last()
            {
                room.notifies_after = Some(newest.event_id.clone());
                // Whatever notified before the user's own member went
                // missing lies before that event now, and is silent.
                if room.notification_count > 0 || room.highlight_count > 0 {
                    work.recount();
                }
            }
            if first_history {
                work.unread_floor = appended.fresh.first().map(|event| event.event_id.clone());
            }
            outcome
                .appended
                .insert(room_id.to_owned(), Appended::of(&appended));
            note_appended(&mut work, appended);
        }
    }
    if apply_room_properties(tx, &mut room, entry)? == PropertiesChanged::Members {
        work.details = true;
        work.recount();
    }
    if entry.limited {
        room.members_complete = false;
    }
    if before.as_ref() != Some(&room.membership) {
        outcome
            .membership_changes
            .insert(room_id.to_owned(), room.membership.clone());
        work.reach_everything();
    }
    // Stored with what the row adds up to, in one write.
    Ok((work, Some(Carried { room, stored })))
}

/// A redaction takes back what was counted and a moved event what it was
/// counted after, so neither can just add to the counts, and an event that
/// came after its redaction is stored as something else than what came.
fn note_appended(work: &mut RowWork, appended: event_log::LiveAppend) {
    let event_log::LiveAppend {
        fresh,
        moved,
        redacted,
        fresh_taken_back,
        gap_added,
    } = appended;
    let rewritten = moved || !redacted.is_empty() || fresh_taken_back;
    work.preview |= !fresh.is_empty() || rewritten || gap_added;
    if rewritten || fresh.iter().any(|event| redaction_target(event).is_some()) {
        work.recount();
    } else if !fresh.is_empty() {
        work.add_fresh(fresh);
    }
}

#[derive(PartialEq, Eq)]
enum PropertiesChanged {
    Nothing,
    /// Who is in the room, which names it and goes into push conditions.
    Members,
}

/// Servers leave what the timeline shows out of the required state, and the
/// store has to know who is in the room by the next response: that one is
/// told apart from this one by what the store says.
fn apply_timeline_members<T>(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    timeline: &[Raw<T>],
    outcome: &mut ApplyOutcome,
) -> Result<bool, StoreError> {
    let mut power_levels = None;
    let mut changed = false;
    for raw in timeline {
        let Ok(head) = raw.deserialize_as_unchecked::<StateHead>() else {
            continue;
        };
        if head.event_type != StateEventType::RoomMember {
            continue;
        }
        let Ok(user_id) = UserId::parse(&head.state_key) else {
            continue;
        };
        let Ok(Some(content)) = raw.get_field::<RoomMemberEventContent>("content") else {
            continue;
        };
        if let Some(event_id) = head.event_id {
            tx.put_state_event(&StateRow {
                room_id: room_id.to_owned(),
                event_type: head.event_type,
                state_key: head.state_key,
                event_id,
                raw: raw.clone().cast_unchecked(),
            })?;
        }
        let levels = match &power_levels {
            Some(levels) => levels,
            None => power_levels.insert(state::power_levels(tx, room_id)?),
        };
        let member = MemberRow {
            room_id: room_id.to_owned(),
            power: power_of(levels, &user_id),
            user_id,
            membership: content.membership,
            display_name: content.displayname,
            avatar: content.avatar_url,
        };
        put_member_of_sync(tx, member, outcome)?;
        changed = true;
    }
    Ok(changed)
}

fn reads_the_same(stored: Option<&MemberRow>, member: &MemberRow) -> bool {
    stored.is_some_and(|stored| {
        stored.membership == member.membership
            && stored.display_name == member.display_name
            && stored.avatar == member.avatar
    })
}

fn put_member_of_sync(
    tx: &mut ReplayableTx<'_>,
    member: MemberRow,
    outcome: &mut ApplyOutcome,
) -> Result<(), StoreError> {
    let stored = tx.member(&member.room_id, &member.user_id)?;
    if !reads_the_same(stored.as_ref(), &member) {
        outcome
            .changed_members
            .entry(member.room_id.clone())
            .or_default()
            .insert(member.user_id.clone());
    }
    tx.put_member(&member)
}

fn apply_room_properties(
    tx: &mut ReplayableTx<'_>,
    room: &mut StoredRoom,
    entry: &v5::response::Room,
) -> Result<PropertiesChanged, StoreError> {
    let mut changed = PropertiesChanged::Nothing;
    if entry.avatar.is_null() {
        room.avatar = None;
    } else if let Some(avatar) = entry.avatar.as_ref().into_option() {
        room.avatar = Some(avatar.clone());
    }
    if let Some(count) = entry.joined_count
        && room.joined_count != u64::from(count)
    {
        room.joined_count = count.into();
        changed = PropertiesChanged::Members;
    }
    if let Some(count) = entry.invited_count
        && room.invited_count != u64::from(count)
    {
        room.invited_count = count.into();
        changed = PropertiesChanged::Members;
    }
    if let Some(heroes) = &entry.heroes {
        let heroes: Vec<HeroRow> = heroes
            .iter()
            .map(|hero| HeroRow {
                user_id: hero.user_id.clone(),
                name: hero.name.clone(),
                avatar: hero.avatar.clone(),
            })
            .collect();
        if tx.room_heroes(&room.room_id)? != heroes {
            tx.set_room_heroes(&room.room_id, &heroes)?;
            changed = PropertiesChanged::Members;
        }
    }
    if let Some(stamp) = entry.bump_stamp {
        room.bump_stamp = i64::try_from(u64::from(stamp)).ok();
    }
    Ok(changed)
}

fn apply_invite(
    tx: &mut ReplayableTx<'_>,
    room: &mut StoredRoom,
    invite_state: &[Raw<AnyStrippedStateEvent>],
    context: &ApplyContext<'_>,
) -> Result<(), StoreError> {
    let room_id = room.room_id.clone();
    tx.clear_stripped_state(&room_id)?;
    room.membership = MembershipState::Invite;
    room.invite_seen_at.get_or_insert(context.received_at);
    for raw in invite_state {
        let Ok(head) = raw.deserialize_as_unchecked::<StrippedHead>() else {
            continue;
        };
        tx.put_stripped_state(&StrippedStateRow {
            room_id: room_id.clone(),
            event_type: head.event_type.clone(),
            state_key: head.state_key.clone(),
            raw: raw.clone(),
        })?;
        match head.event_type {
            StateEventType::RoomMember if head.state_key == context.user_id.as_str() => {
                let content = raw.get_field::<RoomMemberEventContent>("content");
                if let Ok(Some(content)) = content
                    && content.membership == MembershipState::Knock
                {
                    room.membership = MembershipState::Knock;
                }
            }
            StateEventType::RoomEncryption => room.encryption = RoomEncryption::Encrypted,
            StateEventType::RoomAvatar => {
                let content = raw.get_field::<RoomAvatarEventContent>("content");
                room.avatar = content.ok().flatten().and_then(|content| content.url);
            }
            _ => {}
        }
    }
    Ok(())
}

#[derive(Deserialize)]
struct StrippedHead {
    #[serde(rename = "type")]
    event_type: StateEventType,
    state_key: String,
}

/// What a response's state changed of a room.
#[derive(Default)]
struct StateChange {
    changed: bool,
    /// A push condition reads what changed, so stored events may judge
    /// differently now.
    reaches_push_rules: bool,
    names_own_member: bool,
}

/// State a push condition reads. Who may notify comes from the power levels,
/// and the room's creators outrank them.
fn reaches_push_rules(event_type: &StateEventType) -> bool {
    matches!(
        event_type,
        StateEventType::RoomPowerLevels | StateEventType::RoomCreate
    )
}

/// What the store knew of a room's members when a `/members` request went out.
/// Its answer can be older than anything sync brought since, and sync won't
/// bring that again, so this is what tells the two apart.
#[derive(Debug, Default)]
pub struct MembersAsked {
    member_events: BTreeMap<String, OwnedEventId>,
    last_chunk: Option<i64>,
    generation: u64,
}

impl MembersAsked {
    pub(super) fn generation(&self) -> u64 {
        self.generation
    }
}

pub(super) fn members_asked(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    generation: u64,
) -> Result<MembersAsked, StoreError> {
    let rows = tx.state_events_of_type(room_id, &StateEventType::RoomMember)?;
    Ok(MembersAsked {
        member_events: rows
            .into_iter()
            .map(|row| (row.state_key, row.event_id))
            .collect(),
        last_chunk: tx.last_chunk_id(room_id)?,
        generation,
    })
}

/// [`members_asked`] for the member event of `user_id` alone, which nobody
/// needs to ask for when the store has a member of them, or when the user
/// isn't in the room.
pub(super) fn member_asked(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    user_id: &UserId,
    generation: u64,
) -> Result<Option<MembersAsked>, StoreError> {
    let joined = tx
        .room(room_id)?
        .is_some_and(|room| room.membership == MembershipState::Join);
    if !joined || tx.member(room_id, user_id)?.is_some() {
        return Ok(None);
    }
    let stored = tx.state_event(room_id, &StateEventType::RoomMember, user_id.as_str())?;
    Ok(Some(MembersAsked {
        member_events: stored
            .into_iter()
            .map(|row| (row.state_key, row.event_id))
            .collect(),
        last_chunk: tx.last_chunk_id(room_id)?,
        generation,
    }))
}

/// What a `/members` answer says that the store doesn't know yet.
#[derive(Debug, Default)]
pub struct AllMembers {
    pub encrypted: bool,
    /// Who can read what is sent to the room from now on.
    pub active: BTreeSet<OwnedUserId>,
    /// Those of `active` the store has in another membership, or not at all.
    pub arrived: BTreeSet<OwnedUserId>,
    /// That is not who the store has: the room key in use has to go.
    pub recipients_changed: bool,
}

fn is_active(membership: &MembershipState) -> bool {
    matches!(membership, MembershipState::Join | MembershipState::Invite)
}

/// One member event of a `/members` answer.
struct AnsweredMember {
    event_type: StateEventType,
    state_key: String,
    event_id: OwnedEventId,
    user_id: OwnedUserId,
    content: RoomMemberEventContent,
}

fn answered_members(
    chunk: &[Raw<RoomMemberEvent>],
) -> impl Iterator<Item = (&Raw<RoomMemberEvent>, AnsweredMember)> {
    chunk.iter().filter_map(|raw| {
        let head = raw.deserialize_as_unchecked::<StateHead>().ok()?;
        let event_id = head.event_id?;
        let user_id = UserId::parse(&head.state_key).ok()?;
        let content = raw.get_field::<RoomMemberEventContent>("content").ok()??;
        let member = AnsweredMember {
            event_type: head.event_type,
            state_key: head.state_key,
            event_id,
            user_id,
            content,
        };
        Some((raw, member))
    })
}

/// A member sync moved on since `asked` stays as sync left them: the answer
/// may well have someone back who is gone by now.
fn sync_moved_on(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    asked: &MembersAsked,
    state_key: &str,
) -> Result<bool, StoreError> {
    let stored = tx.state_event(room_id, &StateEventType::RoomMember, state_key)?;
    let stored = stored.map(|row| row.event_id);
    Ok(stored.as_ref() != asked.member_events.get(state_key))
}

/// Reads what storing a `/members` answer to a request sent at `asked` would
/// change, for what has to be done before anyone can see that.
pub(super) fn members_found(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    asked: &MembersAsked,
    chunk: &[Raw<RoomMemberEvent>],
) -> Result<AllMembers, StoreError> {
    let Some(room) = tx.room(room_id)? else {
        return Ok(AllMembers::default());
    };
    let mut found = AllMembers {
        encrypted: stored_encryption(tx, &room)? == RoomEncryption::Encrypted,
        ..AllMembers::default()
    };
    for (_, member) in answered_members(chunk) {
        let before = tx.member(room_id, &member.user_id)?;
        let before = before.map(|row| row.membership);
        if sync_moved_on(tx, room_id, asked, &member.state_key)? {
            if before.as_ref().is_some_and(is_active) {
                found.active.insert(member.user_id);
            }
            continue;
        }
        let membership = &member.content.membership;
        found.recipients_changed |= changes_key_recipients(before.as_ref(), membership);
        if is_active(membership) {
            if before.as_ref() != Some(membership) {
                found.arrived.insert(member.user_id.clone());
            }
            found.active.insert(member.user_id);
        }
    }
    Ok(found)
}

/// Takes in member events asked for at `asked`: all of them when the answer
/// is `complete`, which then has the room's members complete as far as sync
/// didn't move on since. A room gone by now stays gone. Returns who reads
/// differently now.
pub(super) fn store_members(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    asked: &MembersAsked,
    chunk: &[Raw<RoomMemberEvent>],
    complete: bool,
    own_user: &UserId,
) -> Result<BTreeSet<OwnedUserId>, StoreError> {
    let mut changed = BTreeSet::new();
    let Some(mut room) = tx.room(room_id)? else {
        return Ok(changed);
    };
    let power_levels = state::power_levels(tx, room_id)?;
    for (raw, member) in answered_members(chunk) {
        room.own_member_known |= member.user_id == own_user;
        if sync_moved_on(tx, room_id, asked, &member.state_key)? {
            continue;
        }
        tx.put_state_event(&StateRow {
            room_id: room_id.to_owned(),
            event_type: member.event_type,
            state_key: member.state_key,
            event_id: member.event_id,
            raw: raw.clone().cast_unchecked(),
        })?;
        let row = MemberRow {
            room_id: room_id.to_owned(),
            power: power_of(&power_levels, &member.user_id),
            user_id: member.user_id,
            membership: member.content.membership,
            display_name: member.content.displayname,
            avatar: member.content.avatar_url,
        };
        if !reads_the_same(tx.member(room_id, &row.user_id)?.as_ref(), &row) {
            changed.insert(row.user_id.clone());
        }
        tx.put_member(&row)?;
    }
    // A gap since means members who changed unseen by both.
    room.members_complete |= complete && tx.last_chunk_id(room_id)? == asked.last_chunk;
    tx.put_room(&room)?;
    Ok(changed)
}

fn apply_required_state(
    tx: &mut ReplayableTx<'_>,
    room: &mut StoredRoom,
    entry: &v5::response::Room,
    coverage: Option<&StateCoverage>,
    own_user: &UserId,
    outcome: &mut ApplyOutcome,
) -> Result<StateChange, StoreError> {
    let room_id = room.room_id.clone();
    let was_encrypted = room.is_encrypted();
    if is_stripped(&room.membership) {
        tx.clear_stripped_state(&room_id)?;
    }
    if room.membership != MembershipState::Join && room.encryption == RoomEncryption::NotEncrypted {
        room.encryption = RoomEncryption::Unknown;
    }
    room.membership = MembershipState::Join;

    let mut received = BTreeSet::new();
    let mut change = StateChange::default();
    let mut members = Vec::new();
    for raw in &entry.required_state {
        let Ok(head) = raw.deserialize_as_unchecked::<StateHead>() else {
            continue;
        };
        let Some(event_id) = head.event_id else {
            continue;
        };
        received.insert((head.event_type.clone(), head.state_key.clone()));
        change.changed = true;
        let is_own_member =
            head.event_type == StateEventType::RoomMember && head.state_key == own_user.as_str();
        change.names_own_member |= is_own_member;
        if is_own_member || reaches_push_rules(&head.event_type) {
            let stored = tx.state_event(&room_id, &head.event_type, &head.state_key)?;
            change.reaches_push_rules |=
                stored.is_none_or(|stored| stored.raw.json().get() != raw.json().get());
        }
        let state = StateRow {
            room_id: room_id.clone(),
            event_type: head.event_type.clone(),
            state_key: head.state_key.clone(),
            event_id,
            raw: raw.clone(),
        };
        if head.event_type.to_string() == CALL_MEMBER {
            tx.keep_call_state_event(&state)?;
        }
        tx.put_state_event(&state)?;
        match head.event_type {
            StateEventType::RoomMember => members.push((head.state_key, raw)),
            StateEventType::RoomEncryption => room.encryption = RoomEncryption::Encrypted,
            StateEventType::RoomAvatar => {
                let content = raw.get_field::<RoomAvatarEventContent>("content");
                room.avatar = content.ok().flatten().and_then(|content| content.url);
            }
            _ => {}
        }
    }
    if let Some(coverage) = coverage {
        let removed = remove_absent_state(tx, room, coverage, &received)?;
        change.changed |= !removed.is_empty();
        change.reaches_push_rules |= removed.iter().any(reaches_push_rules);
        let proves_unencrypted = coverage.missing_means_absent(&StateEventType::RoomEncryption, "")
            && tx
                .state_event(&room_id, &StateEventType::RoomEncryption, "")?
                .is_none();
        if room.encryption == RoomEncryption::Unknown && proves_unencrypted {
            room.encryption = RoomEncryption::NotEncrypted;
        }
    }

    let power_levels = if members.is_empty() && !change.reaches_push_rules {
        None
    } else {
        Some(state::power_levels(tx, &room_id)?)
    };
    let mut joined_or_invited = BTreeSet::new();
    for (state_key, raw) in members {
        let Ok(user_id) = UserId::parse(&state_key) else {
            continue;
        };
        let Ok(Some(content)) = raw.get_field::<RoomMemberEventContent>("content") else {
            continue;
        };
        if user_id == own_user {
            room.membership = content.membership.clone();
        }
        if matches!(
            content.membership,
            MembershipState::Join | MembershipState::Invite
        ) {
            joined_or_invited.insert(user_id.clone());
        }
        let member = MemberRow {
            room_id: room_id.clone(),
            power: power_levels
                .as_ref()
                .map_or(0, |levels| power_of(levels, &user_id)),
            user_id,
            membership: content.membership,
            display_name: content.displayname,
            avatar: content.avatar_url,
        };
        put_member_of_sync(tx, member, outcome)?;
    }
    if let Some(power_levels) = &power_levels
        && change.reaches_push_rules
    {
        set_member_powers(tx, &room_id, power_levels)?;
    }

    if room.is_encrypted() {
        outcome.tracked_users.extend(joined_or_invited);
    }
    if room.is_encrypted() && !was_encrypted {
        outcome.newly_encrypted.insert(room_id.clone());
        outcome
            .tracked_users
            .extend(tx.members(&room_id)?.into_iter().filter_map(|member| {
                matches!(
                    member.membership,
                    MembershipState::Join | MembershipState::Invite
                )
                .then_some(member.user_id)
            }));
    }
    Ok(change)
}

/// Gives every stored member the power `power_levels` gives them, in one
/// statement however many they are: the levels name few of them.
fn set_member_powers(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    power_levels: &RoomPowerLevels,
) -> Result<(), StoreError> {
    let creators = power_levels.rules.privileged_creators.iter().flatten();
    let named: BTreeMap<&UserId, i64> = power_levels
        .users
        .keys()
        .chain(creators)
        .map(|user_id| (user_id.as_ref(), power_of(power_levels, user_id)))
        .collect();
    let named = serde_json::to_string(&named).map_err(|error| StoreError::Io(error.into()))?;
    tx.set_member_powers(room_id, &named, power_levels.users_default.into())
}

pub(crate) fn power_of(power_levels: &RoomPowerLevels, user_id: &UserId) -> i64 {
    match power_levels.for_user(user_id) {
        UserPowerLevel::Infinite => i64::MAX,
        UserPowerLevel::Int(level) => level.into(),
        _ => 0,
    }
}

/// Only a whole answer can prove state gone. An event that went missing from
/// any other answer has merely not changed, and `$LAZY` promises nothing.
/// The user's own member event is left alone: a room in the list without it
/// is a server's omission, which must not turn into having left. And
/// encryption can't be switched off, so an answer without it only settles
/// that the room is not encrypted yet. Tells what kinds of state went.
fn remove_absent_state(
    tx: &mut ReplayableTx<'_>,
    room: &mut StoredRoom,
    coverage: &StateCoverage,
    received: &BTreeSet<(StateEventType, String)>,
) -> Result<BTreeSet<StateEventType>, StoreError> {
    let room_id = room.room_id.clone();
    let mut removed = BTreeSet::new();
    for (event_type, state_key) in coverage.selectors.as_slice() {
        if matches!(
            event_type,
            StateEventType::RoomMember | StateEventType::RoomEncryption
        ) || !coverage.missing_means_absent(event_type, state_key)
        {
            continue;
        }
        let stored_keys: Vec<String> = if state_key == "*" {
            tx.state_events_of_type(&room_id, event_type)?
                .into_iter()
                .map(|row| row.state_key)
                .collect()
        } else {
            vec![state_key.clone()]
        };
        for key in stored_keys {
            let wanted = (event_type.clone(), key);
            if received.contains(&wanted) {
                continue;
            }
            if *event_type == StateEventType::RoomAvatar {
                room.avatar = None;
            }
            if tx.remove_state_event(&room_id, &wanted.0, &wanted.1)? {
                removed.insert(wanted.0);
            }
        }
    }
    Ok(removed)
}

/// Whether any of it was stored.
fn apply_room_account_data(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    batch: &RoomBatch,
) -> Result<bool, StoreError> {
    let mut stored = false;
    for raw in &batch.account_data {
        if let Some(head) = TypeHead::of(raw) {
            let event_type = RoomAccountDataEventType::from(head.event_type);
            tx.put_room_account_data(room_id, &event_type, raw)?;
            stored = true;
        }
    }
    Ok(stored)
}

/// Whether the user's own place in the main timeline may have moved.
fn apply_receipts(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    batch: &RoomBatch,
    own_user: &UserId,
) -> Result<bool, StoreError> {
    let Some(raw) = &batch.receipts else {
        return Ok(false);
    };
    let Ok(Some(content)) = raw.get_field::<ReceiptEventContent>("content") else {
        return Ok(false);
    };
    let mut rows = Vec::new();
    for (event_id, receipts) in content.0 {
        for (receipt_type, users) in receipts {
            for (user_id, receipt) in users {
                rows.push(ReceiptRow {
                    room_id: room_id.to_owned(),
                    thread: receipt.thread,
                    receipt_type: receipt_type.clone(),
                    user_id,
                    event_id: event_id.clone(),
                    ts: receipt.ts,
                });
            }
        }
    }
    // One row stands per user and kind, and the latest of a batch is to win.
    rows.sort_by_key(|row| row.ts);
    for row in &rows {
        tx.put_receipt(row)?;
    }
    Ok(rows.iter().any(|row| {
        row.user_id == own_user && is_main_timeline_receipt(&row.thread, &row.receipt_type)
    }))
}
