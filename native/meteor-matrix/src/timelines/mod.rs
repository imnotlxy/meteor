//! The account's open timelines. Sync writes a room's events to the store and
//! hands the outcome here: one task per account decrypts what is new and only
//! then lets the room's views see it, so that a message never flashes as
//! undecryptable on its way in. That same task follows keys arriving, here or
//! in another process, and decrypts exactly the events that waited for them.

mod date_jumps;
mod decrypt;
#[cfg(test)]
pub(crate) use decrypt::write_decrypted;
mod edit_history;
mod event_source;
mod focused;
mod global_search;
mod index_source;
#[cfg(test)]
mod live_tests;
mod local_search;
mod media_page;
mod pagination;
mod pinned;
mod read_markers;
mod room;
mod server_search;
mod target;
#[cfg(test)]
mod tests;
mod threads;
mod trust;
mod typing;
mod view;

use crate::accounts::{Account, AccountEvent, AccountTasks, GlobalSettings, TimelineHistoryGap};
use crate::crypto::{CryptoDriver, KeyRequest, Security};
use crate::notify::Arrivals;
use crate::ops::CallLog;
use crate::rooms::{ApplyOutcome, RoomsModel, RowHold, RowHolds, is_known_encrypted};
use crate::runtime::SyncControl;
use crate::search::{BackfillTurns, ForegroundWork, IndexInbox};
use crate::send::{SendQueue, SendUpdate};
use meteor_dto::{ErrorCode, HubError, HubResult};
use meteor_net::Net;
use meteor_rules::raw::StateKeyHead;
use meteor_store::{ReadTx, Store, StoreError};
use meteor_sync::{RoomBatch, SyncBatch};
use meteor_timeline::snapshot::SnapshotStore;
use ruma::{
    OwnedEventId, OwnedRoomId, OwnedUserId, RoomId,
    events::{room::member::MembershipState, typing::SyncTypingEvent},
    serde::Raw,
};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, VecDeque},
    sync::{Arc, Mutex, PoisonError, Weak},
};
use tokio::sync::{Mutex as AsyncMutex, mpsc};
use tokio_util::sync::CancellationToken;

use decrypt::LackingKeys;
pub(crate) use decrypt::decrypt_event;
pub use decrypt::run;
pub use focused::FocusedOpening;
pub(crate) use global_search::{
    AllRoomsSearchPage, AllRoomsSearchRequest, FoundInRoom, StoredPosition,
};
pub(crate) use local_search::{HitLoader, WindowSearch};
pub(crate) use room::RoomChange;
use room::RoomCore;
pub use server_search::{ServerSearchPage, ServerSearchRequest, ServerSearchVerdict};
pub use target::TimelineTarget;

/// Closed rooms whose main timeline is kept: it is reopened instantly, and
/// each one holds all the history it loaded.
pub(crate) const MAX_RETAINED_MAIN_TIMELINES: usize = 10;

/// Where a timeline's changes go.
#[derive(Clone)]
pub(crate) struct Sink {
    pub(crate) snapshots: Arc<SnapshotStore>,
    pub(crate) emit: Arc<dyn Fn(AccountEvent) + Send + Sync>,
    /// Threads the server has yet to say how far their count goes, or to
    /// confirm it.
    pub(crate) unbounded_threads: mpsc::UnboundedSender<(OwnedRoomId, OwnedEventId)>,
}

/// Tokens of a timeline that isn't a window of the stored chain, and the turn
/// to page it.
#[derive(Default)]
struct Paging {
    /// Where going back goes on.
    before: Option<String>,
    /// Where going forward goes on.
    after: Option<String>,
    reached_start: bool,
    reached_end: bool,
}

/// One paging of a timeline at a time, and an end to them all: closing the
/// timeline ends those under way as well as those waiting for their turn.
#[derive(Default)]
struct PagingTurn {
    paging: AsyncMutex<Paging>,
    closed: CancellationToken,
}

