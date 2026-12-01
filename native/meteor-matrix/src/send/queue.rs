//! The rows of the queue, and everything that changes them.

use super::{
    content::relate_to,
    echo::{LocalEcho, SendUpdate},
    limits::RoomGates,
    pipeline::MediaUploader,
    request::{QueuedRequest, SendFailure, Target, ready_rows},
};
use crate::rooms::{RoomsModel, RowRefresh};
use meteor_faults::crash_point;
use meteor_store::{
    DurableTx, ReadTx, ReplayableTx, SendDependencyKind, SendKind, SendRow, SendStage, Staleness,
    Store, StoreError,
};
use meteor_sync::SyncBatch;
use meteor_timeline::item::LocalSendState;
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedTransactionId, OwnedUserId, RoomId,
    TransactionId, UserId,
};
use serde_json::Value;
use std::{
    collections::{BTreeSet, HashMap, HashSet},
    sync::{
        Arc, Mutex, MutexGuard, PoisonError,
        atomic::{AtomicU32, Ordering},
    },
};
use tokio::sync::{Mutex as AsyncMutex, broadcast, watch};

pub(super) const UPDATE_BACKLOG: usize = 256;

/// The account's send queue, which [`super::run`] works off.
pub struct SendQueue {
    store: Arc<Store>,
    rooms: Arc<RoomsModel>,
    own_user_id: OwnedUserId,
    updates: broadcast::Sender<SendUpdate>,
    /// Moves on when a lane may have something new to do.
    changes: watch::Sender<u64>,
    /// Moves on when the user does something that is worth a try right now.
    /// What is on its way to the server. Taking a row back and starting to
    /// send it each hold this, so one of them sees the other.
    in_flight: AsyncMutex<HashSet<OwnedTransactionId>>,
    /// One event of a room getting its keys at a time.
    uploader: Arc<dyn MediaUploader>,
    /// What got no answer, until there are signs of the server being back.
    /// The rest of the queue goes on around these.
    waiting: Mutex<HashMap<OwnedTransactionId, OwnedRoomId>>,
    /// How many rows are in `waiting`.
    waiting_rows: watch::Sender<usize>,
    /// How often rows went again without any getting through since.
    stalls: AtomicU32,
    gates: Arc<RoomGates>,
    /// Rooms with a sent row, whose event a sync is going to bring.
    awaiting_echo: Mutex<BTreeSet<OwnedRoomId>>,
}

/// How a send ended, for who waits for it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SendOutcome {
    Sent(OwnedEventId),
    Failed(SendFailure),
    /// The user discarded it.
    Gone,
    /// It stays queued until the server is back.
    Waiting,
}

/// A row about to go in.
pub(super) struct NewRow {
    pub(super) kind: SendKind,
    pub(super) request: QueuedRequest,
}

impl NewRow {
    pub(super) fn new(kind: SendKind, request: QueuedRequest) -> Self {
        Self { kind, request }
    }
}

/// A row drawn from what the queue holds, see [`SendQueue::enqueue_drawn`].
pub(super) struct Drawn {
    pub(super) row: NewRow,
    pub(super) moot: Vec<OwnedTransactionId>,
}

fn encoding_failure(error: serde_json::Error) -> StoreError {
    StoreError::undecodable(error)
}

/// What can start now, of everything queued. `busy` is what can't.
fn startable_rows(
    tx: &ReadTx<'_>,
    busy: &HashSet<OwnedTransactionId>,
) -> Result<Vec<SendRow>, StoreError> {
    let rooms: BTreeSet<OwnedRoomId> = tx.all_sends()?.into_iter().map(|row| row.room_id).collect();
    let mut startable = Vec::new();
    for room_id in rooms {
        let rows = tx.room_sends(&room_id)?;
        let mut stuck = busy.clone();
        for row in &rows {
            if !tx.send_parents(&row.txn_id)?.is_empty() {
                stuck.insert(row.txn_id.clone());
            }
        }
        let ready = ready_rows(&rows, |row| stuck.contains(&row.txn_id));
        startable.extend(ready.into_iter().cloned());
    }
    Ok(startable)
}

/// Takes `txn_id` out of the queue with everything waiting for it, and returns
/// all of those.
fn remove_with_dependents(
    tx: &mut DurableTx<'_>,
    txn_id: &TransactionId,
) -> Result<Vec<OwnedTransactionId>, StoreError> {
    let mut removed = vec![txn_id.to_owned()];
    let mut next = 0;
    while let Some(current) = removed.get(next).cloned() {
        next += 1;
        for (child, _) in tx.send_dependents(&current)? {
            if !removed.contains(&child) {
                removed.push(child);
            }
        }
    }
    for txn_id in &removed {
        tx.remove_send(txn_id)?;
    }
    Ok(removed)
}

