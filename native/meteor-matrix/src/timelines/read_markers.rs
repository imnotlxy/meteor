//! Where the user stopped reading a room: its `m.fully_read` marker and read
//! receipt, which follow what the user has seen and never move back.
//!
//! Each room's progress is kept here, so that what failed to reach the server
//! is sent again as sync goes on, and so that a marker is only moved to an
//! event known to come after the one it names. Events are ordered by the open
//! timelines and by the stored chain.

use super::{Timelines, lock, pagination::store_error, room::RoomCore};
use crate::rooms::{MarkWrite, UnreadMarkWrites, UnreadState, event_log, mark_requests, state};
use meteor_dto::{HubError, HubResult};
use meteor_net::{NetError, SendOptions};
use meteor_store::{ReadTx, StoreError, StoredEvent};
use ruma::{
    EventId, OwnedEventId, RoomId, UserId,
    api::{
        Direction,
        client::{
            config::set_room_account_data, context::get_context, message::get_message_events,
            receipt::create_receipt::v3 as create_receipt,
        },
    },
    events::{
        AnyRoomAccountDataEvent, AnyTimelineEvent,
        marked_unread::{MarkedUnreadEventContent, UnstableMarkedUnreadEventContent},
        receipt::{ReceiptThread, ReceiptType},
    },
    serde::Raw,
};
use serde_json::json;
use std::{
    cmp::Ordering,
    collections::{BTreeSet, HashMap},
    sync::Arc,
};
use tokio::sync::Mutex as AsyncMutex;

/// Events loaded after an in-thread event to find the first one the room's
/// main view shows.
const MAIN_VIEW_CONTEXT_EVENTS: u32 = 20;

/// As many events as one read of the chain looks at, walking back from an
/// event for one a receipt may name.
const CHAIN_WALK_BATCH: u32 = 64;

/// The rooms' read progress, and which of them still have some to send.
#[derive(Default)]
pub(super) struct ReadRooms {
    progress: HashMap<ruma::OwnedRoomId, Arc<AsyncMutex<ReadProgress>>>,
    mark_writes: HashMap<ruma::OwnedRoomId, Arc<UnreadMarkWrites>>,
    failed: BTreeSet<ruma::OwnedRoomId>,
    resending: bool,
}

/// How far the user has read the room, per marker: what to send next, and
/// whether it has been sent.
#[derive(Debug, Default)]
pub(super) struct ReadProgress {
    fully_read: MarkerProgress,
    read: MarkerProgress,
    /// Seen as the room's newest message, so the whole room counts as read
    /// once its receipt is sent, unless a newer one arrived by then.
    settles_room_at: Option<OwnedEventId>,
}

impl ReadProgress {
    fn is_pending(&self) -> bool {
        self.fully_read.pending().is_some()
            || self.read.pending().is_some()
            || self.settles_room_at.is_some()
    }

    /// Aims the markers at what `sight` saw, where it is past what they name
    /// now.
    fn advance(&mut self, seen: &EventId, sight: &Sight) {
        // A marker no open timeline can place may name a newer event, seen
        // in a timeline that is closed by now: it stays.
        let moves_fully_read = sight.fully_read == Placement::Behind
            || (sight.fully_read == Placement::Unknown && sight.is_newest);
        if moves_fully_read {
            self.fully_read.aim_at(seen);
        }
        // The receipt follows the read marker where it cannot be placed: one
        // left on an old event that is no longer loaded would never move on.
        let moves_read = sight.read == Placement::Behind
            || (sight.read == Placement::Unknown && (sight.is_newest || moves_fully_read));
        if moves_read {
            self.read.aim_at(seen);
        }
        if sight.is_newest && (moves_read || sight.read == Placement::AtOrAhead) {
            self.settles_room_at = Some(seen.to_owned());
        }
    }
}

#[derive(Debug, Default)]
struct MarkerProgress {
    target: Option<OwnedEventId>,
    sent: bool,
}

impl MarkerProgress {
    fn aim_at(&mut self, event_id: &EventId) {
        if self.target.as_deref() != Some(event_id) {
            self.target = Some(event_id.to_owned());
            self.sent = false;
        }
    }

    fn pending(&self) -> Option<&OwnedEventId> {
        self.target.as_ref().filter(|_| !self.sent)
    }
}

