//! Unread counts, worked out from the stored events. Everything that decides
//! them is read at the time of asking, so a change of the push rules, of the
//! user's name or of an event's decryption is one recount away from showing.
//! New messages don't take a recount: [`advance`] adds them to the counts.
//!
//! A room whose read marker the stored events don't lead to has nothing to
//! count from.
//!
//! The push rules can only judge an event once the user's own member event is
//! known, from the required state or `/members`. Some servers leave it out of
//! sync. What arrived before then stays a message that never notifies, however
//! much is known later: see `notifies_after` of the stored room.
//!
//! A redaction changes nothing of what the user was notified of until it is
//! read: the rules can't judge what it leaves, so a redacted event goes by
//! what they said before. It only stops being an unread message.

use super::{
    account::AccountView,
    event_log::{Walked, effective_raw, redaction_target, stored_facts, walk_newest_first},
    push::{RoomPush, Verdict},
    rules::RoomRules,
};
use meteor_rules::verdict::{Verdict as Reading, judge};
use meteor_store::{ReadTx, RoomRow as StoredRoom, StoreError, StoredEvent};
use ruma::{
    EventId, OwnedEventId, RoomId, UserId,
    events::{
        receipt::{ReceiptThread, ReceiptType},
        relation::RelationType,
    },
};
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::ControlFlow,
};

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

/// One pass over what the user has not read yet.
#[derive(Default)]
pub(crate) struct UnreadWalk {
    pub(crate) read_up_to: Option<OwnedEventId>,
    pub(crate) notifications: u64,
    pub(crate) highlights: u64,
    pub(crate) messages: u64,
    /// Newest first; edits are listed as they are, see [`unread_mentions`].
    pub(crate) mentions: Vec<StoredEvent>,
    /// The walk ended on what the user read.
    reached_read: bool,
    /// All from the newest event down to what the user read is stored.
    pub(crate) read_is_connected: bool,
}

/// Goes through events from the newest on, up to the newest event the user
/// provably read, which is the first one met that a receipt names or the user
/// sent. The order of the stored events decides, not the order the receipts
/// came in, so a receipt for an older event can't take back a newer one.
struct UnreadPass<'a> {
    confirmed: &'a BTreeSet<OwnedEventId>,
    echo: Option<&'a EventId>,
    floor: Option<&'a EventId>,
    notifies_after: Option<&'a EventId>,
    /// The walk went past `notifies_after`.
    silent: bool,
    redacted: BTreeSet<OwnedEventId>,
    push: &'a RoomPush<'a>,
    account: &'a AccountView,
    walk: UnreadWalk,
}

/// How the counts take an event the user has not read.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Counted {
    pub(crate) reading: Reading,
    /// What the rules say of it, where it adds to the room's notifications
    /// by them: `None` for what belongs to a thread, comes from someone
    /// ignored, is a reaction that can't be read, or came before the rules
    /// could judge.
    pub(crate) verdict: Option<Verdict>,
}