/// What an upload learned replaces what a message said until then, at any
/// depth, and a null takes a field out: an encrypted file has no `url`.
pub(crate) fn merge_fields(content: &mut Value, fields: &Value) {
    let (Some(content), Some(fields)) = (content.as_object_mut(), fields.as_object()) else {
        return;
    };
    for (key, value) in fields {
        match (content.get_mut(key), value) {
            (_, Value::Null) => {
                content.remove(key);
            }
            (Some(existing), Value::Object(_)) if existing.is_object() => {
                merge_fields(existing, value);
            }
            _ => {
                content.insert(key.clone(), value.clone());
            }
        }
    }
}

/// Marks the row failed, or takes it out if nobody wants it any more. Tells
/// the rows that failed and those that went.
fn fail_row(
    tx: &mut DurableTx<'_>,
    txn_id: &TransactionId,
    failure: &SendFailure,
) -> Result<(Vec<Option<SendRow>>, Vec<OwnedTransactionId>), StoreError> {
    let Some(row) = tx.queued_send(txn_id)? else {
        return Ok((Vec::new(), Vec::new()));
    };
    let dependents = tx.send_dependents(txn_id)?;
    // A reaction wanted back behind its redaction never left.
    let undone = dependents
        .iter()
        .any(|(_, kind)| *kind == SendDependencyKind::After);
    if undone || QueuedRequest::of(&row).map_err(encoding_failure)?.discarded {
        return Ok((Vec::new(), remove_with_dependents(tx, txn_id)?));
    }
    let error = failure.encoded();
    tx.set_send_stage(txn_id, SendStage::Failed, Some(&error))?;
    let mut failed = vec![tx.queued_send(txn_id)?];
    // Nothing shows an upload, so its message says what happened.
    if row.kind == SendKind::Upload {
        for (child, _) in tx.send_dependents(txn_id)? {
            tx.set_send_stage(&child, SendStage::Failed, Some(&error))?;
            failed.push(tx.queued_send(&child)?);
        }
    }
    Ok((failed, Vec::new()))
}

/// The rows of the room list `room_id` has a hand in, read anew in the write
/// that changed its queue: the queue shows next to what the row holds, and
/// changes none of it. A row that fails to come out right stays as
/// it was: what the user sent matters more than how the list shows it.
fn refreshed_rows(
    refresh: &RowRefresh,
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
) -> BTreeSet<OwnedRoomId> {
    match tx.all_or_nothing(|tx| refresh.run_shown(tx, BTreeSet::from([room_id.to_owned()]))) {
        Ok(touched) => touched,
        Err(error) => {
            eprintln!("meteor: updating a room after its queue changed failed: {error}");
            // Whoever hands the row out next reads it anew.
            if let Err(error) = tx.mark_room_stale(room_id, Staleness::Summary) {
                eprintln!("meteor: marking a room's row as stale failed: {error}");
            }
            BTreeSet::new()
        }
    }
}

/// The uploads `txn_id` waits for.
fn upload_parents(
    tx: &ReadTx<'_>,
    txn_id: &TransactionId,
) -> Result<Vec<OwnedTransactionId>, StoreError> {
    let parents = tx.send_parents(txn_id)?.into_iter();
    let uploads = parents.filter(|(_, kind)| *kind == SendDependencyKind::Upload);
    Ok(uploads.map(|(parent, _)| parent).collect())
}

/// What the row of `child` becomes now that its parent is the event `event_id`.
fn complete_dependent(
    tx: &mut DurableTx<'_>,
    parent: &TransactionId,
    child: &TransactionId,
    kind: SendDependencyKind,
    event_id: &OwnedEventId,
) -> Result<Option<SendRow>, StoreError> {
    tx.remove_send_dependency(parent, child)?;
    let Some(mut row) = tx.queued_send(child)? else {
        return Ok(None);
    };
    if kind == SendDependencyKind::After {
        return Ok(Some(row));
    }
    let mut request = QueuedRequest::of(&row).map_err(encoding_failure)?;
    request.target = Some(Target::Event(event_id.clone()));
    if row.kind != SendKind::Redaction {
        relate_to(&mut request.content, event_id);
    }
    row.payload = request.encoded().map_err(encoding_failure)?;
    tx.put_send(&row)?;
    Ok(Some(row))
}

/// What became of `row`, if there is no more to come.
pub(super) fn settled_outcome(row: &SendRow) -> Result<Option<SendOutcome>, StoreError> {
    let request = QueuedRequest::of(row).map_err(encoding_failure)?;
    Ok(match (row.stage, request.sent_as) {
        (SendStage::Failed, _) => Some(SendOutcome::Failed(SendFailure::of(row))),
        (SendStage::Sent, Some(event_id)) => Some(SendOutcome::Sent(event_id)),
        _ => None,
    })
}

