//! The room list model: summaries, previews and unread state.
//!
//! A sync response goes through [`RoomsModel::apply`] into the store, in the
//! same transaction as its `pos`; a room's row is then worked out from the
//! stored state, events, receipts and account data, and nothing else. So the
//! row survives restarts, and whatever changes one of its inputs later, be it
//! a late decryption or new push rules, only takes [`RoomsModel::refresh`].
//!
//! The encoded rows are kept in memory for a [`RoomListSnapshot`], which
//! costs the reader nothing, and only rows that read differently get a new
//! revision. The app reads the snapshot through `meteor_room_list_snapshot`.

mod accepted;
pub(crate) mod account;
mod apply;
mod backfill;
mod call_rules;
mod created;
mod direct;
pub(crate) mod event_log;
mod knocks;
mod left_elsewhere;
mod list;
mod marks;
pub(crate) mod media_previews;
mod members;
mod membership;
mod name;
mod notification;
mod own_state;
mod packs;
mod preview;
pub(crate) mod push;
mod reads;
mod route;
pub(crate) mod row;
mod rules;
mod settings;
mod spaces;
pub(crate) mod state;
mod sticky;
mod tags;
pub(crate) mod unread;
mod upgrades;

#[cfg(test)]
mod live_tests;
#[cfg(test)]
mod tests;

pub use accepted::{AcceptedWrites, TagWrite};
pub use apply::{AllMembers, Appended, ApplyContext, ApplyOutcome, MembersAsked, apply_batch};
pub use backfill::{
    BackfillError, BackfillSink, Backfills, FoundInHistory, HistoryPage, HistoryUnavailable,
    RoomHistory,
};
pub use created::{CreatedRoom, DirectChat};
pub(crate) use event_log::effective_raw;
pub use knocks::{PendingKnock, RoomKnocks};
pub use left_elsewhere::{
    CheckOutcome, INVITE_CHECK_LIST, InvitePage, InvitesUnknown, JoinedRoomsUnknown,
    LeftElsewhereChecks, RoomCountWatch, ServerRooms, invite_check_body, mark_rooms_left_elsewhere,
};
pub(crate) use list::summary as room_summary;
pub use marks::{MarkRequests, MarkWrite, UnreadMarkWrites, mark_requests};
pub use members::RoomRoster;
pub use own_state::StateAsked;
pub use packs::{PackRevisions, ROOM_EMOTES};
pub(crate) use push::user_defined_mode;
pub use reads::{ReadPosition, StoredMark};
#[cfg(test)]
pub(crate) use row::new_room;
pub use row::{MARKED_UNREAD, UNSTABLE_MARKED_UNREAD};
pub use rules::{DraftWording, RoomRules};
pub use settings::{RoomAddresses, RoomDetails, RoomSecurity, SuccessorRoom};
pub(crate) use settings::{is_known_clear, is_known_encrypted, stored_encryption};
pub use spaces::{KnownRoom, LeavableRoom};
pub(crate) use state::power_levels;
pub use tags::{FAVOURITE_TAG, LOW_PRIORITY_TAG, TaggedRoom, Tags, USER_TAG_PREFIX};
pub use unread::{UnreadState, unread_mentions};

use crate::crypto::pause;
use accepted::AcceptedWrite;
use account::AccountView;
use meteor_dto::{AccountUnreadData, MessagePreviewData, RoomMessageBriefData, RoomSummaryData};
use meteor_store::{PreviewStatus, ReadTx, ReplayableTx, Store, StoreError, SyncConnection};
use meteor_sync::{RoomBatch, SyncBatch};
use row::RowWork;
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, UserId,
    events::{
        AnyRoomAccountDataEvent, RoomAccountDataEventType,
        room::member::{MembershipState, RoomMemberEvent},
    },
    serde::Raw,
};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, VecDeque},
    fmt,
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio::sync::{Mutex as AsyncMutex, OwnedMutexGuard, broadcast, watch};

/// A row of the room list.
#[derive(Debug)]
pub struct RoomListRow {
    pub room_id: OwnedRoomId,
    /// Drawn for this row when it last changed. No other row, of any room or
    /// account, has it, so the app keeps the rows it decoded by it alone.
    pub revision: u64,
    /// The encoded `RoomSummaryData`.
    pub encoded: Arc<[u8]>,
    /// What the room adds to the account's total.
    pub unread: AccountUnreadData,
}

