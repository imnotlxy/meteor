//! Unread counts, worked out from the stored events. Everything that decides
//! them is read at the time of asking, so a change of the push rules, of the
//! user's name or of an event's decryption is one recount away from showing.
//! New messages don't take a recount: [`advance`] adds them to the counts.

use super::{
    account::AccountView,
    event_log::{Walked, effective_raw, effective_type, redaction_target, walk_newest_first},
    push::RoomPush,
    rules::RoomRules,
};
use meteor_store::{ReadTx, RoomRow as StoredRoom, StoreError, StoredEvent};
use ruma::{
    EventId, OwnedEventId, RoomId, UserId,
    events::{
        TimelineEventType,
        receipt::{ReceiptThread, ReceiptType},
        relation::RelationType,
    },
};
use std::{collections::BTreeSet, ops::ControlFlow};

/// A room's unread state.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct UnreadState {
    pub read_up_to: Option<OwnedEventId>,
    pub notification_count: u64,
    pub highlight_count: u64,
    pub unread_messages: u64,
    pub marked_unread: bool,
    /// What the user just read while its receipt is on its way: it counts at
    /// once, and until the server's receipt catches up.
    pub local_read_echo: Option<OwnedEventId>,
}

impl UnreadState {
    pub(crate) fn of(room: &StoredRoom) -> Self {
        Self {
            read_up_to: room.read_up_to.clone(),
            notification_count: room.notification_count,
            highlight_count: room.highlight_count,
            unread_messages: room.unread_messages,
            marked_unread: room.marked_unread,
            local_read_echo: room.local_read_echo.clone(),
        }
    }

    pub(crate) fn store_in(self, room: &mut StoredRoom) {
        room.read_up_to = self.read_up_to;
        room.notification_count = self.notification_count;
        room.highlight_count = self.highlight_count;
        room.unread_messages = self.unread_messages;
        room.marked_unread = self.marked_unread;
        room.local_read_echo = self.local_read_echo;
    }
}

/// Whether a receipt says something of the main timeline.
pub(crate) fn is_main_timeline_receipt(thread: &ReceiptThread, kind: &ReceiptType) -> bool {
    matches!(thread, ReceiptThread::Unthreaded | ReceiptThread::Main)
        && matches!(kind, ReceiptType::Read | ReceiptType::ReadPrivate)
}

/// A long list of thread receipts must not cost anything here, so these look
/// up the few rows that count by their key.
fn own_receipts(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    user_id: &UserId,
) -> Result<BTreeSet<OwnedEventId>, StoreError> {
    let mut read = BTreeSet::new();
    for kind in [ReceiptType::Read, ReceiptType::ReadPrivate] {
        for thread in [ReceiptThread::Unthreaded, ReceiptThread::Main] {
            read.extend(
                tx.receipt(room_id, &thread, &kind, user_id)?
                    .map(|receipt| receipt.event_id),
            );
        }
    }
    Ok(read)
}

/// The messages that can leave a room unread; reactions and the like do not.
fn is_message_like_unread(event_type: &TimelineEventType) -> bool {
    matches!(
        event_type,
        TimelineEventType::RoomMessage
            | TimelineEventType::RoomEncrypted
            | TimelineEventType::Sticker
            | TimelineEventType::Message
            | TimelineEventType::PollStart
            | TimelineEventType::UnstablePollStart
            | TimelineEventType::PollEnd
            | TimelineEventType::UnstablePollEnd
    )
}

/// One pass over what the user has not read yet.
#[derive(Default)]
pub(crate) struct UnreadWalk {
    pub(crate) read_up_to: Option<OwnedEventId>,
    pub(crate) notifications: u64,
    pub(crate) highlights: u64,
    pub(crate) messages: u64,
    /// Newest first; edits are listed as they are, see [`unread_mentions`].
    pub(crate) mentions: Vec<StoredEvent>,
}