impl SendQueue {
    pub(crate) fn new(
        store: Arc<Store>,
        rooms: Arc<RoomsModel>,
        own_user_id: OwnedUserId,
        uploader: Arc<dyn MediaUploader>,
        gates: Arc<RoomGates>,
    ) -> Self {
        Self {
            store,
            rooms,
            own_user_id,
            updates: broadcast::Sender::new(UPDATE_BACKLOG),
            changes: watch::Sender::new(0),
            in_flight: AsyncMutex::default(),
            uploader,
            waiting: Mutex::default(),
            waiting_rows: watch::Sender::new(0),
            stalls: AtomicU32::new(0),
            gates,
            awaiting_echo: Mutex::default(),
        }
    }

    pub(super) fn uploader(&self) -> &Arc<dyn MediaUploader> {
        &self.uploader
    }

    pub(super) fn store(&self) -> &Arc<Store> {
        &self.store
    }

    pub(super) fn rooms(&self) -> &Arc<RoomsModel> {
        &self.rooms
    }

    pub fn own_user_id(&self) -> &UserId {
        &self.own_user_id
    }

    /// What changes from now on. A receiver that lagged behind reads
    /// [`Self::local_echoes`] again.
    pub fn subscribe(&self) -> broadcast::Receiver<SendUpdate> {
        self.updates.subscribe()
    }

    pub(super) fn subscribe_to_changes(&self) -> watch::Receiver<u64> {
        self.changes.subscribe()
    }

    pub(super) fn publish(&self, update: SendUpdate) {
        // Nobody listening is nothing to tell anyone about.
        let _ = self.updates.send(update);
    }

    fn work_arrived(&self) {
        self.changes.send_modify(|count| *count += 1);
    }

    /// What the room's timeline shows of the queue, oldest first.
    pub async fn local_echoes(&self, room_id: &RoomId) -> Result<Vec<LocalEcho>, StoreError> {
        let room_id = room_id.to_owned();
        let rows = self.store.read(move |tx| tx.room_sends(&room_id)).await?;
        Ok(rows.iter().filter_map(LocalEcho::of).collect())
    }

    /// Whether anything queued in the room waits for the server.
    pub fn is_paused(&self, room_id: &RoomId) -> bool {
        self.locked_waiting().values().any(|room| room == room_id)
    }

    /// Queues a row, waiting for `parent` if there is one, and returns its
    /// transaction ID once it is on disk.
    pub(super) async fn enqueue(
        &self,
        room_id: &RoomId,
        new: NewRow,
    ) -> Result<OwnedTransactionId, StoreError> {
        self.enqueue_as(room_id, new, TransactionId::new()).await
    }

    /// With a `txn_id` that stands for the message wherever it came from. Done
    /// twice it stays one row, and once the row is gone the homeserver knows
    /// the id and answers with the event it made of it.
    pub(super) async fn enqueue_as(
        &self,
        room_id: &RoomId,
        new: NewRow,
        txn_id: OwnedTransactionId,
    ) -> Result<OwnedTransactionId, StoreError> {
        let parent = match &new.request.target {
            Some(Target::Pending(parent)) => Some(parent.clone()),
            _ => None,
        };
        let payload = new.request.encoded().map_err(encoding_failure)?;
        let queued_at = MilliSecondsSinceUnixEpoch::now();
        let (write_room, write_txn, kind) = (room_id.to_owned(), txn_id.clone(), new.kind);
        let waited_before = self.waiting_rows();
        let refresh = self.rooms.row_refresh();
        let (row, touched) = self
            .store
            .write_durable(move |tx| {
                if tx.queued_send(&write_txn)?.is_none() {
                    tx.enqueue_send(&write_txn, &write_room, kind, &payload, queued_at)?;
                    if let Some(parent) = parent {
                        let kind = SendDependencyKind::Event;
                        tx.add_send_dependency(&parent, &write_txn, kind)?;
                    }
                }
                let touched = refreshed_rows(&refresh, tx, &write_room);
                Ok((tx.queued_send(&write_txn)?, touched))
            })
            .await?;
        crash_point!("send.enqueue.after");
        if let Some(echo) = row.as_ref().and_then(LocalEcho::of) {
            self.publish(SendUpdate::Echo(echo));
        }
        self.publish_rows(touched).await;
        self.wake(&waited_before);
        self.work_arrived();
        Ok(txn_id)
    }