/// The room list at one revision. Rows come in the order of their IDs: the
/// list sorts them by what it shows.
#[derive(Clone, Debug, Default)]
pub struct RoomListSnapshot {
    pub revision: u64,
    pub rows: Arc<[Arc<RoomListRow>]>,
}

/// What a new revision changed. A receiver that lagged behind takes a new
/// snapshot instead.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RoomListChange {
    pub revision: u64,
    pub changed: Vec<OwnedRoomId>,
    pub removed: Vec<OwnedRoomId>,
}

const CHANGE_BACKLOG: usize = 64;

/// The room list as of now, with what changed since a revision the reader
/// holds, so that it reads only those rows.
#[derive(Clone, Debug, Default)]
pub struct RoomListRead {
    pub snapshot: RoomListSnapshot,
    /// `None` when the reader is to take the whole list: it holds no
    /// revision of this list, or one older than the changes kept.
    pub since: Option<RoomListDelta>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RoomListDelta {
    /// Indices into the snapshot's rows, in order.
    pub changed: Vec<u32>,
    pub removed: Vec<OwnedRoomId>,
}

/// Revisions of rows and of lists are drawn for the whole process rather than
/// per list, so that a row revision names one content even across accounts
/// and a sign out and in again.
static LAST_REVISION: AtomicU64 = AtomicU64::new(0);

fn next_revision() -> u64 {
    LAST_REVISION.fetch_add(1, Ordering::Relaxed) + 1
}

#[derive(Default)]
struct Rows {
    by_room: BTreeMap<OwnedRoomId, Arc<RoomListRow>>,
    snapshot: RoomListSnapshot,
    last_ticket: u64,
    /// The changes of the latest revisions, oldest first, as many as
    /// receivers of `changes` may lag behind.
    log: VecDeque<RoomListChange>,
    /// The revision before the oldest change in `log`, once one was dropped.
    log_floor: Option<u64>,
    /// The ticket of the read each room's row comes from.
    newest_ticket: BTreeMap<OwnedRoomId, u64>,
    /// How many [`RowHold`]s each room has.
    held: BTreeMap<OwnedRoomId, u32>,
    /// Rooms a hold ended on, for the next publish to set right: an end
    /// without an owner to see to it, such as sync stopping, can't wait there.
    unsettled: BTreeSet<OwnedRoomId>,
}

impl Rows {
    fn delta_since(&self, since: u64, snapshot: &RoomListSnapshot) -> Option<RoomListDelta> {
        if since == 0 {
            return None;
        }
        if since == snapshot.revision {
            return Some(RoomListDelta::default());
        }
        // Revisions are drawn for the whole process, so one this list never
        // had is in no change here, whichever list it came from.
        let known =
            self.log_floor == Some(since) || self.log.iter().any(|change| change.revision == since);
        if !known {
            return None;
        }
        let touched: BTreeSet<&OwnedRoomId> = self
            .log
            .iter()
            .filter(|change| change.revision > since)
            .flat_map(|change| change.changed.iter().chain(&change.removed))
            .collect();
        let mut delta = RoomListDelta::default();
        for room_id in touched {
            match snapshot
                .rows
                .binary_search_by(|row| row.room_id.cmp(room_id))
            {
                Ok(index) => delta.changed.push(index as u32),
                Err(_) => delta.removed.push(room_id.clone()),
            }
        }
        Some(delta)
    }
}

/// Has a room's row not tell of its latest message as undecryptable, all else
/// of the row going out as usual: encrypted events are about to reach the
/// store, or have and wait to be decrypted. Taken before they are stored, since
/// anyone may publish the room from then on.
///
/// Whoever holds this ends it by dropping it, and failing or being cancelled
/// does just that.
pub struct RowHold {
    rows: Arc<Mutex<Rows>>,
    room_id: OwnedRoomId,
}

impl fmt::Debug for RowHold {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "RowHold({})", self.room_id)
    }
}

impl Drop for RowHold {
    fn drop(&mut self) {
        let mut rows = self.rows.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(holds) = rows.held.get_mut(&self.room_id) {
            *holds -= 1;
            if *holds == 0 {
                rows.held.remove(&self.room_id);
            }
        }
        rows.unsettled.insert(self.room_id.clone());
    }
}