/// How a marker relates to the event the user has seen.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Placement {
    /// It names an event before it, or none.
    Behind,
    /// It names that event or one after it.
    AtOrAhead,
    /// It names an event nothing holds alongside the seen one.
    Unknown,
}

/// What the store and the open timelines say about an event the user saw.
struct Sight {
    /// The newest message is past anything the markers could name, wherever
    /// the user read before.
    is_newest: bool,
    fully_read: Placement,
    read: Placement,
}

/// The order of the room's events, as far as anything knows it.
struct EventOrder<'a> {
    tx: &'a ReadTx<'a>,
    room_id: &'a RoomId,
    core: Option<&'a RoomCore>,
    /// Each chunk's place in the chain.
    chain: HashMap<i64, usize>,
}

impl<'a> EventOrder<'a> {
    fn of(
        tx: &'a ReadTx<'a>,
        room_id: &'a RoomId,
        core: Option<&'a RoomCore>,
    ) -> Result<Self, StoreError> {
        Ok(Self {
            tx,
            room_id,
            core,
            chain: chain_places(tx, room_id)?,
        })
    }

    /// `None` when nothing holds both.
    fn compare(&self, a: &EventId, b: &EventId) -> Result<Option<Ordering>, StoreError> {
        if let Some(ordering) = self.compare_held(a, b)? {
            return Ok(Some(ordering));
        }
        // An in-thread event comes before the first event after it outside
        // threads, even though no timeline of the main view holds it.
        let Some((anchor, successor)) = self
            .core
            .and_then(|core| core.thread_anchor_successor.as_ref())
        else {
            return Ok(None);
        };
        let at_or_after_successor = |event_id: &EventId| -> Result<bool, StoreError> {
            Ok(self
                .compare_held(event_id, successor)?
                .is_some_and(Ordering::is_ge))
        };
        Ok(if b == anchor && at_or_after_successor(a)? {
            Some(Ordering::Greater)
        } else if a == anchor && at_or_after_successor(b)? {
            Some(Ordering::Less)
        } else {
            None
        })
    }

    fn compare_held(&self, a: &EventId, b: &EventId) -> Result<Option<Ordering>, StoreError> {
        if a == b {
            return Ok(Some(Ordering::Equal));
        }
        if let Some(ordering) = self.core.and_then(|core| {
            core.views
                .values()
                .find_map(|entry| entry.view.compare(a, b))
        }) {
            return Ok(Some(ordering));
        }
        let place = |event_id: &EventId| -> Result<_, StoreError> {
            Ok(self
                .tx
                .event_position(self.room_id, event_id)?
                .and_then(|at| Some((*self.chain.get(&at.chunk_id)?, at.position))))
        };
        Ok(match (place(a)?, place(b)?) {
            (Some(a), Some(b)) => Some(a.cmp(&b)),
            _ => None,
        })
    }

    fn placement(
        &self,
        seen: &EventId,
        markers: &[Option<&EventId>],
    ) -> Result<Placement, StoreError> {
        let mut placement = Placement::Behind;
        for marker in markers.iter().flatten() {
            match self.compare(seen, marker)? {
                Some(Ordering::Greater) => {}
                Some(_) => return Ok(Placement::AtOrAhead),
                None => placement = Placement::Unknown,
            }
        }
        Ok(placement)
    }
}