    /// Queues the row `make` draws from the room's queue, in the same write as
    /// taking out the failed rows it names, which the new one makes moot. A
    /// row of these that is no longer failed stays. Nothing is queued when
    /// `make` draws no row.
    pub(super) async fn enqueue_drawn(
        &self,
        room_id: &RoomId,
        make: impl FnOnce(&ReadTx<'_>, &[SendRow]) -> Result<Option<Drawn>, StoreError> + Send + 'static,
    ) -> Result<Option<OwnedTransactionId>, StoreError> {
        let txn_id = TransactionId::new();
        let queued_at = MilliSecondsSinceUnixEpoch::now();
        let (write_room, write_txn) = (room_id.to_owned(), txn_id.clone());
        let waited_before = self.waiting_rows();
        let refresh = self.rooms.row_refresh();
        let written = self
            .store
            .write_durable(move |tx| {
                let rows = tx.room_sends(&write_room)?;
                let Some(drawn) = make(tx, &rows)? else {
                    return Ok(None);
                };
                let mut removed = Vec::new();
                for moot in &drawn.moot {
                    let row = tx.queued_send(moot)?;
                    if row.is_some_and(|row| row.stage == SendStage::Failed) {
                        removed.extend(remove_with_dependents(tx, moot)?);
                    }
                }
                let payload = drawn.row.request.encoded().map_err(encoding_failure)?;
                let kind = drawn.row.kind;
                tx.enqueue_send(&write_txn, &write_room, kind, &payload, queued_at)?;
                let touched = refreshed_rows(&refresh, tx, &write_room);
                Ok(Some((tx.queued_send(&write_txn)?, removed, touched)))
            })
            .await?;
        let Some((row, removed, touched)) = written else {
            return Ok(None);
        };
        crash_point!("send.enqueue.after");
        self.stop_waiting(&removed);
        for transaction_id in removed {
            self.publish(SendUpdate::Gone {
                room_id: room_id.to_owned(),
                transaction_id,
            });
        }
        if let Some(echo) = row.as_ref().and_then(LocalEcho::of) {
            self.publish(SendUpdate::Echo(echo));
        }
        self.publish_rows(touched).await;
        self.wake(&waited_before);
        self.work_arrived();
        Ok(Some(txn_id))
    }

    /// Queues the upload of an attachment with the message waiting for it, as
    /// `message_txn`, so that neither goes in without the other.
    pub(super) async fn enqueue_upload(
        &self,
        room_id: &RoomId,
        upload: QueuedRequest,
        message_txn: &TransactionId,
        message: QueuedRequest,
    ) -> Result<(), StoreError> {
        let upload_txn = TransactionId::new();
        let upload = upload.encoded().map_err(encoding_failure)?;
        let message = message.encoded().map_err(encoding_failure)?;
        let queued_at = MilliSecondsSinceUnixEpoch::now();
        let (write_room, write_txn) = (room_id.to_owned(), message_txn.to_owned());
        let refresh = self.rooms.row_refresh();
        let (row, touched) = self
            .store
            .write_durable(move |tx| {
                tx.enqueue_send(
                    &upload_txn,
                    &write_room,
                    SendKind::Upload,
                    &upload,
                    queued_at,
                )?;
                tx.enqueue_send(
                    &write_txn,
                    &write_room,
                    SendKind::Message,
                    &message,
                    queued_at,
                )?;
                tx.add_send_dependency(&upload_txn, &write_txn, SendDependencyKind::Upload)?;
                let touched = refreshed_rows(&refresh, tx, &write_room);
                Ok((tx.queued_send(&write_txn)?, touched))
            })
            .await?;
        crash_point!("send.enqueue.after");
        if let Some(echo) = row.as_ref().and_then(LocalEcho::of) {
            self.publish(SendUpdate::Echo(echo));
        }
        self.publish_rows(touched).await;
        self.work_arrived();
        Ok(())
    }

    /// The room list shows what is on its way, out of the rows that
    /// [`refreshed_rows`] worked out in the write that changed the queue.
    async fn publish_rows(&self, touched: BTreeSet<OwnedRoomId>) {
        if let Err(error) = self.rooms.publish_refreshed(touched).await {
            eprintln!("meteor: updating a room after its queue changed failed: {error}");
        }
    }

    /// Takes everything that can start now. Each row stays in the queue, and
    /// nobody can take it back without noticing, until a mark or
    /// [`Self::wait_for_server`].
    pub(super) async fn claim_ready(&self) -> Result<Vec<SendRow>, StoreError> {
        let mut in_flight = self.in_flight.lock().await;
        let mut busy = in_flight.clone();
        busy.extend(self.locked_waiting().keys().cloned());
        let rows = self.store.read(move |tx| startable_rows(tx, &busy)).await?;
        in_flight.extend(rows.iter().map(|row| row.txn_id.clone()));
        Ok(rows)
    }

    pub(super) async fn release(&self, txn_id: &TransactionId) {
        self.in_flight.lock().await.remove(txn_id);
    }

    fn locked_waiting(&self) -> MutexGuard<'_, HashMap<OwnedTransactionId, OwnedRoomId>> {
        self.waiting.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// `row` got nowhere for now, which only says something about `row`: the
    /// rest of the queue goes on, and may find a way yet.
    pub(super) async fn wait_for_server(&self, row: &SendRow) {
        let mut in_flight = self.in_flight.lock().await;
        in_flight.remove(&row.txn_id);
        let room_was_waiting = {
            let mut waiting = self.locked_waiting();
            let room_was_waiting = waiting.values().any(|room_id| *room_id == row.room_id);
            waiting.insert(row.txn_id.clone(), row.room_id.clone());
            self.waiting_rows.send_replace(waiting.len());
            room_was_waiting
        };
        drop(in_flight);
        if !room_was_waiting {
            self.publish_paused(&row.room_id, true);
        }
    }

    fn publish_paused(&self, room_id: &RoomId, paused: bool) {
        self.publish(SendUpdate::Paused {
            room_id: room_id.to_owned(),
            paused,
        });
    }

    /// Whatever became of these rows, they aren't waiting any more.
    pub(super) fn stop_waiting(&self, txn_ids: &[OwnedTransactionId]) {
        let (resumed, count) = {
            let mut waiting = self.locked_waiting();
            let gone: Vec<OwnedRoomId> = txn_ids
                .iter()
                .filter_map(|txn_id| waiting.remove(txn_id))
                .collect();
            let resumed: BTreeSet<OwnedRoomId> = gone
                .into_iter()
                .filter(|room_id| !waiting.values().any(|left| left == room_id))
                .collect();
            (resumed, waiting.len())
        };
        self.waiting_rows.send_replace(count);
        for room_id in resumed {
            self.publish_paused(&room_id, false);
        }
    }

    pub(super) fn subscribe_to_waiting_rows(&self) -> watch::Receiver<usize> {
        self.waiting_rows.subscribe()
    }

    /// There are signs of the server: all that waits for it goes again.
    pub(super) fn wake_waiting(&self) {
        self.wake(&self.waiting_rows());
    }

    fn waiting_rows(&self) -> Vec<OwnedTransactionId> {
        self.locked_waiting().keys().cloned().collect()
    }

    /// A change to the queue wakes what waited before it was written: a row
    /// can start as soon as it is on disk, and what started waiting since
    /// then just heard nothing from the server, the changed row included.
    fn wake(&self, rows: &[OwnedTransactionId]) {
        if rows.is_empty() {
            return;
        }
        self.stop_waiting(rows);
        self.stalls.fetch_add(1, Ordering::Relaxed);
        self.work_arrived();
    }

    /// How often rows went again since the last one got anywhere.
    pub(super) fn stalls(&self) -> u32 {
        self.stalls.load(Ordering::Relaxed)
    }

    fn got_through(&self) {
        self.stalls.store(0, Ordering::Relaxed);
    }

    pub(crate) fn gates(&self) -> &RoomGates {
        &self.gates
    }

    /// The server took `row`: whatever waited for it can go. A crash before
    /// this commits sends `row` again, under the same transaction ID.
    pub(super) async fn mark_sent(
        &self,
        row: SendRow,
        event_id: OwnedEventId,
    ) -> Result<(), StoreError> {
        let txn_id = row.txn_id.clone();
        let room_id = row.room_id.clone();
        let write_event = event_id.clone();
        let refresh = self.rooms.row_refresh();
        crash_point!("send.sent.before");
        let (children, discarded, touched) = self
            .store
            .write_durable(move |tx| {
                let mut children = Vec::new();
                for (child, kind) in tx.send_dependents(&row.txn_id)? {
                    let completed = complete_dependent(tx, &row.txn_id, &child, kind, &write_event);
                    children.extend(completed?);
                }
                // The user may have discarded it since the attempt started.
                let row = tx.queued_send(&row.txn_id)?.unwrap_or(row);
                let mut request = QueuedRequest::of(&row).map_err(encoding_failure)?;
                let room_id = row.room_id.clone();
                if request.discarded {
                    tx.remove_send(&row.txn_id)?;
                } else {
                    request.sent_as = Some(write_event);
                    let payload = request.encoded().map_err(encoding_failure)?;
                    tx.put_send(&SendRow {
                        payload,
                        stage: SendStage::Sent,
                        error: None,
                        ..row
                    })?;
                }
                let touched = refreshed_rows(&refresh, tx, &room_id);
                Ok((children, request.discarded, touched))
            })
            .await?;
        crash_point!("send.sent.after");
        self.release(&txn_id).await;
        self.got_through();
        if !discarded {
            self.awaiting_echo
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(room_id.clone());
            self.publish(SendUpdate::Sent {
                room_id: room_id.clone(),
                transaction_id: txn_id,
                event_id,
            });
        }
        for echo in children.iter().filter_map(LocalEcho::of) {
            self.publish(SendUpdate::Echo(echo));
        }
        self.publish_rows(touched).await;
        self.work_arrived();
        Ok(())
    }

    /// The media of `row` is on the server: what waited for it gets its fields
    /// and goes, and the row has done its part.
    pub(super) async fn mark_uploaded(
        &self,
        row: SendRow,
        fields: Value,
    ) -> Result<(), StoreError> {
        let txn_id = row.txn_id.clone();
        let write_room = row.room_id.clone();
        let write_txn = txn_id.clone();
        let refresh = self.rooms.row_refresh();
        let (children, touched) = self
            .store
            .write_durable(move |tx| {
                let mut children = Vec::new();
                for (child, _) in tx.send_dependents(&write_txn)? {
                    let Some(mut row) = tx.queued_send(&child)? else {
                        continue;
                    };
                    let mut request = QueuedRequest::of(&row).map_err(encoding_failure)?;
                    merge_fields(&mut request.content, &fields);
                    request.holds_keys = fields.get("file").is_some();
                    row.payload = request.encoded().map_err(encoding_failure)?;
                    tx.put_send(&row)?;
                    children.push(row);
                }
                tx.remove_send(&write_txn)?;
                let touched = refreshed_rows(&refresh, tx, &write_room);
                Ok((children, touched))
            })
            .await?;
        self.release(&txn_id).await;
        self.got_through();
        for echo in children.iter().filter_map(LocalEcho::of) {
            self.publish(SendUpdate::Echo(echo));
        }
        self.publish_rows(touched).await;
        self.work_arrived();
        Ok(())
    }

    /// `row` stays until the user retries or discards it.
    pub(super) async fn mark_failed(
        &self,
        row: SendRow,
        failure: SendFailure,
    ) -> Result<(), StoreError> {
        let txn_id = row.txn_id.clone();
        let room_id = row.room_id.clone();
        let write_txn = txn_id.clone();
        let write_room = room_id.clone();
        let refresh = self.rooms.row_refresh();
        let (failed, removed, touched) = self
            .store
            .write_durable(move |tx| {
                let (failed, removed) = fail_row(tx, &write_txn, &failure)?;
                let touched = refreshed_rows(&refresh, tx, &write_room);
                Ok((failed, removed, touched))
            })
            .await?;
        self.release(&txn_id).await;
        self.got_through();
        for echo in failed.iter().flatten().filter_map(LocalEcho::of) {
            self.publish(SendUpdate::Echo(echo));
        }
        for transaction_id in removed {
            self.publish(SendUpdate::Gone {
                room_id: room_id.clone(),
                transaction_id,
            });
        }
        self.publish_rows(touched).await;
        Ok(())
    }

    /// Sends a failed row again, and ends the wait of the room's lanes, as both
    /// are what the user means by it. `false` if the row is gone.
    pub(super) async fn retry(&self, txn_id: &TransactionId) -> Result<bool, StoreError> {
        let write_txn = txn_id.to_owned();
        let waited_before = self.waiting_rows();
        let refresh = self.rooms.row_refresh();
        let row = self
            .store
            .write_durable(move |tx| {
                let row = tx.queued_send(&write_txn)?;
                if row
                    .as_ref()
                    .is_some_and(|row| row.stage == SendStage::Failed)
                {
                    tx.set_send_stage(&write_txn, SendStage::Queued, None)?;
                }
                for upload in upload_parents(tx, &write_txn)? {
                    tx.set_send_stage(&upload, SendStage::Queued, None)?;
                }
                let Some(row) = tx.queued_send(&write_txn)? else {
                    return Ok(None);
                };
                let touched = refreshed_rows(&refresh, tx, &row.room_id);
                Ok(Some((row, touched)))
            })
            .await?;
        let Some((row, touched)) = row else {
            return Ok(false);
        };
        if let Some(echo) = LocalEcho::of(&row) {
            self.publish(SendUpdate::Echo(echo));
        }
        self.publish_rows(touched).await;
        self.got_through();
        self.wake(&waited_before);
        self.work_arrived();
        Ok(true)
    }

    /// Takes a row back. One on its way can't be stopped, so what the server
    /// makes of it is redacted as soon as it is known. A redaction on its way
    /// can't be undone at all. `false` if nothing was taken back.
    ///
    /// The redaction goes in together with the row going out: a crash or a
    /// failing write can't lose the intent and leave the message on the server.
    pub(super) async fn discard(&self, txn_id: &TransactionId) -> Result<bool, StoreError> {
        Ok(self.discard_noting_send(txn_id).await?.is_some())
    }

    /// [`Self::discard`], which says whether the row may have reached the
    /// room anyway. `None` if it is gone already.
    pub(super) async fn discard_noting_send(
        &self,
        txn_id: &TransactionId,
    ) -> Result<Option<bool>, StoreError> {
        let redaction_txn = TransactionId::new();
        let in_flight = self.in_flight.lock().await;
        let sending = in_flight.contains(txn_id);
        let write_txn = txn_id.to_owned();
        let refresh = self.rooms.row_refresh();
        let discarded = self
            .store
            .write_durable(move |tx| {
                let Some(mut row) = tx.queued_send(&write_txn)? else {
                    return Ok(None);
                };
                let mut request = QueuedRequest::of(&row).map_err(encoding_failure)?;
                // What still waits for its upload never went anywhere, and
                // the upload has no reason to go on.
                let uploads = upload_parents(tx, &write_txn)?;
                let target = match (request.sent_as.clone(), sending) {
                    (Some(event_id), _) => Some(Target::Event(event_id)),
                    (None, true) if row.kind == SendKind::Redaction => return Ok(None),
                    (None, true) => Some(Target::Pending(write_txn.clone())),
                    (None, _) => None,
                };
                let removed = match target {
                    Some(Target::Pending(_)) => {
                        request.discarded = true;
                        row.payload = request.encoded().map_err(encoding_failure)?;
                        tx.put_send(&row)?;
                        vec![write_txn.clone()]
                    }
                    _ => {
                        let mut removed = remove_with_dependents(tx, &write_txn)?;
                        for upload in uploads {
                            removed.extend(remove_with_dependents(tx, &upload)?);
                        }
                        removed
                    }
                };
                let may_be_sent = target.is_some();
                if let Some(target) = target {
                    let parent = match &target {
                        Target::Pending(parent) => Some(parent.clone()),
                        Target::Event(_) => None,
                    };
                    let redaction = QueuedRequest::new("m.room.redaction", serde_json::json!({}))
                        .acting_on(target);
                    let payload = redaction.encoded().map_err(encoding_failure)?;
                    let now = MilliSecondsSinceUnixEpoch::now();
                    let kind = SendKind::Redaction;
                    tx.enqueue_send(&redaction_txn, &row.room_id, kind, &payload, now)?;
                    if let Some(parent) = parent {
                        let kind = SendDependencyKind::Event;
                        tx.add_send_dependency(&parent, &redaction_txn, kind)?;
                    }
                }
                let touched = refreshed_rows(&refresh, tx, &row.room_id);
                Ok(Some((row.room_id, removed, may_be_sent, touched)))
            })
            .await?;
        drop(in_flight);
        crash_point!("send.discard.after");
        let Some((room_id, removed, may_be_sent, touched)) = discarded else {
            return Ok(None);
        };
        self.stop_waiting(&removed);
        for transaction_id in removed {
            self.publish(SendUpdate::Gone {
                room_id: room_id.clone(),
                transaction_id,
            });
        }
        self.publish_rows(touched).await;
        self.work_arrived();
        Ok(Some(may_be_sent))
    }

    /// The user wants a reaction back whose `redaction` is queued. Unless that
    /// is on its way, or bound to a reaction that is, the reaction just stays.
    /// Otherwise there is no stopping it, and `reaction` goes out once it is
    /// through: the server keeps one reaction per key.
    pub(super) async fn take_back_removal(
        &self,
        room_id: &RoomId,
        redaction: &TransactionId,
        reaction: NewRow,
    ) -> Result<(), StoreError> {
        let in_flight = self.in_flight.lock().await;
        let sending = in_flight.contains(redaction);
        let parent = redaction.to_owned();
        let write_room = room_id.to_owned();
        let txn_id = TransactionId::new();
        let write_txn = txn_id.clone();
        let payload = reaction.request.encoded().map_err(encoding_failure)?;
        let kind = reaction.kind;
        let refresh = self.rooms.row_refresh();
        let (added, removed, touched) = self
            .store
            .write_durable(move |tx| {
                let stage = tx.queued_send(&parent)?.map(|row| row.stage);
                let on_its_way = sending || !tx.send_parents(&parent)?.is_empty();
                let (added, removed) =
                    if stage.is_some_and(|stage| stage != SendStage::Sent) && !on_its_way {
                        (None, remove_with_dependents(tx, &parent)?)
                    } else {
                        let now = MilliSecondsSinceUnixEpoch::now();
                        tx.enqueue_send(&write_txn, &write_room, kind, &payload, now)?;
                        if stage.is_some_and(|stage| stage != SendStage::Sent) {
                            let after = SendDependencyKind::After;
                            tx.add_send_dependency(&parent, &write_txn, after)?;
                        }
                        (tx.queued_send(&write_txn)?, Vec::new())
                    };
                let touched = refreshed_rows(&refresh, tx, &write_room);
                Ok((added, removed, touched))
            })
            .await?;
        drop(in_flight);
        self.stop_waiting(&removed);
        for transaction_id in removed {
            self.publish(SendUpdate::Gone {
                room_id: room_id.to_owned(),
                transaction_id,
            });
        }
        if let Some(echo) = added.as_ref().and_then(LocalEcho::of) {
            self.publish(SendUpdate::Echo(echo));
        }
        self.publish_rows(touched).await;
        self.work_arrived();
        Ok(())
    }

    /// Finds the rooms whose sent rows a sync still has to bring back, which
    /// the last run may have left.
    pub(super) async fn resume(&self) -> Result<(), StoreError> {
        let sent: BTreeSet<OwnedRoomId> = self
            .store
            .read(|tx| {
                let rows = tx.all_sends()?.into_iter();
                let sent = rows.filter(|row| row.stage == SendStage::Sent);
                Ok(sent.map(|row| row.room_id).collect())
            })
            .await?;
        *self
            .awaiting_echo
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = sent.clone();
        for room_id in sent {
            self.settle_room(&room_id, false).await?;
        }
        Ok(())
    }

    /// Sent rows have done their part once their event is stored. When a
    /// sync skipped events of the room, their events may be among those, which
    /// pagination brings up as it does any other event.
    pub(crate) async fn settle(&self, batch: &SyncBatch) -> Result<(), StoreError> {
        let rooms: Vec<(OwnedRoomId, bool)> = {
            let awaiting = self
                .awaiting_echo
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let synced = batch.rooms.iter().filter_map(|(room_id, room)| {
                let room = room.room.as_ref()?;
                awaiting
                    .contains(room_id)
                    .then(|| (room_id.clone(), room.limited))
            });
            synced.collect()
        };
        for (room_id, skipped_events) in rooms {
            self.settle_room(&room_id, skipped_events).await?;
        }
        Ok(())
    }

    async fn settle_room(&self, room_id: &RoomId, skipped_events: bool) -> Result<(), StoreError> {
        let write_room = room_id.to_owned();
        let (settled, left) = self
            .store
            .write_durable(move |tx| {
                let mut settled = Vec::new();
                let mut left = 0_usize;
                for row in tx.room_sends(&write_room)? {
                    if row.stage != SendStage::Sent {
                        continue;
                    }
                    let request = QueuedRequest::of(&row).map_err(encoding_failure)?;
                    let echoed = match &request.sent_as {
                        Some(event_id) => tx.event(&write_room, event_id)?.is_some(),
                        None => true,
                    };
                    if echoed || skipped_events {
                        tx.remove_send(&row.txn_id)?;
                        settled.push(row.txn_id);
                    } else {
                        left += 1;
                    }
                }
                Ok((settled, left))
            })
            .await?;
        if left == 0 {
            self.awaiting_echo
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(room_id);
        }
        for transaction_id in settled {
            self.publish(SendUpdate::Gone {
                room_id: room_id.to_owned(),
                transaction_id,
            });
        }
        Ok(())
    }

    /// Waits for the row to get somewhere, and tells where. `updates` has to
    /// date from before the row went in.
    pub(super) async fn is_queued(&self, txn_id: &TransactionId) -> Result<bool, StoreError> {
        let txn_id = txn_id.to_owned();
        let row = self.store.read(move |tx| tx.queued_send(&txn_id)).await?;
        Ok(row.is_some())
    }

    pub(super) async fn outcome(
        &self,
        updates: &mut broadcast::Receiver<SendUpdate>,
        txn_id: &TransactionId,
    ) -> Result<SendOutcome, StoreError> {
        loop {
            let room_id = match updates.recv().await {
                Ok(SendUpdate::Sent {
                    transaction_id,
                    event_id,
                    ..
                }) if transaction_id == txn_id => return Ok(SendOutcome::Sent(event_id)),
                Ok(SendUpdate::Gone { transaction_id, .. }) if transaction_id == txn_id => {
                    return Ok(SendOutcome::Gone);
                }
                Ok(SendUpdate::Echo(echo)) if echo.transaction_id == txn_id => {
                    matches!(echo.state, LocalSendState::Failed(_)).then_some(echo.room_id)
                }
                Ok(SendUpdate::Paused {
                    room_id,
                    paused: true,
                }) => Some(room_id),
                Ok(_) => None,
                Err(broadcast::error::RecvError::Lagged(_)) => None,
                Err(broadcast::error::RecvError::Closed) => return Ok(SendOutcome::Gone),
            };
            let read_txn = txn_id.to_owned();
            let row = self.store.read(move |tx| tx.queued_send(&read_txn)).await?;
            let Some(row) = row else {
                return Ok(SendOutcome::Gone);
            };
            if let Some(settled) = settled_outcome(&row)? {
                return Ok(settled);
            }
            if room_id.as_deref() == Some(&*row.room_id) {
                return Ok(SendOutcome::Waiting);
            }
        }
    }
}