/// Holds by room, of what a response brought.
pub type RowHolds = BTreeMap<OwnedRoomId, RowHold>;

/// The rooms of one account.
pub struct RoomsModel {
    store: Arc<Store>,
    user_id: OwnedUserId,
    rules: Arc<RoomRules>,
    pack_revisions: Arc<PackRevisions>,
    rows: Arc<Mutex<Rows>>,
    changes: broadcast::Sender<RoomListChange>,
    /// Counts the times the server's members moved past what the store has,
    /// so that an answer asked for before one can't pass for complete.
    members_outdated: Arc<AtomicU64>,
    accepted: Arc<AcceptedWrites>,
    /// One request to fill a room's gaps at a time, whoever asks: what comes
    /// back rewires the chunk chain around the gap it was asked for.
    gap_turns: Mutex<HashMap<OwnedRoomId, Arc<AsyncMutex<()>>>>,
    members_turns: Mutex<HashMap<OwnedRoomId, Arc<AsyncMutex<()>>>>,
    /// Moves on when a room goes out whose preview takes older history.
    previews_unsettled: watch::Sender<u64>,
    /// Holds a publish back between its read and taking the result in.
    #[cfg(test)]
    read_pause: Mutex<Option<Box<dyn FnOnce() + Send>>>,
}

impl RoomsModel {
    /// Waits for the room's turn to fill a gap, which lasts as long as the
    /// guard does.
    pub(crate) async fn gap_turn(&self, room_id: &RoomId) -> OwnedMutexGuard<()> {
        let turn = self
            .gap_turns
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(room_id.to_owned())
            .or_default()
            .clone();
        turn.lock_owned().await
    }

    /// Waits for the room's turn to tell the machine of its members from what
    /// the store says, which lasts until what was told is committed: a room
    /// turning encrypted between a sync and a `/members` answer would
    /// otherwise have each read the room before the other went in, and the
    /// devices of whoever only the other brought would go unasked for.
    pub(crate) async fn members_turn(&self, room_id: &RoomId) -> OwnedMutexGuard<()> {
        let turn = self
            .members_turns
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(room_id.to_owned())
            .or_default()
            .clone();
        pause::at("rooms.members.turn").await;
        turn.lock_owned().await
    }

    /// Those holding the room's gap turn or waiting for it.
    #[cfg(test)]
    pub(crate) fn gap_turn_takers(&self, room_id: &RoomId) -> usize {
        let turns = self
            .gap_turns
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        turns
            .get(room_id)
            .map_or(0, |turn| Arc::strong_count(turn) - 1)
    }

    pub async fn open(
        store: Arc<Store>,
        user_id: OwnedUserId,
        rules: Arc<RoomRules>,
    ) -> Result<Self, StoreError> {
        let (changes, _) = broadcast::channel(CHANGE_BACKLOG);
        let model = Self {
            store,
            user_id,
            rules,
            pack_revisions: Arc::default(),
            rows: Arc::default(),
            members_outdated: Arc::default(),
            accepted: Arc::default(),
            changes,
            gap_turns: Mutex::default(),
            members_turns: Mutex::default(),
            previews_unsettled: watch::Sender::new(0),
            #[cfg(test)]
            read_pause: Mutex::default(),
        };
        model.publish_all().await?;
        Ok(model)
    }

    pub(crate) fn hides_unknown_msgtypes(&self) -> bool {
        self.rules.hides_unknown_msgtypes()
    }

    pub(crate) fn rules(&self) -> Arc<RoomRules> {
        self.rules.clone()
    }

    pub(crate) fn store(&self) -> &Store {
        &self.store
    }

    pub(crate) fn pack_revisions(&self) -> &Arc<PackRevisions> {
        &self.pack_revisions
    }

    pub fn snapshot(&self) -> RoomListSnapshot {
        self.lock_rows().snapshot.clone()
    }

    /// The list as of now, along with what changed since list revision
    /// `since` if this list had that revision and still knows what came after.
    pub fn read_since(&self, since: u64) -> RoomListRead {
        let rows = self.lock_rows();
        let snapshot = rows.snapshot.clone();
        let since = rows.delta_since(since, &snapshot);
        RoomListRead { snapshot, since }
    }

    pub fn subscribe(&self) -> broadcast::Receiver<RoomListChange> {
        self.changes.subscribe()
    }