/// What one commit of the sync loop did.
#[derive(Debug, Default)]
pub(crate) struct Commit {
    rooms: BTreeMap<OwnedRoomId, RoomCommit>,
    /// Global account data arrived, such as new push rules.
    account_data: bool,
    /// Rooms the user is no longer in.
    left: Vec<OwnedRoomId>,
    /// Rooms the user came into with this commit, whose events are the
    /// history a room comes with and no news.
    entered: BTreeSet<OwnedRoomId>,
    /// Rooms that came up and have yet to show what the send queue holds.
    /// Read in turn with the queue's updates, so no row that went comes back.
    opened: Vec<OwnedRoomId>,
    /// Of the typing lists, stamped on arrival: a clear after that drops them.
    typing_epoch: u64,
    /// Told once all that was handed over before is dealt with; see
    /// [`Timelines::settled`].
    settled: Option<tokio::sync::oneshot::Sender<()>>,
    /// Tells a test that all commits before it were taken.
    #[cfg(test)]
    taken: Option<tokio::sync::oneshot::Sender<()>>,
}

#[derive(Debug, Default)]
struct RoomCommit {
    change: RoomChange,
    /// Of what is fresh, the events to decrypt first.
    encrypted: Vec<OwnedEventId>,
    /// Over the room's row until decrypting those is dealt with.
    hold: Option<RowHold>,
    typing: Option<Raw<SyncTypingEvent>>,
}

impl Commit {
    /// Sums up a stored response, so that the task after it reads no more of
    /// the response than this.
    pub(crate) fn of(batch: &SyncBatch, outcome: &mut ApplyOutcome, mut holds: RowHolds) -> Self {
        let left = outcome
            .membership_changes
            .iter()
            .filter(|(_, membership)| {
                !matches!(membership, MembershipState::Join | MembershipState::Invite)
            })
            .map(|(room_id, _)| room_id.clone())
            .collect();
        let entered = outcome.membership_changes.keys().cloned().collect();
        let mut commit = Self {
            rooms: BTreeMap::new(),
            account_data: !batch.account_data.is_empty(),
            left,
            entered,
            opened: Vec::new(),
            typing_epoch: 0,
            settled: None,
            #[cfg(test)]
            taken: None,
        };
        for (room_id, room) in &batch.rooms {
            let appended = outcome.appended.remove(room_id).unwrap_or_default();
            let mut change = RoomChange {
                fresh: appended.fresh,
                moved: appended.moved,
                redacted: appended.redacted,
                taken_back: appended.taken_back,
                gap_added: appended.gap_added,
                receipts: room.receipts.is_some(),
                facts: !room.account_data.is_empty(),
                members: outcome.changed_members.remove(room_id).unwrap_or_default(),
            };
            note_state_of(room, &mut change);
            commit.rooms.insert(
                room_id.clone(),
                RoomCommit {
                    change,
                    encrypted: appended.encrypted,
                    hold: holds.remove(room_id),
                    typing: room.typing.clone(),
                },
            );
        }
        commit
    }
}

fn note_state_of(batch: &RoomBatch, change: &mut RoomChange) {
    let Some(room) = &batch.room else {
        return;
    };
    change.facts |= room.required_state.iter().any(StateKeyHead::is_state)
        || room.timeline.iter().any(StateKeyHead::is_state);
}

#[cfg(test)]
pub(crate) use {
    index_source::{effect_of, message_state},
    room::timeline_event,
};

/// What is open of an account's rooms. See the module's introduction.
#[derive(Clone)]
pub struct Timelines {
    inner: Arc<Inner>,
}