/// Goes through events from the newest on, up to the newest event the user
/// provably read, which is the first one met that a receipt names or the user
/// sent. The order of the stored events decides, not the order the receipts
/// came in, so a receipt for an older event can't take back a newer one.
struct UnreadPass<'a> {
    confirmed: &'a BTreeSet<OwnedEventId>,
    echo: Option<&'a EventId>,
    redacted: BTreeSet<OwnedEventId>,
    push: &'a RoomPush<'a>,
    account: &'a AccountView,
    walk: UnreadWalk,
}

impl UnreadPass<'_> {
    /// Stops with the event that is provably read, if any.
    fn visit(&mut self, event: &StoredEvent) -> ControlFlow<Option<OwnedEventId>> {
        if self.confirmed.contains(&event.event_id) {
            return ControlFlow::Break(Some(event.event_id.clone()));
        }
        // An echo counts, but only a receipt may stay: the server may yet
        // refuse it, which gives the messages back.
        if self.echo == Some(event.event_id.as_ref()) {
            return ControlFlow::Break(None);
        }
        if event.sender == self.account.user_id && event.thread_root.is_none() {
            return ControlFlow::Break(Some(event.event_id.clone()));
        }
        if let Some(target) = redaction_target(event) {
            self.redacted.insert(target);
        }
        let hidden = event.thread_root.is_some()
            || self.redacted.contains(&event.event_id)
            || event.redacted
            || self.account.ignored.contains(&event.sender);
        if !hidden {
            self.walk.count(event, self.push);
        }
        ControlFlow::Continue(())
    }
}

fn confirmed_reads(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    account: &AccountView,
) -> Result<BTreeSet<OwnedEventId>, StoreError> {
    let mut confirmed = own_receipts(tx, &room.room_id, &account.user_id)?;
    confirmed.extend(room.read_up_to.clone());
    Ok(confirmed)
}

/// With no read event stored all the stored events count, which only happens
/// to what came in behind a first history that had none, see [`start`].
pub(crate) fn walk_unread(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    push: &RoomPush<'_>,
    account: &AccountView,
) -> Result<UnreadWalk, StoreError> {
    let confirmed = confirmed_reads(tx, room, account)?;
    let mut pass = UnreadPass {
        confirmed: &confirmed,
        echo: room.local_read_echo.as_deref(),
        redacted: BTreeSet::new(),
        push,
        account,
        walk: UnreadWalk::default(),
    };
    let stopped = walk_newest_first(tx, &room.room_id, |event| Ok(pass.visit(event)))?;
    let mut walk = pass.walk;
    if let Walked::Stopped(read_up_to) = stopped {
        walk.read_up_to = read_up_to;
    }
    Ok(walk)
}

impl UnreadWalk {
    fn count(&mut self, event: &StoredEvent, push: &RoomPush<'_>) {
        let verdict = push.verdict(effective_raw(event));
        let is_edit = event.rel_type == Some(RelationType::Replacement);
        if !is_edit && is_message_like_unread(&effective_type(event)) {
            self.messages += 1;
        }
        self.notifications += u64::from(verdict.notifies);
        self.highlights += u64::from(verdict.highlights);
        if verdict.highlights {
            self.mentions.push(event.clone());
        }
    }
}

/// The room's unread state as of now.
pub(crate) fn recount(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    push: &RoomPush<'_>,
    account: &AccountView,
) -> Result<UnreadState, StoreError> {
    let walk = walk_unread(tx, room, push, account)?;
    let local_read_echo = settled_echo(tx, room, &walk, account)?;
    Ok(UnreadState {
        read_up_to: walk.read_up_to.or_else(|| room.read_up_to.clone()),
        notification_count: walk.notifications,
        highlight_count: walk.highlights,
        unread_messages: walk.messages,
        marked_unread: room.marked_unread,
        local_read_echo,
    })
}

/// The unread state of a room whose first history just came in, with `newest`
/// its newest event. A receipt among those events says where the user stopped.
/// Without one nothing says what they have seen, and how much history comes
/// along is up to the server and the request, so counting it would make up a
/// number that changes with each window: everything so far counts as read,
/// and only what comes in from here on is unread. Going by the receipt alone,
/// as messages of the user say nothing of what came after them here.
pub(crate) fn start(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    newest: &EventId,
    push: &RoomPush<'_>,
    account: &AccountView,
) -> Result<UnreadState, StoreError> {
    for read in own_receipts(tx, &room.room_id, &account.user_id)? {
        if tx.event_position(&room.room_id, &read)?.is_some() {
            return recount(tx, room, push, account);
        }
    }
    Ok(UnreadState {
        read_up_to: Some(newest.to_owned()),
        marked_unread: room.marked_unread,
        ..UnreadState::default()
    })
}