impl UnreadPass<'_> {
    /// Stops with the event that is provably read, if any.
    fn visit(&mut self, event: &StoredEvent) -> ControlFlow<Option<OwnedEventId>> {
        self.take(event).0
    }

    /// [`Self::visit`], with how the event counted unless it is read.
    fn take(
        &mut self,
        event: &StoredEvent,
    ) -> (ControlFlow<Option<OwnedEventId>>, Option<Counted>) {
        if self.confirmed.contains(&event.event_id) {
            self.walk.reached_read = true;
            return (ControlFlow::Break(Some(event.event_id.clone())), None);
        }
        // An echo counts, but only a receipt may stay: the server may yet
        // refuse it, which gives the messages back.
        if self.echo == Some(event.event_id.as_ref()) {
            self.walk.reached_read = true;
            return (ControlFlow::Break(None), None);
        }
        if event.sender == self.account.user_id && event.thread_root.is_none() {
            self.walk.reached_read = true;
            return (ControlFlow::Break(Some(event.event_id.clone())), None);
        }
        self.silent |= self.notifies_after == Some(event.event_id.as_ref());
        let redacts = redaction_target(event);
        let is_redaction = redacts.is_some();
        self.redacted.extend(redacts);
        let reading = judge(stored_facts(
            event,
            is_redaction,
            self.redacted.contains(&event.event_id),
            self.account.ignored.contains(&event.sender),
        ));
        let counts = !reading.in_thread && !reading.sender_ignored && !reading.is_unread_reaction();
        let verdict = counts
            .then(|| {
                self.walk
                    .count(event, &reading, (!self.silent).then_some(self.push))
            })
            .flatten();
        let counted = Some(Counted { reading, verdict });
        if self.floor == Some(event.event_id.as_ref()) {
            return (ControlFlow::Break(None), counted);
        }
        (ControlFlow::Continue(()), counted)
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

/// With no read event stored the count goes down to the room's floor.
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
        floor: room.unread_floor.as_deref(),
        notifies_after: room.notifies_after.as_deref(),
        silent: false,
        redacted: BTreeSet::new(),
        push,
        account,
        walk: UnreadWalk::default(),
    };
    let stopped = walk_newest_first(tx, &room.room_id, |event| Ok(pass.visit(event)))?;
    let mut walk = pass.walk;
    if let Walked::Stopped {
        stopped,
        history_missing,
    } = stopped
    {
        walk.read_up_to = stopped;
        walk.read_is_connected = walk.reached_read && !history_missing;
    }
    Ok(walk)
}

/// Goes through what the user has not read as the counts do, newest first,
/// handing `each` every event with what it counts for, until `each` has
/// what it looked for or the walk gets to what is read. Whoever tells of
/// single events asks here, so that an event is unread and notifies for
/// them exactly where it is and does for the room's counts.
pub(crate) fn walk_unread_events<B>(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    push: &RoomPush<'_>,
    account: &AccountView,
    mut each: impl FnMut(&StoredEvent, Counted) -> ControlFlow<B>,
) -> Result<Option<B>, StoreError> {
    let confirmed = confirmed_reads(tx, room, account)?;
    let mut pass = UnreadPass {
        confirmed: &confirmed,
        echo: room.local_read_echo.as_deref(),
        floor: room.unread_floor.as_deref(),
        notifies_after: room.notifies_after.as_deref(),
        silent: false,
        redacted: BTreeSet::new(),
        push,
        account,
        walk: UnreadWalk::default(),
    };
    let walked = walk_newest_first(tx, &room.room_id, |event| {
        let (flow, counted) = pass.take(event);
        if let Some(counted) = counted
            && let ControlFlow::Break(found) = each(event, counted)
        {
            return Ok(ControlFlow::Break(Some(found)));
        }
        Ok(match flow {
            ControlFlow::Break(_) => ControlFlow::Break(None),
            ControlFlow::Continue(()) => ControlFlow::Continue(()),
        })
    })?;
    Ok(match walked {
        Walked::Stopped { stopped, .. } => stopped,
        Walked::Finished { .. } => None,
    })
}