struct Inner {
    own_user_id: OwnedUserId,
    store: Arc<Store>,
    rooms: Arc<RoomsModel>,
    crypto: CryptoDriver,
    security: Arc<Security>,
    net: Net,
    sync: Arc<SyncControl>,
    sink: Sink,
    tasks: AccountTasks,
    cancel: CancellationToken,
    cores: Mutex<HashMap<OwnedRoomId, Arc<Mutex<RoomCore>>>>,
    paging: Mutex<HashMap<String, Arc<PagingTurn>>>,
    retained: Mutex<Retention>,
    typing: Mutex<typing::TypingRegistry>,
    read: Mutex<read_markers::ReadRooms>,
    pins: Mutex<pinned::Pins>,
    thread_lists: Mutex<threads::ThreadLists>,
    settings: Arc<GlobalSettings>,
    send: Arc<SendQueue>,
    search_inbox: Arc<IndexInbox>,
    call_log: Arc<CallLog>,
    /// How many commands the user is waiting for are at work.
    backfill_turns: Arc<BackfillTurns>,
    #[cfg(test)]
    decrypt_attempts: std::sync::atomic::AtomicUsize,
    #[cfg(test)]
    decrypt_gate: tokio::sync::RwLock<()>,
    #[cfg(test)]
    keeping_pause: Mutex<Option<event_source::KeepingPause>>,
    commits: mpsc::UnboundedSender<Commit>,
    commit_receiver: Mutex<Option<mpsc::UnboundedReceiver<Commit>>>,
    /// Where what arrived is told of once it is readable or given up on.
    arrivals: Arrivals,
    caught_up: mpsc::UnboundedSender<LackingKeys>,
    caught_up_receiver: Mutex<Option<mpsc::UnboundedReceiver<LackingKeys>>>,
    /// How many commits have events waiting for the e2ee connection's next
    /// answer before they count as undecryptable.
    awaiting_catch_up: std::sync::atomic::AtomicUsize,
    unbounded_receiver: Mutex<Option<mpsc::UnboundedReceiver<(OwnedRoomId, OwnedEventId)>>>,
}

/// Which main timelines outlive their chat view.
#[derive(Default)]
struct Retention {
    /// Most recently opened first.
    recent: VecDeque<OwnedRoomId>,
    /// Opens minus closes per room. Commands run as tasks of their own, so a
    /// close can overtake its open: the balance then dips below zero until
    /// the open arrives.
    open_views: HashMap<OwnedRoomId, i64>,
}

impl Retention {
    fn open(&mut self, room_id: &RoomId) {
        *self.open_views.entry(room_id.to_owned()).or_default() += 1;
        self.open_views.retain(|_, views| *views != 0);
        self.recent.retain(|recent| recent != room_id);
        self.recent.push_front(room_id.to_owned());
    }

    fn is_shown(&self, room_id: &RoomId) -> bool {
        self.open_views.get(room_id).is_some_and(|views| *views > 0)
    }

    /// Returns the rooms whose timelines are to go.
    fn close(&mut self, room_id: &RoomId) -> Vec<OwnedRoomId> {
        *self.open_views.entry(room_id.to_owned()).or_default() -= 1;
        let (shown, mut hidden) = (
            |room: &OwnedRoomId, views: &HashMap<OwnedRoomId, i64>| {
                views.get(room).is_some_and(|views| *views > 0)
            },
            Vec::new(),
        );
        let mut kept = 0;
        let views = &self.open_views;
        self.recent.retain(|room| {
            if shown(room, views) {
                return true;
            }
            kept += 1;
            if kept > MAX_RETAINED_MAIN_TIMELINES {
                hidden.push(room.clone());
                return false;
            }
            true
        });
        self.open_views.retain(|_, views| *views != 0);
        hidden
    }

