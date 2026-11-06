//! Brings the room list to the user interface as the rows that
//! [`RoomsModel`] keeps encoded, so that a change costs no encoding of the
//! rooms it left alone.

use crate::accounts::{Account, AccountEvent, events::EncodedJson};
use crate::rooms::{RoomListChange, RoomListRow, RoomsModel};
use ruma::OwnedRoomId;
use std::{collections::BTreeSet, sync::Arc};
use tokio::sync::broadcast::{Receiver, error::RecvError, error::TryRecvError};

/// The rows as a JSON list of `RoomSummaryData`.
pub fn encoded_room_list(rows: &[Arc<RoomListRow>]) -> EncodedJson {
    let mut json = String::with_capacity(rows.iter().map(|row| row.encoded.len() + 1).sum());
    json.push('[');
    for (index, row) in rows.iter().enumerate() {
        if index > 0 {
            json.push(',');
        }
        json.push_str(&String::from_utf8_lossy(&row.encoded));
    }
    json.push(']');
    EncodedJson::new(json)
}

/// What changed in the rows since the last event.
#[derive(Default)]
struct Pending {
    changed: BTreeSet<OwnedRoomId>,
    whole_list: bool,
}

impl Pending {
    fn add(&mut self, change: RoomListChange, known: &BTreeSet<OwnedRoomId>) {
        // Only the whole list tells where a room goes and which one left.
        self.whole_list |=
            !change.removed.is_empty() || change.changed.iter().any(|room| !known.contains(room));
        self.changed.extend(change.changed);
    }

    /// Takes everything already waiting, so that a burst of changes comes out
    /// as one event per room, or one list.
    fn drain(
        &mut self,
        changes: &mut Receiver<RoomListChange>,
        known: &BTreeSet<OwnedRoomId>,
    ) -> bool {
        loop {
            match changes.try_recv() {
                Ok(change) => self.add(change, known),
                Err(TryRecvError::Empty) => return true,
                Err(TryRecvError::Lagged(_)) => self.whole_list = true,
                Err(TryRecvError::Closed) => return false,
            }
        }
    }
}

/// Tells the user interface of the room list and each change to it, for as
/// long as the account runs. What it hears first is the stored list: it shows
/// before anything connects.
pub(super) async fn forward_room_list(account: Arc<Account>, rooms: Arc<RoomsModel>) {
    let mut changes = rooms.subscribe();
    let mut known = send_whole_list(&account, &rooms);
    loop {
        let mut pending = Pending::default();
        match changes.recv().await {
            Ok(change) => pending.add(change, &known),
            Err(RecvError::Lagged(_)) => pending.whole_list = true,
            Err(RecvError::Closed) => return,
        }
        account.room_for_events().await;
        if !pending.drain(&mut changes, &known) {
            return;
        }
        if pending.whole_list {
            known = send_whole_list(&account, &rooms);
            continue;
        }
        let snapshot = rooms.snapshot();
        for row in snapshot
            .rows
            .iter()
            .filter(|row| pending.changed.contains(&row.room_id))
        {
            let encoded = String::from_utf8_lossy(&row.encoded).into_owned();
            account.emit(AccountEvent::RoomSummary(EncodedJson::new(encoded)));
        }
    }
}

fn send_whole_list(account: &Account, rooms: &RoomsModel) -> BTreeSet<OwnedRoomId> {
    let snapshot = rooms.snapshot();
    account.emit(AccountEvent::RoomList(encoded_room_list(&snapshot.rows)));
    snapshot
        .rows
        .iter()
        .map(|row| row.room_id.clone())
        .collect()
}

#[cfg(test)]
#[path = "room_list_tests.rs"]
mod tests;
