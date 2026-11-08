//! Tells the user interface when the room list has a new revision. The rows
//! stay with [`RoomsModel`]: the app reads them from its snapshot and decodes
//! only those whose revision it has not seen, so a change costs nothing for
//! the rooms it left alone, on either side.

use crate::accounts::{Account, AccountEvent, events::RoomListNews};
use crate::rooms::{RoomListChange, RoomsModel};
use meteor_dto::RoomListChangedData;
use std::sync::Arc;
use tokio::sync::broadcast::{Receiver, error::RecvError, error::TryRecvError};

/// The event for the list as it is now. `whole_list` is for a listener that
/// may have missed what came before.
pub fn room_list_changed(rooms: &RoomsModel, whole_list: bool) -> AccountEvent {
    let snapshot = rooms.snapshot();
    AccountEvent::RoomListChanged(RoomListNews {
        data: RoomListChangedData {
            revision: snapshot.revision,
            whole_list,
        },
        snapshot,
    })
}

/// Takes everything already waiting, so that a burst of changes comes out as
/// one event. Returns false once the rooms are gone.
fn drain(changes: &mut Receiver<RoomListChange>) -> bool {
    loop {
        match changes.try_recv() {
            Ok(_) | Err(TryRecvError::Lagged(_)) => {}
            Err(TryRecvError::Empty) => return true,
            Err(TryRecvError::Closed) => return false,
        }
    }
}

/// Tells the user interface of the room list and each change to it, for as
/// long as the account runs. What it hears first is the stored list: it shows
/// before anything connects. A receiver that lagged behind loses nothing, as
/// the snapshot it reads has every change.
pub(super) async fn forward_room_list(account: Arc<Account>, rooms: Arc<RoomsModel>) {
    let mut changes = rooms.subscribe();
    account.emit(room_list_changed(&rooms, true));
    loop {
        match changes.recv().await {
            Ok(_) | Err(RecvError::Lagged(_)) => {}
            Err(RecvError::Closed) => return,
        }
        account.room_for_events().await;
        if !drain(&mut changes) {
            return;
        }
        account.emit(room_list_changed(&rooms, false));
    }
}

#[cfg(test)]
#[path = "room_list_tests.rs"]
mod tests;