/// Oldest chunk first.
fn chain_places(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<HashMap<i64, usize>, StoreError> {
    let chunks: HashMap<i64, Option<i64>> = tx
        .chunks(room_id)?
        .into_iter()
        .map(|chunk| (chunk.chunk_id, chunk.prev))
        .collect();
    let mut places = HashMap::with_capacity(chunks.len());
    let mut place = chunks.len();
    let mut chunk_id = tx.last_chunk_id(room_id)?;
    while let Some(id) = chunk_id {
        if places.contains_key(&id) {
            break;
        }
        place = place.saturating_sub(1);
        places.insert(id, place);
        chunk_id = chunks.get(&id).copied().flatten();
    }
    Ok(places)
}

/// The newest stored events, newest first, starting before the event at
/// `from` or at the end of the chain.
fn walk_back(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    from: Option<&EventId>,
    mut stops_at: impl FnMut(&StoredEvent) -> Result<bool, StoreError>,
) -> Result<Option<OwnedEventId>, StoreError> {
    let (mut chunk, mut before) = match from {
        Some(event_id) => match tx.event_position(room_id, event_id)? {
            Some(at) => (tx.chunk(room_id, at.chunk_id)?, Some(at.position)),
            None => return Ok(None),
        },
        None => (tx.last_chunk(room_id)?, None),
    };
    while let Some(row) = chunk {
        loop {
            let page =
                tx.chunk_events_newest_first(room_id, row.chunk_id, before, CHAIN_WALK_BATCH)?;
            let Some((oldest_position, _)) = page.last() else {
                break;
            };
            before = Some(*oldest_position);
            for (_, event) in &page {
                if stops_at(event)? {
                    return Ok(Some(event.event_id.clone()));
                }
            }
        }
        before = None;
        chunk = match row.prev {
            Some(prev) => tx.chunk(room_id, prev)?,
            None => None,
        };
    }
    Ok(None)
}

/// Whether the room's main view counts `event`: not when it sits in a thread,
/// nor when it only adds to an event in one.
fn is_of_main_view(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    event: &StoredEvent,
) -> Result<bool, StoreError> {
    if event.thread_root.is_some() {
        return Ok(false);
    }
    let Some(target) = &event.relates_to else {
        return Ok(true);
    };
    Ok(tx
        .event(room_id, target)?
        .is_none_or(|target| target.thread_root.is_none()))
}

/// The latest event of the room's main view, shown or not.
/// Which event a read receipt for `event_id` names, if one goes out at all: a
/// receipt doesn't point at the user's own events, so the latest one before
/// it does.
fn read_receipt_target(
    tx: &ReadTx<'_>,
    own_user_id: &UserId,
    room_id: &RoomId,
    event_id: &EventId,
) -> Result<Option<OwnedEventId>, StoreError> {
    let is_own = tx
        .event(room_id, event_id)?
        .is_some_and(|event| event.sender == own_user_id);
    if !is_own {
        return Ok(Some(event_id.to_owned()));
    }
    walk_back(tx, room_id, Some(event_id), |event| {
        Ok(event.sender != own_user_id && is_of_main_view(tx, room_id, event)?)
    })
}

/// The events the user's public and private read receipts name: either can
/// be the newer one, as the user may have flipped "Send read receipts".
fn own_read_receipts(
    tx: &ReadTx<'_>,
    own_user_id: &UserId,
    room_id: &RoomId,
) -> Result<[Option<OwnedEventId>; 2], StoreError> {
    let own_receipt = |receipt_type: ReceiptType| -> Result<_, StoreError> {
        Ok(tx
            .receipt(room_id, &ReceiptThread::Main, &receipt_type, own_user_id)?
            .map(|row| row.event_id))
    };
    Ok([
        own_receipt(ReceiptType::Read)?,
        own_receipt(ReceiptType::ReadPrivate)?,
    ])
}

/// Where the room's main view shows an event.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum MainViewFocus {
    /// The event is not in a thread, so the main view can be focused on it.
    Itself,
    /// The event is an in-thread reply; this is the first event after it
    /// outside any thread.
    After(OwnedEventId),
    /// The event is an in-thread reply that nothing outside threads follows.
    Nothing,
}

fn is_in_thread(raw: &Raw<AnyTimelineEvent>) -> bool {
    let room_id = raw.get_field::<ruma::OwnedRoomId>("room_id").ok().flatten();
    room_id
        .and_then(|room_id| event_log::stored_event(&room_id, raw.cast_ref_unchecked()))
        .is_some_and(|event| event.thread_root.is_some())
}

fn first_outside_threads(events: &[Raw<AnyTimelineEvent>]) -> Option<OwnedEventId> {
    events
        .iter()
        .filter(|raw| !is_in_thread(raw))
        .find_map(|raw| raw.get_field::<OwnedEventId>("event_id").ok().flatten())
}

impl Timelines {
    fn progress_of(&self, room_id: &RoomId) -> Arc<AsyncMutex<ReadProgress>> {
        lock(&self.inner.read)
            .progress
            .entry(room_id.to_owned())
            .or_default()
            .clone()
    }

    fn receipt_type(&self) -> ReceiptType {
        if self.inner.settings.send_read_receipts() {
            ReceiptType::Read
        } else {
            ReceiptType::ReadPrivate
        }
    }