/// The unread state with `fresh` added behind what is counted, oldest first.
/// Only as good as nothing older changed: none of `fresh` may be a redaction.
/// A receipt or a message of the user among them starts the count over from
/// there, as a recount would, and an echo waiting to settle takes one, which
/// ends at that echo.
pub(crate) fn advance(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    fresh: &[StoredEvent],
    push: &RoomPush<'_>,
    account: &AccountView,
) -> Result<UnreadState, StoreError> {
    if room.local_read_echo.is_some() {
        return recount(tx, room, push, account);
    }
    let confirmed = confirmed_reads(tx, room, account)?;
    let mut pass = UnreadPass {
        confirmed: &confirmed,
        echo: None,
        redacted: BTreeSet::new(),
        push,
        account,
        walk: UnreadWalk::default(),
    };
    let read_up_to = fresh
        .iter()
        .rev()
        .find_map(|event| match pass.visit(event) {
            ControlFlow::Break(read) => Some(read),
            ControlFlow::Continue(()) => None,
        })
        .flatten();
    let walk = pass.walk;
    let earlier = if read_up_to.is_some() {
        UnreadWalk::default()
    } else {
        UnreadWalk {
            notifications: room.notification_count,
            highlights: room.highlight_count,
            messages: room.unread_messages,
            ..UnreadWalk::default()
        }
    };
    Ok(UnreadState {
        read_up_to: read_up_to.or_else(|| room.read_up_to.clone()),
        notification_count: earlier.notifications + walk.notifications,
        highlight_count: earlier.highlights + walk.highlights,
        unread_messages: earlier.messages + walk.messages,
        marked_unread: room.marked_unread,
        local_read_echo: None,
    })
}

/// An echo stands in for the server's receipt only until that one covers it.
/// One whose event is not stored yet has nothing to compare with and stays.
fn settled_echo(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    walk: &UnreadWalk,
    account: &AccountView,
) -> Result<Option<OwnedEventId>, StoreError> {
    let Some(echo) = &room.local_read_echo else {
        return Ok(None);
    };
    let room_id = room.room_id.as_ref();
    let receipt_arrived = own_receipts(tx, room_id, &account.user_id)?.contains(echo);
    let passed = walk.read_up_to.as_ref().is_some_and(|read| read != echo);
    let stored = tx.event_position(room_id, echo)?.is_some();
    Ok((!receipt_arrived && !(passed && stored)).then(|| echo.clone()))
}

/// The messages holding the room's unread mentions, oldest first, so the
/// room's view can lead the user to each. They are picked by the same walk
/// as the count. An edit that adds a mention shows on the message it
/// changed, so that message is listed in its place, once.
pub fn unread_mentions(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    rules: &RoomRules,
    user_id: &UserId,
) -> Result<Vec<OwnedEventId>, StoreError> {
    let Some(room) = tx.room(room_id)? else {
        return Ok(Vec::new());
    };
    let account = AccountView::read(tx, user_id)?;
    let push = RoomPush::of(tx, &room, &account)?;
    let walk = walk_unread(tx, &room, &push, &account)?;
    let mut targets: Vec<OwnedEventId> = Vec::new();
    for event in walk.mentions.iter().rev() {
        let target = if event.rel_type == Some(RelationType::Replacement) {
            let original = match &event.relates_to {
                Some(original_id) => tx.event(room_id, original_id)?,
                None => None,
            };
            original
                .filter(|original| rules.edit_applies(original, event))
                .map(|original| original.event_id)
        } else {
            Some(event.event_id.clone())
        };
        if let Some(target) = target.filter(|target| !targets.contains(target)) {
            targets.push(target);
        }
    }
    Ok(targets)
}