    /// [`Self::apply_held`] for who decrypts nothing after it.
    pub async fn apply(
        &self,
        batch: Arc<SyncBatch>,
        received_at: MilliSecondsSinceUnixEpoch,
    ) -> Result<ApplyOutcome, StoreError> {
        let (outcome, _) = self.apply_held(batch, received_at).await?;
        Ok(outcome)
    }

    /// Stores a sync response along with its `pos`, and updates the list.
    /// `received_at` belongs to the response, so that the same response always
    /// gives the same rows. The holds are on rooms that took in encrypted
    /// events, for whoever decrypts those.
    pub async fn apply_held(
        &self,
        batch: Arc<SyncBatch>,
        received_at: MilliSecondsSinceUnixEpoch,
    ) -> Result<(ApplyOutcome, RowHolds), StoreError> {
        let mut holds = self.hold_rooms_bringing_encrypted(&batch);
        let user_id = self.user_id.clone();
        let rules = self.rules.clone();
        let pack_revisions = self.pack_revisions.clone();
        let accepted = self.accepted.clone();
        let answer = batch.clone();
        let outcome = self
            .store
            .write_replayable(move |tx| {
                let context = ApplyContext {
                    user_id: &user_id,
                    rules: rules.as_ref(),
                    received_at,
                    pack_revisions: &pack_revisions,
                    accepted: &accepted,
                };
                let outcome = apply_batch(tx, &batch, &context)?;
                tx.set_sync_pos(SyncConnection::Rooms, &batch.pos)?;
                Ok(outcome)
            })
            .await?;
        for (room_id, room) in &answer.rooms {
            self.accepted.answered(room_id, room);
        }
        if !outcome.changed_rooms.is_empty() {
            pause::at("rooms.sync.stored").await;
        }
        holds.retain(|room_id, _| outcome.brought_encrypted(room_id));
        // A room on the list that took in encrypted events goes out from the
        // timelines, once they tried decrypting: its row would otherwise tell of
        // a new message as undecryptable that reads fine a moment later. A room
        // new to the list has nothing to tell yet, and waiting would hold up the
        // first screen.
        let rooms = outcome
            .changed_rooms
            .iter()
            .filter(|room_id| !holds.contains_key(*room_id))
            .cloned()
            .collect();
        self.publish(rooms).await?;
        Ok((outcome, holds))
    }

    fn hold_rooms_bringing_encrypted(&self, batch: &SyncBatch) -> RowHolds {
        let mut rows = self.lock_rows();
        let mut holds = RowHolds::new();
        for (room_id, room) in &batch.rooms {
            if rows.by_room.contains_key(room_id) && brings_encrypted(room) {
                *rows.held.entry(room_id.clone()).or_default() += 1;
                let hold = RowHold {
                    rows: self.rows.clone(),
                    room_id: room_id.clone(),
                };
                holds.insert(room_id.clone(), hold);
            }
        }
        holds
    }

    /// Works the rooms out again after something they depend on changed:
    /// an event decrypted, a draft saved, a message queued or sent, a setting
    /// of what shows flipped.
    pub async fn refresh(&self, rooms: BTreeSet<OwnedRoomId>) -> Result<(), StoreError> {
        let refresh = self.row_refresh();
        let touched = self
            .store
            .write_replayable(move |tx| refresh.run(tx, rooms))
            .await?;
        self.publish_refreshed(touched).await
    }

    /// [`Self::refresh`] for a write of someone else's to run before it
    /// commits, so that the rows commit together with what changed them.
    pub(crate) fn row_refresh(&self) -> RowRefresh {
        RowRefresh {
            user_id: self.user_id.clone(),
            rules: self.rules.clone(),
        }
    }

    /// Hands out the rows a [`RowRefresh`] touched, once its write committed.
    pub(crate) async fn publish_refreshed(
        &self,
        touched: BTreeSet<OwnedRoomId>,
    ) -> Result<(), StoreError> {
        self.publish(touched.into_iter().collect()).await
    }

    /// To be taken before a `/members` request goes out, for its answer.
    pub async fn members_asked(&self, room_id: &RoomId) -> Result<MembersAsked, StoreError> {
        let room_id = room_id.to_owned();
        let generation = self.members_outdated.load(Ordering::SeqCst);
        self.store
            .read(move |tx| apply::members_asked(tx, &room_id, generation))
            .await
    }