    /// Moves the read marker and the read receipt up to `seen`, the newest
    /// message the user has seen, unless they already name it or a later
    /// event. Once that is the room's newest message (`reached_latest`) and
    /// still is when its receipt has been sent, the whole room counts as read.
    /// What fails is sent again as sync goes on.
    pub async fn mark_read_up_to(
        &self,
        room_id: &RoomId,
        seen: OwnedEventId,
        reached_latest: bool,
    ) -> HubResult<()> {
        let progress = self.progress_of(room_id);
        // Held while sending, so that progress is sent in the order it was
        // made.
        let mut progress = progress.lock().await;
        let sight = self
            .sight(room_id, &seen, &progress, reached_latest)
            .await?;
        progress.advance(&seen, &sight);
        self.send_and_remember(room_id, &mut progress, SendOptions::default())
            .await
    }

    async fn sight(
        &self,
        room_id: &RoomId,
        seen: &EventId,
        progress: &ReadProgress,
        reached_latest: bool,
    ) -> HubResult<Sight> {
        let core = self.existing_core(room_id);
        let own_user_id = self.inner.own_user_id.clone();
        let room_id = room_id.to_owned();
        let seen = seen.to_owned();
        let fully_read_target = progress.fully_read.target.clone();
        let read_target = progress.read.target.clone();
        self.inner
            .store
            .read(move |tx| {
                let core = core.as_ref().map(|core| lock(core));
                let order = EventOrder::of(tx, &room_id, core.as_deref())?;
                let server_fully_read = state::fully_read(tx, &room_id)?;
                let fully_read = order.placement(
                    &seen,
                    &[server_fully_read.as_deref(), fully_read_target.as_deref()],
                )?;
                let [server_read, server_read_private] =
                    own_read_receipts(tx, &own_user_id, &room_id)?;
                let read = order.placement(
                    &seen,
                    &[
                        server_read.as_deref(),
                        server_read_private.as_deref(),
                        read_target.as_deref(),
                    ],
                )?;
                let is_newest = reached_latest
                    && core
                        .as_deref()
                        .is_some_and(|core| core.is_newest_message(&seen));
                Ok(Sight {
                    is_newest,
                    fully_read,
                    read,
                })
            })
            .await
            .map_err(store_error)
    }

    async fn send_and_remember(
        &self,
        room_id: &RoomId,
        progress: &mut ReadProgress,
        options: SendOptions,
    ) -> HubResult<()> {
        let result = self.send_pending(room_id, progress, options).await;
        let mut read = lock(&self.inner.read);
        match &result {
            Err(failure) if !failure.is_transient() => {
                *progress = ReadProgress::default();
                read.failed.remove(room_id);
            }
            _ if progress.is_pending() => {
                read.failed.insert(room_id.to_owned());
            }
            _ => {
                read.failed.remove(room_id);
            }
        }
        result.map_err(|failure| failure.error)
    }

    /// Sends what `progress` has not sent yet, one request after the other,
    /// so that they reach the server in the order they were made.
    async fn send_pending(
        &self,
        room_id: &RoomId,
        progress: &mut ReadProgress,
        options: SendOptions,
    ) -> Result<(), ReadFailure> {
        let mut result = Ok(());
        if let Some(target) = progress.fully_read.pending().cloned() {
            match self
                .send_receipt(
                    room_id,
                    create_receipt::ReceiptType::FullyRead,
                    ReceiptThread::Unthreaded,
                    target,
                    options,
                )
                .await
            {
                Ok(()) => progress.fully_read.sent = true,
                Err(error) => {
                    result = Err(ReadFailure::of(&error, "Failed to move the read marker"))
                }
            }
        }
        if let Some(target) = progress.read.pending().cloned() {
            match self.send_read_receipt(room_id, target, options).await {
                Ok(()) => progress.read.sent = true,
                Err(failure) => result = result.and(Err(failure)),
            }
        }
        if progress.read.pending().is_none()
            && let Some(seen) = progress.settles_room_at.clone()
        {
            // A message that arrived meanwhile is still unread.
            if self.is_newest_message(room_id, &seen) {
                match self.settle_room_read(room_id, Some(seen), options).await {
                    Ok(()) => progress.settles_room_at = None,
                    Err(failure) => result = result.and(Err(failure)),
                }
            } else {
                progress.settles_room_at = None;
            }
        }
        result
    }

