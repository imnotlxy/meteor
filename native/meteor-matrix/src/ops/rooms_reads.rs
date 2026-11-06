//! Telling the server how far the user read a room, and the room's unread
//! mark. A room reads as read the moment the user read it, and what the server
//! has to hear of that is stored along with it. A receipt that fails gives the
//! messages back and goes out again later, after a restart if need be, so a
//! room read while offline does not keep its badge once the server is back.

use super::locks::KeyedLocks;
use super::support::{StepError, joined_room, own_user, session_of, store_failure, while_running};
use crate::accounts::Account;
use crate::rooms::{
    MARKED_UNREAD, MarkWrite, UNSTABLE_MARKED_UNREAD, UnreadMarkWrites, mark_requests,
};
use crate::runtime::Session;
use meteor_dto::HubError;
use meteor_faults::crash_point;
use meteor_store::PendingReadRow;
use ruma::{
    OwnedEventId, OwnedRoomId, RoomId,
    api::client::{
        config::set_room_account_data,
        receipt::create_receipt::{self, v3::ReceiptType},
    },
    events::{
        AnyRoomAccountDataEvent, AnyRoomAccountDataEventContent, RoomAccountDataEventType,
        receipt::ReceiptThread,
    },
    serde::Raw,
};
use serde_json::json;
use std::{
    collections::BTreeMap,
    future::Future,
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::{
    sync::Notify,
    time::{Duration, Instant, sleep_until},
};
use tokio_util::sync::CancellationToken;

/// Sync responses arrive every few seconds while anything happens; retrying
/// on each would send the same failing requests that often.
const RETRY_INTERVAL: Duration = Duration::from_secs(30);

/// One session's read receipts and unread marks on their way to the server.
#[derive(Default)]
pub struct ReadReceipts {
    /// One receipt of a room at a time: a failing older one rolling back must
    /// not find the echo of a newer one in place, and the server gets them in
    /// the order they were read.
    turns: KeyedLocks<OwnedRoomId>,
    marks: Mutex<BTreeMap<OwnedRoomId, Arc<UnreadMarkWrites>>>,
    retries: RetryRequests,
}

impl ReadReceipts {
    /// Asks for a resend of what waits, at most every [`RETRY_INTERVAL`]
    /// unless sync just recovered from a failure.
    pub fn retry_failed(&self, sync_recovered: bool) {
        self.retries.request(sync_recovered);
    }

    fn mark_writes(&self, room_id: &RoomId) -> Arc<UnreadMarkWrites> {
        let mut marks = self.marks.lock().unwrap_or_else(PoisonError::into_inner);
        marks.entry(room_id.to_owned()).or_default().clone()
    }
}

/// Sends a read receipt for the room's latest event.
pub async fn mark_room_as_read(account: &Account, room_id: &str) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    while_running(account, read_room(account, &session, &room_id)).await?
}

async fn read_room(account: &Account, session: &Session, room_id: &RoomId) -> Result<(), HubError> {
    let turn = session.reads.turns.of(room_id);
    let _turn = turn.lock().await;
    let read = session
        .rooms
        .begin_read(room_id, receipt_type(account).to_string())
        .await
        .map_err(store_failure)?;
    match read {
        Some(read) => deliver_read(session, read).await,
        None => write_unread_mark(session, room_id, false).await,
    }
}

/// What a read left to do, sent exactly as it was stored.
async fn resume_read(session: &Session, room_id: &RoomId) -> Result<(), HubError> {
    let turn = session.reads.turns.of(room_id);
    let _turn = turn.lock().await;
    let read = session.rooms.pending_read(room_id).await;
    let Some(read) = read.map_err(store_failure)? else {
        return Ok(());
    };
    if let Some(event_id) = &read.event_id {
        session
            .rooms
            .mark_read_locally(room_id, event_id.clone())
            .await
            .map_err(store_failure)?;
    }
    deliver_read(session, read).await
}

async fn deliver_read(session: &Session, read: PendingReadRow) -> Result<(), HubError> {
    crash_point!("read.receipt.before");
    let room_id = &read.room_id;
    if let Some(event_id) = &read.event_id {
        let receipt_type = ReceiptType::from(read.receipt_type.as_str());
        let sent = send_receipt(session, room_id, event_id.clone(), receipt_type).await;
        if let Err(error) = sent {
            session
                .rooms
                .restore_local_read(room_id, read.echo_before)
                .await
                .map_err(store_failure)?;
            return Err(error);
        }
    }
    if read.clears_mark {
        write_unread_mark(session, room_id, false).await?;
    }
    session
        .rooms
        .finish_read(room_id)
        .await
        .map_err(store_failure)
}

fn receipt_type(account: &Account) -> ReceiptType {
    match account.settings().send_read_receipts() {
        true => ReceiptType::Read,
        false => ReceiptType::ReadPrivate,
    }
}

/// The main timeline's receipt, which leaves the receipts of threads alone.
async fn send_receipt(
    session: &Session,
    room_id: &RoomId,
    event_id: OwnedEventId,
    receipt_type: ReceiptType,
) -> Result<(), HubError> {
    let mut request = create_receipt::v3::Request::new(room_id.to_owned(), receipt_type, event_id);
    request.thread = ReceiptThread::Main;
    session
        .net
        .send(request)
        .await
        .map(|_| ())
        .map_err(|error| error.to_hub("Failed to send read receipt"))
}