    /// [`Self::members_asked`] for one member event, `None` when the store has
    /// a member of `user_id` or the user isn't in the room.
    pub async fn member_asked(
        &self,
        room_id: &RoomId,
        user_id: &UserId,
    ) -> Result<Option<MembersAsked>, StoreError> {
        let room_id = room_id.to_owned();
        let user_id = user_id.to_owned();
        let generation = self.members_outdated.load(Ordering::SeqCst);
        self.store
            .read(move |tx| apply::member_asked(tx, &room_id, &user_id, generation))
            .await
    }

    /// Those whom the rows of joined rooms name with the latest message and
    /// the store has no member of.
    pub async fn unnamed_in_previews(&self) -> Result<Vec<(OwnedRoomId, OwnedUserId)>, StoreError> {
        let own_user = self.user_id.clone();
        self.store
            .read(move |tx| {
                let mut unnamed = Vec::new();
                let rooms = tx.rooms()?.into_iter();
                for room in rooms.filter(|room| room.membership == MembershipState::Join) {
                    for user_id in preview::senders_shown(tx, &room)? {
                        if user_id != own_user && tx.member(&room.room_id, &user_id)?.is_none() {
                            unnamed.push((room.room_id.clone(), user_id));
                        }
                    }
                }
                Ok(unnamed)
            })
            .await
    }

    /// The server took a change of the room's members that sync has yet to
    /// bring: the list stays outdated until it is fetched again.
    pub async fn mark_members_outdated(&self, room_id: &RoomId) -> Result<(), StoreError> {
        self.members_outdated.fetch_add(1, Ordering::SeqCst);
        let room_id = room_id.to_owned();
        self.store
            .write_replayable(move |tx| {
                if let Some(mut room) = tx.room(&room_id)? {
                    room.members_complete = false;
                    tx.put_room(&room)?;
                }
                Ok(())
            })
            .await
    }

