//! Where the user stands in a room, for telling the server how far they read.

use super::{
    RoomsModel,
    event_log::{Walked, walk_newest_first},
    marks,
};
use meteor_store::{PendingReadRow, ReadTx, RoomRow as StoredRoom, StoreError};
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId, events::room::member::MembershipState};
use std::{collections::BTreeSet, ops::ControlFlow};

/// The event a receipt for the whole room names, and what stands so far.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ReadPosition {
    /// `None` in a room without events of the main timeline.
    pub latest: Option<OwnedEventId>,
    pub read_up_to: Option<OwnedEventId>,
    pub local_read_echo: Option<OwnedEventId>,
}

impl ReadPosition {
    /// What a receipt still has to say. An event the user provably read needs
    /// none, be it by a receipt or by having sent it.
    pub fn unread_latest(&self) -> Option<&OwnedEventId> {
        self.latest
            .as_ref()
            .filter(|latest| self.read_up_to.as_ref() != Some(*latest))
    }
}

/// What the room's account data says of the mark.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct StoredMark {
    pub marked: bool,
    pub unstable_marked: bool,
}

/// A receipt of the main timeline may not name an event of a thread, so the
/// newest one outside the threads counts.
fn position_in(tx: &ReadTx<'_>, room: &StoredRoom) -> Result<ReadPosition, StoreError> {
    let walked = walk_newest_first(tx, &room.room_id, |event| {
        Ok(match event.thread_root {
            Some(_) => ControlFlow::Continue(()),
            None => ControlFlow::Break(event.event_id.clone()),
        })
    })?;
    Ok(ReadPosition {
        latest: match walked {
            Walked::Stopped { stopped, .. } => Some(stopped),
            Walked::Finished { .. } => None,
        },
        read_up_to: room.read_up_to.clone(),
        local_read_echo: room.local_read_echo.clone(),
    })
}

/// The newest stored event of those a read of the room names, `event_id`
/// among them. `None` if `event_id` itself is not stored.
fn newest_of_read_events(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    earlier: Option<&PendingReadRow>,
    event_id: &EventId,
) -> Result<Option<OwnedEventId>, StoreError> {
    if tx.event(&room.room_id, event_id)?.is_none() {
        return Ok(None);
    }
    let named = [
        room.read_up_to.as_deref(),
        room.local_read_echo.as_deref(),
        earlier.and_then(|read| read.event_id.as_deref()),
        Some(event_id),
    ];
    let walked = walk_newest_first(tx, &room.room_id, |event| {
        Ok(match named.contains(&Some(event.event_id.as_ref())) {
            true => ControlFlow::Break(event.event_id.clone()),
            false => ControlFlow::Continue(()),
        })
    })?;
    Ok(match walked {
        Walked::Stopped { stopped, .. } => Some(stopped),
        Walked::Finished { .. } => Some(event_id.to_owned()),
    })
}

impl RoomsModel {
    pub async fn read_position(&self, room_id: OwnedRoomId) -> Result<ReadPosition, StoreError> {
        self.store
            .read(move |tx| match tx.room(&room_id)? {
                Some(room) => position_in(tx, &room),
                None => Ok(ReadPosition::default()),
            })
            .await
    }

    /// The user read the room: it counts from here on, and what the server
    /// has to hear of that stays stored until it did. A read still waiting
    /// is replaced, as this one says more. `None` when there is nothing to
    /// tell.
    pub async fn begin_read(
        &self,
        room_id: &RoomId,
        receipt_type: String,
    ) -> Result<Option<PendingReadRow>, StoreError> {
        let stored_room = room_id.to_owned();
        let read = self
            .store
            .write_replayable(move |tx| {
                let Some(mut room) = tx.room(&stored_room)? else {
                    return Ok(None);
                };
                let earlier = tx.pending_read(&stored_room)?;
                let position = position_in(tx, &room)?;
                let event_id = position.unread_latest().cloned();
                let clears_mark = room.marked_unread
                    || marks::unstable_mark_is_set(tx, &stored_room)?
                    || earlier.as_ref().is_some_and(|read| read.clears_mark);
                if event_id.is_none() && !clears_mark {
                    tx.remove_pending_read(&stored_room)?;
                    return Ok(None);
                }
                let read = PendingReadRow {
                    room_id: stored_room.clone(),
                    event_id: event_id.clone(),
                    receipt_type,
                    clears_mark,
                    echo_before: match earlier {
                        Some(read) => read.echo_before,
                        None => position.local_read_echo,
                    },
                    sets_fully_read: false,
                };
                tx.put_pending_read(&read)?;
                if event_id.is_some() {
                    room.local_read_echo = event_id;
                    tx.put_room(&room)?;
                }
                Ok(Some(read))
            })
            .await?;
        if read.is_some() {
            self.refresh(BTreeSet::from([room_id.to_owned()])).await?;
        }
        Ok(read)
    }

