//! What hangs on rooms changing and isn't the room list: the details page
//! being told to reload, the requests to join someone asked about, the calls
//! and the call log, the spaces.
//! All of it reads the store, so it runs here, out of the way of sync.

use super::{
    Session,
    sender_members::{SenderLookups, Senders},
};
use crate::accounts::{Account, AccountEvent};
use crate::ops::{LogChange, publish_knock_requests, publish_space_list, publish_space_room_lists};
use crate::rooms::RoomListChange;
use ruma::{OwnedRoomId, events::room::member::MembershipState};
use std::{collections::BTreeSet, sync::Arc};
use tokio::sync::{
    broadcast::error::{RecvError, TryRecvError},
    mpsc,
};

/// What a sync round changed that the rows of the room list don't show.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct SyncedChanges {
    pub(super) state: BTreeSet<OwnedRoomId>,
    pub(super) account_data: BTreeSet<OwnedRoomId>,
    /// Rooms whose timeline may have rung, or stopped ringing.
    pub(super) calls: BTreeSet<OwnedRoomId>,
    /// Rooms whose timeline got events of calls, which the call log is
    /// drawn from.
    pub(super) call_events: BTreeSet<OwnedRoomId>,
    /// Who wrote in each room this round, of whom the store may have no
    /// member yet.
    pub(super) senders: Senders,
    /// The first round since the connection came up, in this run or after
    /// failing.
    pub(super) resumed: bool,
}

/// Where the rooms connection tells of a round.
pub(super) struct RoomChanges(mpsc::UnboundedSender<SyncedChanges>);

impl RoomChanges {
    pub(super) fn channel() -> (Self, mpsc::UnboundedReceiver<SyncedChanges>) {
        let (sender, receiver) = mpsc::unbounded_channel();
        (Self(sender), receiver)
    }

    pub(super) fn tell(&self, changes: SyncedChanges) {
        if changes != SyncedChanges::default() {
            // Nobody listening means the account is going away.
            let _ = self.0.send(changes);
        }
    }
}

/// Everything that came in since the last round of telling.
#[derive(Default)]
struct Pending {
    state: BTreeSet<OwnedRoomId>,
    calls: BTreeSet<OwnedRoomId>,
    call_events: BTreeSet<OwnedRoomId>,
    senders: Senders,
    resumed: bool,
    touched: BTreeSet<OwnedRoomId>,
    gone: BTreeSet<OwnedRoomId>,
    removed: bool,
    lagged: bool,
}

impl Pending {
    fn add_synced(&mut self, changes: SyncedChanges) {
        self.touched.extend(changes.state.iter().cloned());
        self.touched.extend(changes.account_data);
        self.state.extend(changes.state);
        self.calls.extend(changes.calls);
        self.call_events.extend(changes.call_events);
        for (room_id, senders) in changes.senders {
            self.senders.entry(room_id).or_default().extend(senders);
        }
        self.resumed |= changes.resumed;
    }

    fn add_row_change(&mut self, change: RoomListChange) {
        self.removed |= !change.removed.is_empty();
        self.touched.extend(change.changed);
        self.gone.extend(change.removed.iter().cloned());
        self.touched.extend(change.removed);
    }
}

pub(super) async fn follow_rooms(
    account: Arc<Account>,
    session: Arc<Session>,
    mut synced: mpsc::UnboundedReceiver<SyncedChanges>,
) {
    let mut rows = session.rooms.subscribe();
    let lookups = SenderLookups::start(&account, session.clone());
    publish_space_list(&account, &session).await;
    loop {
        let mut pending = Pending::default();
        tokio::select! {
            changes = synced.recv() => match changes {
                Some(changes) => pending.add_synced(changes),
                None => return,
            },
            change = rows.recv() => match change {
                Ok(change) => pending.add_row_change(change),
                Err(RecvError::Lagged(_)) => pending.lagged = true,
                Err(RecvError::Closed) => return,
            },
        }
        account.room_for_events().await;
        while let Ok(changes) = synced.try_recv() {
            pending.add_synced(changes);
        }
        loop {
            match rows.try_recv() {
                Ok(change) => pending.add_row_change(change),
                Err(TryRecvError::Lagged(_)) => pending.lagged = true,
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Closed) => return,
            }
        }
        lookups.consider(std::mem::take(&mut pending.senders), pending.resumed);
        tell(&account, &session, pending).await;
    }
}

async fn tell(account: &Account, session: &Session, mut pending: Pending) {
    if pending.lagged {
        let rows = session.rooms.snapshot().rows;
        pending
            .touched
            .extend(rows.iter().map(|row| row.room_id.clone()));
    }
    session.calls.rooms_changed(match pending.lagged {
        true => pending.touched.clone(),
        false => pending.state.union(&pending.calls).cloned().collect(),
    });
    session.call_log.changed(LogChange {
        events: std::mem::take(&mut pending.call_events),
        state: pending.state.clone(),
        gone: std::mem::take(&mut pending.gone),
        all: pending.lagged,
        marked: false,
    });
    tell_details(account, session, pending.state).await;
    let spaces = session.rooms.any_space(pending.touched.clone()).await;
    if pending.removed || !matches!(spaces, Ok(false)) {
        publish_space_list(account, session).await;
    }
    publish_space_room_lists(account, session, &pending.touched).await;
    publish_knock_requests(account, session, &pending.touched).await;
}

/// An open room details page reloads when sync changes the state of its room:
/// the profile, the member count, or the power levels that decide what may be
/// edited.
async fn tell_details(account: &Account, session: &Session, rooms: BTreeSet<OwnedRoomId>) {
    let memberships = session.rooms.memberships(rooms.into_iter().collect()).await;
    let memberships = match memberships {
        Ok(memberships) => memberships,
        Err(error) => {
            eprintln!("meteor: telling of changed rooms failed: {error}");
            return;
        }
    };
    let joined = memberships
        .into_iter()
        .filter(|(_, membership)| *membership == MembershipState::Join);
    for (room_id, _) in joined {
        account.emit(AccountEvent::RoomDetailsChanged(room_id.to_string()));
    }
}

#[cfg(test)]
#[path = "room_changes_tests.rs"]
mod tests;