    /// What storing a `/members` answer would change.
    pub async fn members_found(
        &self,
        room_id: &RoomId,
        asked: Arc<MembersAsked>,
        chunk: Arc<[Raw<RoomMemberEvent>]>,
    ) -> Result<AllMembers, StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| apply::members_found(tx, &room_id, &asked, &chunk))
            .await
    }

    /// Stores what `/members` said of `room_id`, all of whose members are
    /// known from here on, as far as sync didn't move on since `asked`.
    /// Sending goes by this as soon as it is committed, whatever becomes of
    /// the caller, so whatever that takes has to be done by now. Returns who
    /// reads differently now.
    pub async fn store_all_members(
        &self,
        room_id: &RoomId,
        asked: Arc<MembersAsked>,
        chunk: Arc<[Raw<RoomMemberEvent>]>,
    ) -> Result<BTreeSet<OwnedUserId>, StoreError> {
        self.store_members(room_id, asked, chunk, true).await
    }

    /// [`Self::store_all_members`] for some of the members, which leaves the
    /// rest as unknown as before.
    pub async fn store_some_members(
        &self,
        room_id: &RoomId,
        asked: Arc<MembersAsked>,
        chunk: Arc<[Raw<RoomMemberEvent>]>,
    ) -> Result<BTreeSet<OwnedUserId>, StoreError> {
        self.store_members(room_id, asked, chunk, false).await
    }

    async fn store_members(
        &self,
        room_id: &RoomId,
        asked: Arc<MembersAsked>,
        chunk: Arc<[Raw<RoomMemberEvent>]>,
        all: bool,
    ) -> Result<BTreeSet<OwnedUserId>, StoreError> {
        let stored_room = room_id.to_owned();
        let outdated = self.members_outdated.clone();
        let own_user = self.user_id.clone();
        let changed = self
            .store
            .write_replayable(move |tx| {
                let complete = all && outdated.load(Ordering::SeqCst) == asked.generation();
                apply::store_members(tx, &stored_room, &asked, &chunk, complete, &own_user)
            })
            .await?;
        pause::at("rooms.members.committed").await;
        self.refresh(BTreeSet::from([room_id.to_owned()])).await?;
        Ok(changed)
    }

    /// The setting of whether unknown message types show changed.
    pub async fn set_hide_unknown_msgtypes(&self, hidden: bool) -> Result<(), StoreError> {
        self.rules.set_hide_unknown_msgtypes(hidden);
        self.refresh_all().await
    }

    /// [`Self::refresh`] for every room.
    pub async fn refresh_all(&self) -> Result<(), StoreError> {
        let rooms = self
            .store
            .read(|tx| Ok(tx.rooms()?.into_iter().map(|room| room.room_id).collect()))
            .await?;
        self.refresh(rooms).await
    }

    async fn set_local_read_echo(
        &self,
        room_id: &RoomId,
        echo: Option<OwnedEventId>,
    ) -> Result<(), StoreError> {
        self.write_and_publish(room_id.to_owned(), {
            let room_id = room_id.to_owned();
            move |tx| {
                let Some(mut room) = tx.room(&room_id)? else {
                    return Ok(());
                };
                room.local_read_echo = echo;
                tx.put_room(&room)
            }
        })
        .await
    }

    /// The user read up to `event_id`: it counts at once, whenever the
    /// receipt gets to the server and back.
    pub async fn mark_read_locally(
        &self,
        room_id: &RoomId,
        event_id: OwnedEventId,
    ) -> Result<(), StoreError> {
        self.set_local_read_echo(room_id, Some(event_id)).await
    }

    /// The receipt did not reach the server after all: what counted before it
    /// counts again.
    pub async fn restore_local_read(
        &self,
        room_id: &RoomId,
        echo: Option<OwnedEventId>,
    ) -> Result<(), StoreError> {
        self.set_local_read_echo(room_id, echo).await
    }

    /// The server took a write of the room's account data: it shows now,
    /// without waiting for sync to bring it back.
    pub async fn accept_room_account_data(
        &self,
        room_id: &RoomId,
        event_type: RoomAccountDataEventType,
        raw: Raw<AnyRoomAccountDataEvent>,
    ) -> Result<(), StoreError> {
        self.accept_write(room_id, AcceptedWrite::Event { event_type, raw })
            .await
    }

    async fn accept_write(&self, room_id: &RoomId, write: AcceptedWrite) -> Result<(), StoreError> {
        self.accepted.note(room_id, write.clone());
        self.store_accepted(room_id, write).await
    }

    async fn store_accepted(
        &self,
        room_id: &RoomId,
        write: AcceptedWrite,
    ) -> Result<(), StoreError> {
        let write_room = room_id.to_owned();
        self.write_and_publish(room_id.to_owned(), move |tx| {
            write.store(tx, &write_room).map(|_| ())
        })
        .await
    }

    /// To be called before each request of the rooms connection, which is the
    /// first that is sure to know every write accepted so far.
    pub fn sync_request_leaves(&self) {
        self.accepted.forget_all();
    }

    /// The membership the row holds, for those who check before asking.
    pub async fn membership(
        &self,
        room_id: OwnedRoomId,
    ) -> Result<Option<MembershipState>, StoreError> {
        self.store
            .read(move |tx| Ok(tx.room(&room_id)?.map(|room| room.membership)))
            .await
    }

    /// Removes the room and all that is stored of it. Nothing but the user
    /// can take this back, hence the durable write.
    pub async fn forget_room(&self, room_id: OwnedRoomId) -> Result<(), StoreError> {
        let mut touched = BTreeSet::from([room_id.clone()]);
        let forgotten = touched.clone();
        let dependents = self
            .store
            .write_durable(move |tx| {
                tx.remove_room(&room_id)?;
                upgrades::dependents(tx, &forgotten)
            })
            .await?;
        touched.extend(dependents);
        self.publish(touched.into_iter().collect()).await
    }

    /// Every change of a room goes out through [`Self::publish`], so whatever
    /// leaves a preview to older history shows here, and no sync has to follow.
    pub fn subscribe_to_unsettled_previews(&self) -> watch::Receiver<u64> {
        self.previews_unsettled.subscribe()
    }

    /// Rooms whose preview takes a look at older history.
    pub async fn rooms_needing_backfill(&self) -> Result<Vec<OwnedRoomId>, StoreError> {
        self.store
            .read(|tx| tx.rooms_needing_preview_backfill())
            .await
    }

    /// The room's unread state.
    pub async fn unread_state(
        &self,
        room_id: OwnedRoomId,
    ) -> Result<Option<UnreadState>, StoreError> {
        self.store
            .read(move |tx| Ok(tx.room(&room_id)?.map(|room| UnreadState::of(&room))))
            .await
    }

    /// The messages behind the room's unread mentions, oldest first.
    pub async fn unread_mentions(
        &self,
        room_id: OwnedRoomId,
    ) -> Result<Vec<OwnedEventId>, StoreError> {
        let rules = self.rules.clone();
        let user_id = self.user_id.clone();
        self.store
            .read(move |tx| unread_mentions(tx, &room_id, rules.as_ref(), &user_id))
            .await
    }

    /// Runs `write` and refreshes the room in the same transaction.
    pub(crate) async fn write_and_publish<T: Send + 'static>(
        &self,
        room_id: OwnedRoomId,
        write: impl FnOnce(&mut ReplayableTx<'_>) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        self.write_and_refresh(Some(room_id), write).await
    }

    /// Runs `write` and refreshes every room in the same transaction.
    pub(crate) async fn write_and_publish_all<T: Send + 'static>(
        &self,
        write: impl FnOnce(&mut ReplayableTx<'_>) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        self.write_and_refresh(None, write).await
    }

    /// Refreshes `room_id`, or every room for `None`.
    async fn write_and_refresh<T: Send + 'static>(
        &self,
        room_id: Option<OwnedRoomId>,
        write: impl FnOnce(&mut ReplayableTx<'_>) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        let user_id = self.user_id.clone();
        let rules = self.rules.clone();
        let (written, touched) = self
            .store
            .write_replayable(move |tx| {
                let written = write(tx)?;
                let account = AccountView::read(tx, &user_id)?;
                let rooms = match room_id {
                    Some(room_id) => vec![room_id],
                    None => tx.rooms()?.into_iter().map(|room| room.room_id).collect(),
                };
                let work = rooms
                    .into_iter()
                    .map(|room_id| (room_id, RowWork::everything()))
                    .collect();
                let touched =
                    row::refresh_rooms(tx, work, BTreeSet::new(), rules.as_ref(), &account)?;
                Ok((written, touched))
            })
            .await?;
        self.publish(touched.into_iter().collect()).await?;
        Ok(written)
    }

    pub(crate) async fn publish_left(
        &self,
        rooms: BTreeSet<OwnedRoomId>,
    ) -> Result<(), StoreError> {
        if rooms.is_empty() {
            return Ok(());
        }
        self.publish(rooms.into_iter().collect()).await
    }

    fn lock_rows(&self) -> std::sync::MutexGuard<'_, Rows> {
        self.rows.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn publish_all(&self) -> Result<(), StoreError> {
        let rooms = self
            .store
            .read(|tx| Ok(tx.rooms()?.into_iter().map(|room| room.room_id).collect()))
            .await?;
        self.publish(rooms).await
    }

    /// Encodes the rooms again as committed by now, and makes a new revision
    /// of those that read differently.
    ///
    /// Reads finish in any order. The ticket is drawn before reading, so a read
    /// with a later ticket has seen every commit one with an earlier ticket
    /// was to show, and for a room both read only the later one counts. The
    /// change goes out with the rows still locked, so revisions go out in order.
    async fn publish(&self, mut rooms: Vec<OwnedRoomId>) -> Result<(), StoreError> {
        // Before reading: whatever the read finds of events a hold is for, the
        // hold is in here, as it was taken before they were stored.
        let (ticket, held) = {
            let mut rows = self.lock_rows();
            rows.last_ticket += 1;
            rooms.extend(std::mem::take(&mut rows.unsettled));
            let held: BTreeSet<_> = rows.held.keys().cloned().collect();
            (rows.last_ticket, held)
        };
        rooms.sort_unstable();
        rooms.dedup();
        let user_id = self.user_id.clone();
        let rules = self.rules.clone();
        #[cfg(test)]
        let pause = self
            .read_pause
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        let (encoded, preview_unsettled) = self
            .store
            .read(move |tx| {
                let preview_unsettled = any_preview_unsettled(tx, &rooms)?;
                let encoded = encode_rows(tx, rooms, &held, rules.as_ref(), &user_id);
                #[cfg(test)]
                if let Some(pause) = pause {
                    pause();
                }
                Ok((encoded?, preview_unsettled))
            })
            .await?;
        if preview_unsettled {
            self.previews_unsettled.send_modify(|count| *count += 1);
        }
        let mut rows = self.lock_rows();
        let mut change = RoomListChange {
            revision: 0,
            changed: Vec::new(),
            removed: Vec::new(),
        };
        for (room_id, row) in encoded {
            let newest = rows.newest_ticket.entry(room_id.clone()).or_default();
            if *newest > ticket {
                continue;
            }
            *newest = ticket;
            match row {
                Some((encoded, unread)) => {
                    let unchanged = rows
                        .by_room
                        .get(&room_id)
                        .is_some_and(|row| *row.encoded == *encoded);
                    if !unchanged {
                        rows.by_room.insert(
                            room_id.clone(),
                            Arc::new(RoomListRow {
                                room_id: room_id.clone(),
                                revision: next_revision(),
                                encoded: encoded.into(),
                                unread,
                            }),
                        );
                        change.changed.push(room_id);
                    }
                }
                None => {
                    if rows.by_room.remove(&room_id).is_some() {
                        change.removed.push(room_id);
                    }
                }
            }
        }
        if change.changed.is_empty() && change.removed.is_empty() {
            return Ok(());
        }
        change.revision = next_revision();
        rows.snapshot = RoomListSnapshot {
            revision: change.revision,
            rows: rows.by_room.values().cloned().collect(),
        };
        rows.log.push_back(change.clone());
        if rows.log.len() > CHANGE_BACKLOG {
            rows.log_floor = rows.log.pop_front().map(|dropped| dropped.revision);
        }
        let _ = self.changes.send(change);
        Ok(())
    }
}