    fn is_newest_message(&self, room_id: &RoomId, seen: &EventId) -> bool {
        self.existing_core(room_id)
            .is_some_and(|core| lock(&core).is_newest_message(seen))
    }

    /// Sends a receipt for `event_id` unless that would not move the
    /// server's forward.
    async fn send_read_receipt(
        &self,
        room_id: &RoomId,
        event_id: OwnedEventId,
        options: SendOptions,
    ) -> Result<(), ReadFailure> {
        let core = self.existing_core(room_id);
        let own_user_id = self.inner.own_user_id.clone();
        let wanted = room_id.to_owned();
        let target = self
            .inner
            .store
            .read(move |tx| {
                let Some(target) = read_receipt_target(tx, &own_user_id, &wanted, &event_id)?
                else {
                    return Ok(None);
                };
                let core = core.as_ref().map(|core| lock(core));
                let order = EventOrder::of(tx, &wanted, core.as_deref())?;
                for previous in own_read_receipts(tx, &own_user_id, &wanted)?
                    .iter()
                    .flatten()
                {
                    if order
                        .compare(&target, previous)?
                        .is_some_and(Ordering::is_le)
                    {
                        return Ok(None);
                    }
                }
                Ok(Some(target))
            })
            .await
            .map_err(ReadFailure::store)?;
        let Some(target) = target else {
            return Ok(());
        };
        let receipt_type = match self.receipt_type() {
            ReceiptType::Read => create_receipt::ReceiptType::Read,
            _ => create_receipt::ReceiptType::ReadPrivate,
        };
        self.send_receipt(room_id, receipt_type, ReceiptThread::Main, target, options)
            .await
            .map_err(|error| ReadFailure::of(&error, "Failed to send read receipt"))
    }

    async fn send_receipt(
        &self,
        room_id: &RoomId,
        receipt_type: create_receipt::ReceiptType,
        thread: ReceiptThread,
        event_id: OwnedEventId,
        options: SendOptions,
    ) -> Result<(), NetError> {
        let mut request = create_receipt::Request::new(room_id.to_owned(), receipt_type, event_id);
        request.thread = thread;
        self.inner.net.send_with(request, options).await.map(|_| ())
    }

    /// Lets the room count as read up to `read_event_id`, whose read receipt
    /// the server has just accepted, until sync echoes that receipt back.
    async fn settle_room_read(
        &self,
        room_id: &RoomId,
        read_event_id: Option<OwnedEventId>,
        options: SendOptions,
    ) -> Result<(), ReadFailure> {
        // Receipts of the main timeline target the main thread, which doesn't
        // count as reading the room, so the flag would stay set.
        self.write_unread_mark(room_id, false, options).await?;
        if let Some(event_id) = read_event_id {
            self.inner
                .rooms
                .mark_read_locally(room_id, event_id)
                .await
                .map_err(ReadFailure::store)?;
        }
        self.read_echo_moved(room_id)
            .await
            .map_err(ReadFailure::store)
    }

    /// The room counts as read up to somewhere else now, which the read
    /// marker of its open timelines goes by.
    pub async fn read_echo_moved(&self, room_id: &RoomId) -> Result<(), StoreError> {
        match self.existing_core(room_id) {
            Some(core) => {
                self.run_on(core, |core, tx, sink| core.refresh_read_marker(tx, sink))
                    .await
            }
            None => Ok(()),
        }
    }

    /// Sets or clears the room's unread mark. What marks a room and what
    /// reads it go through here, see [`UnreadMarkWrites`].
    pub async fn set_unread_mark(&self, room_id: &RoomId, unread: bool) -> HubResult<()> {
        self.write_unread_mark(room_id, unread, SendOptions::default())
            .await
            .map_err(|failure| failure.error)
    }

    async fn write_unread_mark(
        &self,
        room_id: &RoomId,
        unread: bool,
        options: SendOptions,
    ) -> Result<(), ReadFailure> {
        let writes = lock(&self.inner.read)
            .mark_writes
            .entry(room_id.to_owned())
            .or_default()
            .clone();
        writes
            .run(unread, |write| self.write_mark(room_id, write, options))
            .await
    }