impl UnreadWalk {
    /// Without `push` the event only counts as a message. A message taken
    /// back is none, and nothing to lead the user to, but what the user was
    /// notified of stays counted until read. Returns what the rules said.
    fn count(
        &mut self,
        event: &StoredEvent,
        reading: &Reading,
        push: Option<&RoomPush<'_>>,
    ) -> Option<Verdict> {
        if reading.counts_as_message() {
            self.messages += 1;
        }
        let push = push?;
        let verdict = Verdict::kept_of(event).unwrap_or_else(|| push.verdict(effective_raw(event)));
        self.notifications += u64::from(verdict.notifies);
        self.highlights += u64::from(verdict.highlights);
        if verdict.highlights && !reading.redacted {
            self.mentions.push(event.clone());
        }
        Some(verdict)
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
        floor: None,
        notifies_after: room.notifies_after.as_deref(),
        silent: false,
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

/// How far a walk over events that read differently now had to go.
enum Rejudged {
    /// Down to the oldest of them, with nothing on the way deciding
    /// differently where the count ends.
    Newest,
    /// To where the count ends, as a recount goes.
    Whole(Option<OwnedEventId>),
    /// Where the count ends moved with what the events read as now.
    Elsewhere,
}

/// The unread state after stored events took in what decrypting them gave,
/// `counted` being these events as they were counted. Only as good as nothing
/// else changed since: then all older than the oldest of them count as they
/// did, and the walk ends there, adding what the events on its way count for
/// now in place of what they counted for. Whatever that does not hold for
/// takes the recount: an echo waiting to settle, as for [`advance`], or an
/// event the count now ends on or no longer does.
pub(crate) fn rejudge(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    counted: &[StoredEvent],
    push: &RoomPush<'_>,
    account: &AccountView,
) -> Result<UnreadState, StoreError> {
    if room.local_read_echo.is_some() {
        return recount(tx, room, push, account);
    }
    let confirmed = confirmed_reads(tx, room, account)?;
    let pass = || UnreadPass {
        confirmed: &confirmed,
        echo: None,
        floor: room.unread_floor.as_deref(),
        notifies_after: room.notifies_after.as_deref(),
        silent: false,
        redacted: BTreeSet::new(),
        push,
        account,
        walk: UnreadWalk::default(),
    };
    let (mut now, mut before) = (pass(), pass());
    // An event fetched on its own has no place in the timeline yet, and the
    // walk would look for it all the way down.
    let mut awaited: BTreeMap<&EventId, &StoredEvent> = BTreeMap::new();
    for event in counted {
        if tx.event_position(&room.room_id, &event.event_id)?.is_some() {
            // The first copy of an event is the one from before the write.
            awaited.entry(&event.event_id).or_insert(event);
        }
    }
    if awaited.is_empty() {
        return Ok(UnreadState::of(room));
    }
    let walked = walk_newest_first(tx, &room.room_id, |event| {
        let counted_as = awaited.remove::<EventId>(&event.event_id).unwrap_or(event);
        let flow = now.visit(event);
        if before.visit(counted_as) != flow {
            return Ok(ControlFlow::Break(Rejudged::Elsewhere));
        }
        Ok(match flow {
            ControlFlow::Break(read) => ControlFlow::Break(Rejudged::Whole(read)),
            ControlFlow::Continue(()) if awaited.is_empty() => ControlFlow::Break(Rejudged::Newest),
            ControlFlow::Continue(()) => ControlFlow::Continue(()),
        })
    })?;
    let (now, before) = (now.walk, before.walk);
    let whole = |read_up_to: Option<OwnedEventId>| UnreadState {
        read_up_to: read_up_to.or_else(|| room.read_up_to.clone()),
        notification_count: now.notifications,
        highlight_count: now.highlights,
        unread_messages: now.messages,
        marked_unread: room.marked_unread,
        local_read_echo: None,
    };
    let older = |stored: u64, counted: u64| stored.checked_sub(counted);
    match walked {
        Walked::Stopped {
            stopped: Rejudged::Newest,
            ..
        } => {
            let older = (
                older(room.notification_count, before.notifications),
                older(room.highlight_count, before.highlights),
                older(room.unread_messages, before.messages),
            );
            // Counts that hold less than these events counted for were not
            // counted from them.
            let (Some(notifications), Some(highlights), Some(messages)) = older else {
                return recount(tx, room, push, account);
            };
            Ok(UnreadState {
                read_up_to: room.read_up_to.clone(),
                notification_count: notifications + now.notifications,
                highlight_count: highlights + now.highlights,
                unread_messages: messages + now.messages,
                marked_unread: room.marked_unread,
                local_read_echo: None,
            })
        }
        Walked::Stopped {
            stopped: Rejudged::Whole(read),
            ..
        } => Ok(whole(read)),
        Walked::Stopped {
            stopped: Rejudged::Elsewhere,
            ..
        } => recount(tx, room, push, account),
        Walked::Finished { .. } => Ok(whole(None)),
    }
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
            // A message in a thread shows there rather than in the main view.
            original
                .filter(|original| original.thread_root.is_none() && !original.redacted)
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