fn brings_encrypted(room: &RoomBatch) -> bool {
    let timeline = room.room.iter().flat_map(|room| &room.timeline);
    timeline
        .filter_map(|event| event.get_field::<String>("type").ok().flatten())
        .any(|event_type| event_type == "m.room.encrypted")
}

fn note_awaited_key(summary: &mut RoomSummaryData) {
    let awaits_key = |message: &RoomMessageBriefData| {
        matches!(message.preview, MessagePreviewData::UnableToDecrypt)
    };
    if let Some(message) = &mut summary.last_message {
        message.awaits_key = awaits_key(message);
        if let Some(covered) = &mut message.covered {
            covered.awaits_key = awaits_key(covered);
        }
    }
}

type EncodedRows = Vec<(OwnedRoomId, Option<(Vec<u8>, AccountUnreadData)>)>;

fn any_preview_unsettled(tx: &ReadTx<'_>, rooms: &[OwnedRoomId]) -> Result<bool, StoreError> {
    for room_id in rooms {
        if tx
            .room(room_id)?
            .is_some_and(|room| room.preview_status == PreviewStatus::NeedsBackfill)
        {
            return Ok(true);
        }
    }
    Ok(false)
}

fn encode_rows(
    tx: &ReadTx<'_>,
    rooms: Vec<OwnedRoomId>,
    held: &BTreeSet<OwnedRoomId>,
    rules: &RoomRules,
    user_id: &ruma::UserId,
) -> Result<EncodedRows, StoreError> {
    let account = AccountView::read(tx, user_id)?;
    let mut encoded = Vec::with_capacity(rooms.len());
    for room_id in rooms {
        let row = match tx.room(&room_id)? {
            Some(room) => list::summary(tx, &room, rules, &account)?
                .map(|mut summary| {
                    if held.contains(&room_id) {
                        note_awaited_key(&mut summary);
                    }
                    row::encoded(&summary).map(|encoded| (encoded, list::unread_of(&summary)))
                })
                .transpose()?,
            None => None,
        };
        encoded.push((room_id, row));
    }
    Ok(encoded)
}

/// What [`RoomsModel::refresh`] does to the rows, without a write of its own.
#[derive(Clone)]
pub(crate) struct RowRefresh {
    user_id: OwnedUserId,
    rules: Arc<RoomRules>,
}

impl RowRefresh {
    /// Works `rooms` out again and tells which rows to publish.
    pub(crate) fn run(
        &self,
        tx: &mut ReplayableTx<'_>,
        rooms: BTreeSet<OwnedRoomId>,
    ) -> Result<BTreeSet<OwnedRoomId>, StoreError> {
        let account = AccountView::read(tx, &self.user_id)?;
        let work = rooms
            .into_iter()
            .map(|room_id| (room_id, RowWork::everything()))
            .collect();
        row::refresh_rooms(tx, work, BTreeSet::new(), self.rules.as_ref(), &account)
    }
}