    fn forget(&mut self, room_id: &RoomId) {
        self.recent.retain(|recent| recent != room_id);
    }
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What of a session its timelines work with.
pub(crate) struct TimelineParts {
    pub(crate) own_user_id: OwnedUserId,
    pub(crate) store: Arc<Store>,
    pub(crate) rooms: Arc<RoomsModel>,
    pub(crate) crypto: CryptoDriver,
    pub(crate) security: Arc<Security>,
    pub(crate) net: Net,
    pub(crate) sync: Arc<SyncControl>,
    pub(crate) send: Arc<SendQueue>,
    pub(crate) search_inbox: Arc<IndexInbox>,
    pub(crate) call_log: Arc<CallLog>,
}

impl Timelines {
    pub(crate) fn new(account: &Arc<Account>, parts: TimelineParts) -> Self {
        let TimelineParts {
            own_user_id,
            store,
            rooms,
            crypto,
            security,
            net,
            sync,
            send,
            search_inbox,
            call_log,
        } = parts;
        let (commits, commit_receiver) = mpsc::unbounded_channel();
        let (caught_up, caught_up_receiver) = mpsc::unbounded_channel();
        let (unbounded_threads, unbounded_receiver) = mpsc::unbounded_channel();
        let weak: Weak<Account> = Arc::downgrade(account);
        let emit = move |event| {
            if let Some(account) = weak.upgrade() {
                account.emit(event);
            }
        };
        let timelines = Self {
            inner: Arc::new(Inner {
                own_user_id,
                store,
                rooms,
                crypto,
                security,
                net,
                sync,
                sink: Sink {
                    snapshots: account.timelines().clone(),
                    emit: Arc::new(emit),
                    unbounded_threads,
                },
                tasks: account.tasks().clone(),
                cancel: account.tasks().token().clone(),
                cores: Mutex::default(),
                paging: Mutex::default(),
                retained: Mutex::default(),
                typing: Mutex::default(),
                read: Mutex::default(),
                pins: Mutex::default(),
                thread_lists: Mutex::default(),
                settings: account.global_settings(),
                send,
                search_inbox,
                call_log,
                backfill_turns: account.backfill_turns(),
                #[cfg(test)]
                decrypt_attempts: Default::default(),
                #[cfg(test)]
                decrypt_gate: Default::default(),
                #[cfg(test)]
                keeping_pause: Mutex::default(),
                commits,
                commit_receiver: Mutex::new(Some(commit_receiver)),
                arrivals: Arrivals::default(),
                caught_up,
                caught_up_receiver: Mutex::new(Some(caught_up_receiver)),
                awaiting_catch_up: Default::default(),
                unbounded_receiver: Mutex::new(Some(unbounded_receiver)),
            }),
        };
        timelines
            .inner
            .security
            .show_keys_on_screen(Arc::new(decrypt::OpenTimelines(Arc::downgrade(
                &timelines.inner,
            ))));
        timelines
    }

    /// Marks a command the user waits for as at work until this is dropped:
    /// every account's backfill holds off until then.
    pub(crate) fn foreground_work(&self) -> ForegroundWork {
        self.inner.backfill_turns.foreground_work()
    }

    /// The events new to the rooms' timelines, for whoever tells of them.
    pub(crate) fn arrivals(&self) -> &Arrivals {
        &self.inner.arrivals
    }

    /// Hands over what a commit did. Never waits: sync goes on meanwhile.
    pub(crate) fn committed(&self, mut commit: Commit) {
        commit.typing_epoch = lock(&self.inner.typing).epoch();
        let _ = self.inner.commits.send(commit);
    }

    /// Returns once the commits handed over so far are dealt with: their
    /// events went through decryption, those that lacked a key had the one
    /// more answer of the e2ee connection they wait for, and whatever the
    /// keys in the crypto store open by then is stored readable with the
    /// room list worded from it. Keys that have yet to reach this device are
    /// not waited for. Returns as well when the account ends.
    pub(crate) async fn settled(&self) {
        let (settled, all_settled) = tokio::sync::oneshot::channel();
        self.committed(Commit {
            settled: Some(settled),
            ..Commit::default()
        });
        // Dropped unanswered only as the account ends.
        let _ = all_settled.await;
    }

    fn core_of(&self, room_id: &RoomId) -> Arc<Mutex<RoomCore>> {
        lock(&self.inner.cores)
            .entry(room_id.to_owned())
            .or_insert_with(|| {
                Arc::new(Mutex::new(RoomCore::new(
                    room_id.to_owned(),
                    self.inner.own_user_id.clone(),
                )))
            })
            .clone()
    }

    fn existing_core(&self, room_id: &RoomId) -> Option<Arc<Mutex<RoomCore>>> {
        lock(&self.inner.cores).get(room_id).cloned()
    }

    fn paging_of(&self, key: &str) -> Arc<PagingTurn> {
        lock(&self.inner.paging)
            .entry(key.to_owned())
            .or_insert_with(|| {
                Arc::new(PagingTurn {
                    paging: AsyncMutex::default(),
                    closed: self.inner.cancel.child_token(),
                })
            })
            .clone()
    }

