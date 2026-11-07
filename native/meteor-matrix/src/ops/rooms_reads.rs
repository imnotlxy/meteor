//! Telling the server how far the user read a room, and the room's unread
//! mark. A room reads as read the moment the user read it, and what the server
//! has to hear of that is stored along with it. A receipt that fails gives the
//! messages back and goes out again later, after a restart if need be, so a
//! room read while offline does not keep its badge once the server is back.

use super::locks::KeyedLocks;
use super::support::{joined_room, session_of, store_failure, while_running};
use crate::accounts::{Account, GlobalSettings};
use crate::runtime::Session;
use meteor_dto::HubError;
use meteor_faults::crash_point;
use meteor_net::Net;
use meteor_store::PendingReadRow;
use ruma::{
    EventId, OwnedEventId, OwnedRoomId, RoomId,
    api::client::{
        read_marker::set_read_marker,
        receipt::create_receipt::{self, v3::ReceiptType},
    },
    events::receipt::ReceiptThread,
};
use std::{
    future::Future,
    sync::{
        Arc,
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
    pub(crate) turns: KeyedLocks<OwnedRoomId>,
    retries: RetryRequests,
}

impl ReadReceipts {
    /// Asks for a resend of what waits, at most every [`RETRY_INTERVAL`]
    /// unless sync just recovered from a failure.
    pub fn retry_failed(&self, sync_recovered: bool) {
        self.retries.request(sync_recovered);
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
        Some(read) => {
            read_echo_moved(session, room_id).await?;
            deliver_read(session, read).await
        }
        None => session.timelines.set_unread_mark(room_id, false).await,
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
        read_echo_moved(session, room_id).await?;
    }
    deliver_read(session, read).await
}

async fn read_echo_moved(session: &Session, room_id: &RoomId) -> Result<(), HubError> {
    session
        .timelines
        .read_echo_moved(room_id)
        .await
        .map_err(store_failure)
}

async fn deliver_read(session: &Session, read: PendingReadRow) -> Result<(), HubError> {
    crash_point!("read.receipt.before");
    let room_id = &read.room_id;
    let unsaid = match &read.event_id {
        Some(event_id) => {
            let moves_on = session.timelines.read_receipt_moves_on(room_id, event_id);
            moves_on.await.map_err(store_failure)?.then_some(event_id)
        }
        None => None,
    };
    if let Some(event_id) = unsaid {
        let receipt_type = ReceiptType::from(read.receipt_type.as_str());
        let sent = match read.sets_fully_read {
            true => send_read_markers(&session.net, room_id, event_id, &receipt_type).await,
            false => send_receipt(session, room_id, event_id.clone(), receipt_type).await,
        };
        if let Err(error) = sent {
            session
                .rooms
                .restore_local_read(room_id, read.echo_before)
                .await
                .map_err(store_failure)?;
            read_echo_moved(session, room_id).await?;
            return Err(error);
        }
    }
    if read.clears_mark {
        session.timelines.set_unread_mark(room_id, false).await?;
    }
    session
        .rooms
        .finish_read(room_id)
        .await
        .map_err(store_failure)
}

fn receipt_type(account: &Account) -> ReceiptType {
    receipt_type_of(account.settings())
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

/// Moves the `m.fully_read` marker and the read receipt to `event_id`, which
/// needs nothing but the network, and takes events of threads too: receipts
/// sent this way are not tied to the main timeline.
async fn send_read_markers(
    net: &Net,
    room_id: &RoomId,
    event_id: &EventId,
    receipt_type: &ReceiptType,
) -> Result<(), HubError> {
    let mut request = set_read_marker::v3::Request::new(room_id.to_owned());
    request.fully_read = Some(event_id.to_owned());
    match receipt_type {
        ReceiptType::ReadPrivate => request.private_read_receipt = Some(event_id.to_owned()),
        _ => request.read_receipt = Some(event_id.to_owned()),
    }
    net.send(request)
        .await
        .map(|_| ())
        .map_err(|error| error.to_hub("Failed to send the read markers"))
}

/// Reads the room up to `event_id` for a notification's button. It is stored
/// first, so what fails here goes out again like any other read.
pub(crate) async fn read_up_to(
    account: &Account,
    session: &Session,
    room_id: &RoomId,
    event_id: OwnedEventId,
) -> Result<(), HubError> {
    let turn = session.reads.turns.of(room_id);
    let _turn = turn.lock().await;
    let read = session
        .rooms
        .begin_read_up_to(room_id, event_id, receipt_type(account).to_string())
        .await
        .map_err(store_failure)?;
    match read {
        Some(read) => {
            read_echo_moved(session, room_id).await?;
            deliver_read(session, read).await
        }
        None => Ok(()),
    }
}

/// The receipt that a read of `settings` sends.
fn receipt_type_of(settings: &GlobalSettings) -> ReceiptType {
    match settings.send_read_receipts() {
        true => ReceiptType::Read,
        false => ReceiptType::ReadPrivate,
    }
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
    // A retry on its way would clear the mark after it was set again.
    let turn = session.reads.turns.of(&room_id);
    let _turn = turn.lock().await;
    if unread {
        session
            .rooms
            .keep_mark_of_pending_read(&room_id)
            .await
            .map_err(store_failure)?;
        session
            .timelines
            .keep_mark_of_read_progress(&room_id)
            .await?;
    }
    while_running(account, session.timelines.set_unread_mark(&room_id, unread)).await?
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
                        let _ = session.timelines.resume_read_progress(&room_id).await;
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