    async fn write_mark(
        &self,
        room_id: &RoomId,
        write: MarkWrite,
        options: SendOptions,
    ) -> Result<(), ReadFailure> {
        let stored = self
            .inner
            .rooms
            .stored_mark(room_id.to_owned())
            .await
            .map_err(ReadFailure::store)?;
        let requests = mark_requests(write, stored.marked, stored.unstable_marked);
        if let Some(unread) = requests.stable {
            self.put_mark(room_id, MarkedUnreadEventContent::new(unread), options)
                .await?;
        }
        if let Some(unread) = requests.unstable {
            self.put_mark(
                room_id,
                UnstableMarkedUnreadEventContent::from(MarkedUnreadEventContent::new(unread)),
                options,
            )
            .await?;
        }
        Ok(())
    }

    /// The summary sent next carries the mark: it shows as soon as the server
    /// has it.
    async fn put_mark<C>(
        &self,
        room_id: &RoomId,
        content: C,
        options: SendOptions,
    ) -> Result<(), ReadFailure>
    where
        C: ruma::events::RoomAccountDataEventContent + serde::Serialize,
    {
        let failed = |error: &NetError| ReadFailure::of(error, "Failed to update the unread mark");
        let event_type = content.event_type();
        let raw: Raw<AnyRoomAccountDataEvent> = Raw::from_json_string(
            json!({ "type": event_type.to_string(), "content": &content }).to_string(),
        )
        .map_err(|error| ReadFailure {
            error: HubError::invalid(format!("Unreadable unread mark: {error}")),
            transient: false,
        })?;
        let request = set_room_account_data::v3::Request::new(
            self.inner.own_user_id.clone(),
            room_id.to_owned(),
            &content,
        )
        .map_err(|error| ReadFailure {
            error: HubError::invalid(format!("Unreadable unread mark: {error}")),
            transient: false,
        })?;
        self.inner
            .net
            .send_with(request, options)
            .await
            .map_err(|error| failed(&error))?;
        self.inner
            .rooms
            .accept_room_account_data(room_id, event_type, raw)
            .await
            .map_err(ReadFailure::store)
    }

    /// One request after another goes out again now that sync got through.
    /// Each waits out what the server answers: a failed request is only given
    /// up for good by a final answer, or by leaving the room.
    pub(super) fn resend_failed_reads(&self) {
        let rooms = {
            let mut read = lock(&self.inner.read);
            if read.failed.is_empty() || read.resending {
                return;
            }
            read.resending = true;
            read.failed.clone()
        };
        let this = self.clone();
        self.inner.tasks.spawn(async move {
            for room_id in rooms {
                let progress = this.progress_of(&room_id);
                let mut progress = progress.lock().await;
                let resent = this
                    .send_and_remember(&room_id, &mut progress, SendOptions::until_cancelled())
                    .await;
                if let Err(error) = resent {
                    eprintln!("meteor: sending read progress failed: {}", error.message);
                }
            }
            lock(&this.inner.read).resending = false;
        });
    }

    #[cfg(test)]
    pub(super) fn take_largest_refresh(&self, room_id: &RoomId) -> usize {
        self.existing_core(room_id)
            .map_or(0, |core| std::mem::take(&mut lock(&core).largest_refresh))
    }

    #[cfg(test)]
    pub(super) fn decrypt_attempts(&self) -> usize {
        self.inner
            .decrypt_attempts
            .load(std::sync::atomic::Ordering::SeqCst)
    }

    #[cfg(test)]
    pub(super) fn has_failed_reads(&self, room_id: &RoomId) -> bool {
        lock(&self.inner.read).failed.contains(room_id)
    }

    /// The user left the room, so nothing more is to be sent there.
    pub(super) fn forget_read_progress(&self, room_id: &RoomId) {
        let mut read = lock(&self.inner.read);
        read.progress.remove(room_id);
        read.mark_writes.remove(room_id);
        read.failed.remove(room_id);
    }