    /// Waits for the timeline's turn and pages it, unless it closes first.
    async fn with_paging<T>(
        &self,
        key: &str,
        page: impl AsyncFnOnce(&mut Paging) -> HubResult<T>,
    ) -> HubResult<T> {
        let turn = self.paging_of(key);
        let paged = async {
            let mut paging = turn.paging.lock().await;
            page(&mut paging).await
        };
        tokio::select! {
            biased;
            () = turn.closed.cancelled() => Err(self.closed_error()),
            paged = paged => paged,
        }
    }

    fn closed_error(&self) -> HubError {
        if self.inner.cancel.is_cancelled() {
            return HubError::new(ErrorCode::SessionEnded, "Not logged in");
        }
        HubError::not_found("The timeline was closed before it was ready")
    }

    /// Runs `work` on the room as one moment of the store.
    async fn with_core<T: Send + 'static>(
        &self,
        room_id: &RoomId,
        work: impl FnOnce(&mut RoomCore, &ReadTx<'_>, &Sink) -> Result<T, StoreError> + Send + 'static,
    ) -> HubResult<T> {
        let core = self.core_of(room_id);
        self.run_on(core, work)
            .await
            .map_err(pagination::store_error)
    }

    async fn run_on<T: Send + 'static>(
        &self,
        core: Arc<Mutex<RoomCore>>,
        work: impl FnOnce(&mut RoomCore, &ReadTx<'_>, &Sink) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        let sink = self.inner.sink.clone();
        let hide_unknown = self.inner.rooms.hides_unknown_msgtypes();
        self.inner
            .store
            .read(move |tx| {
                let mut core = lock(&core);
                core.read_facts_if_new(tx, hide_unknown)?;
                work(&mut core, tx, &sink)
            })
            .await
    }

    /// What shows of each room follows the room rules, in turn with the
    /// commits so that no timeline sees the two out of order.
    pub(crate) fn rules_changed(&self) {
        self.committed(Commit {
            account_data: true,
            ..Commit::default()
        });
    }

    /// Members stored apart from sync, such as those `/members` brought,
    /// show under their messages, in turn with the commits.
    pub(crate) fn members_changed(&self, room_id: &RoomId, members: BTreeSet<OwnedUserId>) {
        if members.is_empty() {
            return;
        }
        let change = RoomChange {
            members,
            ..RoomChange::default()
        };
        let room = RoomCommit {
            change,
            ..RoomCommit::default()
        };
        self.committed(Commit {
            rooms: BTreeMap::from([(room_id.to_owned(), room)]),
            ..Commit::default()
        });
    }

    /// Opens the live timeline of a room or thread and publishes what the
    /// store holds of it. Waits for nothing else.
    pub async fn open(&self, target: &TimelineTarget) -> HubResult<()> {
        let _foreground = self.foreground_work();
        let live = target.clone();
        if live.is_live_main() {
            lock(&self.inner.retained).open(&target.room_id);
        }
        self.inner.sync.open_room(&target.room_id);
        if let Some(root) = &target.thread_root {
            self.fetch_event_if_missing(&target.room_id, root).await;
        }
        let lacking = self
            .with_core(&target.room_id, move |core, tx, sink| {
                core.open_live(tx, live, sink)
            })
            .await?;
        self.committed(Commit {
            opened: vec![target.room_id.clone()],
            ..Commit::default()
        });
        if target.is_live_main() {
            self.load_pins(&target.room_id);
            self.follow_identities_while_shown(&target.room_id).await?;
        }
        self.inner
            .security
            .request_room_keys(&target.room_id, &lacking, KeyRequest::RoomOpened);
        Ok(())
    }

    /// Lets go of a timeline. A room's main timeline stays while it is among
    /// the rooms opened last, for reopening at once.
    pub async fn close(&self, target: &TimelineTarget) {
        if target.is_live_main() {
            let gone = lock(&self.inner.retained).close(&target.room_id);
            for room_id in gone {
                self.drop_view(&TimelineTarget::room(&room_id));
            }
            if !lock(&self.inner.retained).is_shown(&target.room_id) {
                self.inner
                    .security
                    .follow_identities_while_shown(&target.room_id, false);
            }
        } else {
            self.drop_view(target);
        }
    }

