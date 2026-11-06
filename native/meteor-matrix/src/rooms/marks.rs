//! The user's own `m.marked_unread` room flag (MSC2867), written one room at
//! a time so that marking a room and reading it right after cannot reach the
//! server in the opposite order.

use super::row::{UNSTABLE_MARKED_UNREAD, UnreadFlag};
use meteor_store::{ReadTx, StoreError};
use ruma::{RoomId, events::RoomAccountDataEventType};
use std::{
    future::Future,
    sync::atomic::{AtomicBool, Ordering},
};
use tokio::sync::Mutex;

/// What is to be written to the room's account data.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MarkWrite {
    pub unread: bool,
    /// A mark this account set may be on the server even though the row does
    /// not show it yet, so a clear can't be skipped.
    pub may_be_marked: bool,
}

/// One room's writes. They run one at a time, and each sends the mark the
/// user asked for last rather than its own: a mark still being retried when
/// the room is opened must not land after the clear and leave the room marked.
#[derive(Default)]
pub struct UnreadMarkWrites {
    latest: AtomicBool,
    /// Held across each write.
    may_be_marked: Mutex<bool>,
}

impl UnreadMarkWrites {
    pub async fn run<E, F>(&self, unread: bool, write: impl FnOnce(MarkWrite) -> F) -> Result<(), E>
    where
        F: Future<Output = Result<(), E>>,
    {
        self.latest.store(unread, Ordering::SeqCst);
        let mut may_be_marked = self.may_be_marked.lock().await;
        let unread = self.latest.load(Ordering::SeqCst);
        if unread {
            *may_be_marked = true;
        }
        write(MarkWrite {
            unread,
            may_be_marked: *may_be_marked,
        })
        .await?;
        *may_be_marked = unread;
        Ok(())
    }
}

/// Only the stable name is ever set. Clients still on the unstable name keep
/// their marks there, so a clear also resets a leftover unstable mark;
/// otherwise such a client would go on showing the room as marked.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MarkRequests {
    pub stable: Option<bool>,
    pub unstable: Option<bool>,
}

/// What it takes to carry out `write` in a room whose row shows `marked` and
/// whose account data has the unstable flag set or not. A clear of a room
/// nothing marked needs no request.
pub fn mark_requests(write: MarkWrite, marked: bool, unstable_marked: bool) -> MarkRequests {
    if write.unread {
        return MarkRequests {
            stable: Some(true),
            unstable: None,
        };
    }
    if !(write.may_be_marked || marked || unstable_marked) {
        return MarkRequests::default();
    }
    MarkRequests {
        stable: Some(false),
        unstable: unstable_marked.then_some(false),
    }
}

/// The row goes by the stable flag once there is one, so a clear has to look
/// up a leftover unstable mark itself.
pub(super) fn unstable_mark_is_set(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<bool, StoreError> {
    let event_type = RoomAccountDataEventType::from(UNSTABLE_MARKED_UNREAD);
    Ok(tx
        .room_account_data(room_id, &event_type)?
        .and_then(|raw| raw.get_field::<UnreadFlag>("content").ok().flatten())
        .is_some_and(|flag| flag.unread))
}