    /// The event to load a focused timeline of the room's main view around to
    /// show where its unread messages start, when unread messages follow the
    /// `m.fully_read` event but the live timeline has not loaded that event.
    /// A room its own receipts count as read has nothing to show: its marker
    /// may just have been left behind by a client that only sends those.
    pub async fn unloaded_oldest_unread_event(
        &self,
        room_id: &RoomId,
    ) -> HubResult<Option<OwnedEventId>> {
        let core = self.existing_core(room_id);
        let wanted = room_id.to_owned();
        let fully_read = self
            .inner
            .store
            .read(move |tx| {
                let has_unread = tx
                    .room(&wanted)?
                    .is_some_and(|room| UnreadState::of(&room).unread_messages > 0);
                if !has_unread {
                    return Ok(None);
                }
                Ok(state::fully_read(tx, &wanted)?.filter(|fully_read| {
                    // Loaded, if maybe without a message of its own, such as
                    // an edit: the live timeline places the marker after it.
                    !core
                        .as_ref()
                        .is_some_and(|core| lock(core).holds_in_live(fully_read))
                }))
            })
            .await
            .map_err(store_error)?;
        let Some(fully_read) = fully_read else {
            return Ok(None);
        };
        self.focus_for_fully_read(room_id, fully_read).await
    }

    /// `fully_read` itself, unless it is an in-thread reply, which only its
    /// thread's view shows; then the first event after it outside any thread.
    async fn focus_for_fully_read(
        &self,
        room_id: &RoomId,
        fully_read: OwnedEventId,
    ) -> HubResult<Option<OwnedEventId>> {
        Ok(match self.main_view_focus(room_id, &fully_read).await? {
            MainViewFocus::Itself => Some(fully_read),
            MainViewFocus::After(successor) => {
                if let Some(core) = self.existing_core(room_id) {
                    lock(&core).thread_anchor_successor = Some((fully_read, successor.clone()));
                }
                Some(successor)
            }
            MainViewFocus::Nothing => None,
        })
    }

    /// Where a focused timeline of the room's main view is to be loaded to
    /// show `event_id`: around it, unless it is an in-thread reply, which only
    /// its thread's view shows.
    pub(super) async fn main_view_focus(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> HubResult<MainViewFocus> {
        let (wanted_room, wanted_event) = (room_id.to_owned(), event_id.to_owned());
        let stored = self
            .inner
            .store
            .read(move |tx| tx.event(&wanted_room, &wanted_event))
            .await
            .map_err(store_error)?;
        if stored.is_some_and(|event| event.thread_root.is_none()) {
            return Ok(MainViewFocus::Itself);
        }
        let failed = |error: NetError| error.to_hub("Failed to load the event's surroundings");
        let mut request = get_context::v3::Request::new(room_id.to_owned(), event_id.to_owned());
        request.limit = MAIN_VIEW_CONTEXT_EVENTS.into();
        let context = self.inner.net.send(request).await.map_err(failed)?;
        let Some(event) = context.event else {
            return Ok(MainViewFocus::Nothing);
        };
        if !is_in_thread(&event) {
            return Ok(MainViewFocus::Itself);
        }
        let mut events = context.events_after;
        let mut next_batch = context.end;
        loop {
            if let Some(successor) = first_outside_threads(&events) {
                return Ok(MainViewFocus::After(successor));
            }
            let Some(from) = next_batch.take() else {
                return Ok(MainViewFocus::Nothing);
            };
            let mut request =
                get_message_events::v3::Request::new(room_id.to_owned(), Direction::Forward);
            request.from = Some(from);
            let page = self.inner.net.send(request).await.map_err(failed)?;
            if page.chunk.is_empty() {
                return Ok(MainViewFocus::Nothing);
            }
            events = page.chunk;
            next_batch = page.end;
        }
    }

    /// The messages behind the room's unread mentions, oldest first.
    pub async fn unread_mentions(&self, room_id: &RoomId) -> HubResult<Vec<OwnedEventId>> {
        self.inner
            .rooms
            .unread_mentions(room_id.to_owned())
            .await
            .map_err(store_error)
    }
}

/// A failure to send read progress, and whether it is worth sending again.
struct ReadFailure {
    error: HubError,
    transient: bool,
}

impl ReadFailure {
    fn of(error: &NetError, context: &str) -> Self {
        Self {
            error: error.to_hub(context),
            transient: error.is_transient(),
        }
    }

    fn store(error: StoreError) -> Self {
        Self {
            error: store_error(error),
            transient: true,
        }
    }

    fn is_transient(&self) -> bool {
        self.transient
    }
}