    /// Per chat view rather than per timeline: a retained main timeline
    /// outlives its view.
    async fn follow_identities_while_shown(&self, room_id: &RoomId) -> HubResult<()> {
        let owned = room_id.to_owned();
        let encrypted = self
            .inner
            .store
            .read(move |tx| is_known_encrypted(tx, &owned))
            .await
            .map_err(pagination::store_error)?;
        if encrypted && lock(&self.inner.retained).is_shown(room_id) {
            self.inner
                .security
                .follow_identities_while_shown(room_id, true);
        }
        Ok(())
    }

    fn drop_view(&self, target: &TimelineTarget) {
        self.drop_view_of(&target.room_id, &target.key());
    }

    fn drop_view_of(&self, room_id: &RoomId, key: &str) {
        if let Some(turn) = lock(&self.inner.paging).remove(key) {
            turn.closed.cancel();
        }
        let Some(core) = self.existing_core(room_id) else {
            return;
        };
        let mut core = lock(&core);
        core.views.remove(key);
        self.inner.sink.snapshots.remove(key);
        if core.views.is_empty() {
            lock(&self.inner.cores).remove(room_id);
            self.forget_pins(room_id);
        }
    }

    /// Takes down every timeline of a room the user left: what they walked
    /// away from isn't kept for a return, unlike a room they only closed.
    pub fn forget_room(&self, room_id: &RoomId) {
        lock(&self.inner.retained).forget(room_id);
        let keys: Vec<String> = self
            .existing_core(room_id)
            .map_or_else(Vec::new, |core| lock(&core).views.keys().cloned().collect());
        for key in keys {
            self.drop_view_of(room_id, &key);
        }
        self.forget_left(room_id);
    }

    fn forget_left(&self, room_id: &RoomId) {
        self.clear_typing_of(room_id);
        self.forget_read_progress(room_id);
        self.forget_thread_list(room_id);
    }

    fn note_gap(&self, target: &TimelineTarget, filled: bool) {
        (self.inner.sink.emit)(AccountEvent::TimelineHistoryGap(TimelineHistoryGap {
            timeline_key: target.key(),
            filled,
            reached_start: false,
        }));
    }

    /// Shows what the send queue holds of a room now.
    async fn show_queued(&self, room_id: &RoomId) -> HubResult<()> {
        let echoes = self
            .inner
            .send
            .local_echoes(room_id)
            .await
            .map_err(pagination::store_error)?;
        let paused = self.inner.send.is_paused(room_id);
        self.with_core(room_id, move |core, tx, sink| {
            core.show_queued(tx, echoes, paused, sink)
        })
        .await
    }

    /// Rooms nobody looks at read the queue once they open.
    pub(super) async fn take_send_update(&self, update: SendUpdate) {
        let room_id = match &update {
            SendUpdate::Echo(echo) => echo.room_id.clone(),
            SendUpdate::Sent { room_id, .. }
            | SendUpdate::Gone { room_id, .. }
            | SendUpdate::Paused { room_id, .. } => room_id.clone(),
        };
        let Some(core) = self.existing_core(&room_id) else {
            return;
        };
        let shown = self
            .run_on(core, move |core, tx, sink| {
                core.take_send_update(tx, update, sink)
            })
            .await;
        if let Err(error) = shown {
            eprintln!("meteor: updating a timeline failed: {error}");
        }
    }

    /// Some updates went by unseen.
    pub(super) async fn send_updates_lost(&self) {
        let rooms: Vec<_> = lock(&self.inner.cores).keys().cloned().collect();
        for room_id in rooms {
            if let Err(error) = self.show_queued(&room_id).await {
                eprintln!("meteor: updating a timeline failed: {}", error.message);
            }
        }
    }

    /// Whether the room has an attempt at decrypting running, which ends in
    /// the messages reading differently or in them staying as they are.
    pub fn is_decrypting(&self, room_id: &RoomId) -> bool {
        self.inner.security.is_fetching_room_keys(room_id)
    }
}