    /// The user read the room up to `event_id`, which a notification showed.
    /// Sync may not have brought it yet, in which case nothing here can count
    /// as read before it does, and the server gets to hear of it all the same.
    /// `None` if the user is past it already, by a read stored or waiting.
    pub async fn begin_read_up_to(
        &self,
        room_id: &RoomId,
        event_id: OwnedEventId,
        receipt_type: String,
    ) -> Result<Option<PendingReadRow>, StoreError> {
        let stored_room = room_id.to_owned();
        let read = self
            .store
            .write_replayable(move |tx| {
                let Some(mut room) = tx.room(&stored_room)? else {
                    return Ok(None);
                };
                let earlier = tx.pending_read(&stored_room)?;
                let newest_named = newest_of_read_events(tx, &room, earlier.as_ref(), &event_id)?;
                let is_stored = newest_named.is_some();
                let is_past_the_rest = newest_named
                    .as_ref()
                    .is_none_or(|newest| *newest == event_id);
                if !is_past_the_rest {
                    return Ok(None);
                }
                let read = PendingReadRow {
                    room_id: stored_room.clone(),
                    event_id: Some(event_id.clone()),
                    receipt_type,
                    clears_mark: earlier.as_ref().is_some_and(|read| read.clears_mark),
                    echo_before: match earlier {
                        Some(read) => read.echo_before,
                        None => room.local_read_echo.clone(),
                    },
                    sets_fully_read: true,
                };
                tx.put_pending_read(&read)?;
                if is_stored {
                    room.local_read_echo = Some(event_id);
                    tx.put_room(&room)?;
                }
                Ok(Some(read))
            })
            .await?;
        if read.is_some() {
            self.refresh(BTreeSet::from([room_id.to_owned()])).await?;
        }
        Ok(read)
    }

    /// The server heard of the read.
    pub async fn finish_read(&self, room_id: &RoomId) -> Result<(), StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .write_replayable(move |tx| tx.remove_pending_read(&room_id))
            .await
    }

    pub async fn pending_read(
        &self,
        room_id: &RoomId,
    ) -> Result<Option<PendingReadRow>, StoreError> {
        let room_id = room_id.to_owned();
        self.store.read(move |tx| tx.pending_read(&room_id)).await
    }

    /// The rooms with a read or read progress to tell the server of. Rooms the
    /// user left need none, and one sent there would only fail again. Asked
    /// after every response of sync, and usually there is nothing, so this
    /// only reads unless something has to go.
    pub async fn rooms_with_pending_reads(&self) -> Result<Vec<OwnedRoomId>, StoreError> {
        let (joined, others) = self
            .store
            .read(|tx| {
                let reads = tx.pending_reads()?.into_iter().map(|read| read.room_id);
                let progress = tx.all_pending_read_progress()?.into_iter();
                let waiting: BTreeSet<_> = reads.chain(progress.map(|row| row.room_id)).collect();
                let mut joined = Vec::new();
                let mut others = Vec::new();
                for room_id in waiting {
                    let room = tx.room(&room_id)?;
                    if room.is_some_and(|room| room.membership == MembershipState::Join) {
                        joined.push(room_id);
                    } else {
                        others.push(room_id);
                    }
                }
                Ok((joined, others))
            })
            .await?;
        if !others.is_empty() {
            self.store
                .write_replayable(move |tx| {
                    others.iter().try_for_each(|room_id| {
                        tx.remove_pending_read(room_id)?;
                        tx.remove_pending_read_progress(room_id)
                    })
                })
                .await?;
        }
        Ok(joined)
    }

    /// The user marked the room unread after reading it, so what still waits
    /// must not clear that.
    pub async fn keep_mark_of_pending_read(&self, room_id: &RoomId) -> Result<(), StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .write_replayable(move |tx| {
                let Some(read) = tx.pending_read(&room_id)? else {
                    return Ok(());
                };
                match read.event_id {
                    Some(_) => tx.put_pending_read(&PendingReadRow {
                        clears_mark: false,
                        ..read
                    }),
                    None => tx.remove_pending_read(&room_id),
                }
            })
            .await
    }

    pub async fn stored_mark(&self, room_id: OwnedRoomId) -> Result<StoredMark, StoreError> {
        self.store
            .read(move |tx| {
                Ok(StoredMark {
                    marked: tx.room(&room_id)?.is_some_and(|room| room.marked_unread),
                    unstable_marked: marks::unstable_mark_is_set(tx, &room_id)?,
                })
            })
            .await
    }
}