/// Sets the room's `m.marked_unread` flag, which leaves read receipts and
/// unread counts untouched; reading the room clears it again.
pub async fn set_room_marked_unread(
    account: &Account,
    room_id: &str,
    unread: bool,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    if unread {
        session
            .rooms
            .keep_mark_of_pending_read(&room_id)
            .await
            .map_err(store_failure)?;
    }
    while_running(account, write_unread_mark(&session, &room_id, unread)).await?
}

async fn write_unread_mark(
    session: &Session,
    room_id: &RoomId,
    unread: bool,
) -> Result<(), HubError> {
    let writes = session.reads.mark_writes(room_id);
    writes
        .run(unread, |write| async move {
            put_mark(session, room_id, write)
                .await
                .map_err(|error| error.to_hub("Failed to write the unread mark"))
        })
        .await
}

async fn put_mark(session: &Session, room_id: &RoomId, write: MarkWrite) -> Result<(), StepError> {
    let stored = session.rooms.stored_mark(room_id.to_owned()).await?;
    let requests = mark_requests(write, stored.marked, stored.unstable_marked);
    if let Some(unread) = requests.stable {
        put_flag(session, room_id, MARKED_UNREAD, unread).await?;
    }
    if let Some(unread) = requests.unstable {
        put_flag(session, room_id, UNSTABLE_MARKED_UNREAD, unread).await?;
    }
    Ok(())
}

async fn put_flag(
    session: &Session,
    room_id: &RoomId,
    name: &str,
    unread: bool,
) -> Result<(), StepError> {
    let event_type = RoomAccountDataEventType::from(name);
    let content = json!({"unread": unread});
    let raw = Raw::<AnyRoomAccountDataEventContent>::from_json_string(content.to_string())?;
    let own_user = own_user(session).map_err(|_| StepError::SessionEnded)?;
    let request = set_room_account_data::v3::Request::new_raw(
        own_user,
        room_id.to_owned(),
        event_type.clone(),
        raw,
    );
    session.net.send(request).await?;
    let event = json!({"type": name, "content": content});
    let raw = Raw::<AnyRoomAccountDataEvent>::from_json_string(event.to_string())?;
    session
        .rooms
        .accept_room_account_data(room_id, event_type, raw)
        .await?;
    Ok(())
}

/// Runs for as long as the account does, sending what waits: what failed, and
/// what the last run of the app left behind, which the first answer of sync
/// asks for.
pub async fn retry_read_receipts(account: Arc<Account>, session: Arc<Session>) {
    let cancel = account.tasks().token().clone();
    let serving = session.clone();
    serving
        .reads
        .retries
        .serve(
            cancel,
            RETRY_INTERVAL,
            || waiting_rooms(&session),
            |rooms| {
                let session = &session;
                async move {
                    for room_id in rooms {
                        // What fails again stays stored.
                        let _ = resume_read(session, &room_id).await;
                    }
                }
            },
        )
        .await;
}

async fn waiting_rooms(session: &Session) -> Vec<OwnedRoomId> {
    match session.rooms.rooms_with_pending_reads().await {
        Ok(rooms) => rooms,
        Err(error) => {
            eprintln!("meteor: looking up rooms to resend receipts for failed: {error}");
            Vec::new()
        }
    }
}

/// A request made while a retry runs is kept and served by one more run
/// afterwards, so retries never run side by side.
#[derive(Default)]
struct RetryRequests {
    requested: Notify,
    sync_recovered: AtomicBool,
}

impl RetryRequests {
    fn request(&self, sync_recovered: bool) {
        if sync_recovered {
            self.sync_recovered.store(true, Ordering::SeqCst);
        }
        self.requested.notify_one();
    }

    /// Serves each request once at most `interval` after the previous retry
    /// started, or at once if sync recovered meanwhile; requests coming in
    /// before then share that one retry.
    async fn serve<Room, Pending, PendingFuture, Retry, RetryFuture>(
        &self,
        cancel: CancellationToken,
        interval: Duration,
        mut pending: Pending,
        mut retry: Retry,
    ) where
        Pending: FnMut() -> PendingFuture,
        PendingFuture: Future<Output = Vec<Room>>,
        Retry: FnMut(Vec<Room>) -> RetryFuture,
        RetryFuture: Future<Output = ()>,
    {
        let mut last_retry: Option<Instant> = None;
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                _ = self.requested.notified() => {}
            }
            while let Some(allowed_at) = last_retry.map(|at| at + interval)
                && !self.sync_recovered.load(Ordering::SeqCst)
                && Instant::now() < allowed_at
            {
                tokio::select! {
                    _ = cancel.cancelled() => return,
                    () = sleep_until(allowed_at) => {}
                    // Sync may have recovered, which may not wait.
                    _ = self.requested.notified() => {}
                }
            }
            self.sync_recovered.store(false, Ordering::SeqCst);
            let rooms = pending().await;
            if rooms.is_empty() {
                continue;
            }
            last_retry = Some(Instant::now());
            tokio::select! {
                _ = cancel.cancelled() => break,
                () = retry(rooms) => {}
            }
        }
    }
}

#[cfg(test)]
#[path = "rooms_reads_tests.rs"]
mod tests;
