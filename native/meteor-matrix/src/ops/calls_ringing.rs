//! The calls ringing for an account, told to Dart as `incoming_calls`
//! whenever the list changes; declining them; and ringing the others of a
//! room when this device starts its call. Answering is joining the call.
//!
//! Notifications are read from the room's recent timeline, which servers
//! without sticky events deliver them in alone, and from its sticky events,
//! which outlast a timeline that moved on or came limited.

use super::calls::{ask_offer, now};
use super::calls_keeper::message;
use super::calls_memberships::{MembershipLookups, look_up_memberships};
use super::calls_view::{OwnStatus, intent_data, read_stored_call, sticky_senders};
use super::support::{own_user, parse_room, session_of, store_failure};
use crate::accounts::{Account, AccountEvent};
use crate::rooms::account::AccountView;
use crate::rooms::effective_raw;
use crate::rooms::event_log::is_undecrypted;
use crate::rooms::event_log::walk_newest_first;
use crate::rooms::push::RoomPush;
use crate::rtc::{
    CallIntent, CallMembers, DECLINE_STICKY_DURATION, Join, NOTIFICATION_LIFETIME,
    NOTIFICATION_STICKY_DURATION, NotificationEvent, NotificationKind, RINGING_HORIZON,
    RTC_DECLINE, RTC_NOTIFICATION, Ringing, Rung, SentRing, Silence, StickyError, StickyMap,
    decline_content, decline_of, joined_membership, map_of, notification_content,
};
use crate::runtime::Session;
use meteor_dto::{ErrorCode, HubError, IncomingCallData, IncomingCallKindData, OwnCallStateData};
use meteor_store::{ReadTx, Store, StoreError};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, UInt,
    UserId,
    events::{AnyMessageLikeEventContent, AnySyncTimelineEvent, room::member::MembershipState},
    serde::Raw,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::ControlFlow,
    sync::{Arc, Mutex, PoisonError},
};

/// What was last told of the calls ringing for the account.
#[derive(Default)]
pub(crate) struct RingingCalls {
    /// `None` until worked out for every room once.
    told: tokio::sync::Mutex<Option<BTreeMap<OwnedRoomId, Told>>>,
    /// Notifications declined here whose decline may not be back yet, until
    /// they would expire.
    declined: Mutex<BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch>>,
    /// Notifications that rang when this device answered them, until they
    /// would expire: a join that fails, or that is hung up before its
    /// membership comes back, leaves nothing in the room that tells so.
    answered: Mutex<BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch>>,
    /// When this device first saw each notification, until it expires.
    first_seen: Mutex<BTreeMap<OwnedEventId, Seen>>,
    /// Whether the caller of each notification was seen in the call, and
    /// out of it since, until the notification expires.
    callers: Mutex<BTreeMap<OwnedEventId, CallerSeen>>,
    /// The notifications a push rang with before sync brought them, clear
    /// and as the server told of them then, until they expire: sync may be
    /// held up for as long as they ring, and what watches, answers or
    /// declines them goes by these.
    pushed: Mutex<BTreeMap<OwnedEventId, PushedRing>>,
    /// The memberships notifications rang for that the room didn't hold.
    pub(super) memberships: MembershipLookups,
    /// Counts the times the ringing was worked out, so that a watch on one
    /// call looks again then.
    worked_out: tokio::sync::watch::Sender<u64>,
}

#[derive(Clone, PartialEq, Eq)]
struct Told {
    call: IncomingCallData,
    /// When the room's ringing reads differently with nothing new arriving.
    next_change: MilliSecondsSinceUnixEpoch,
}

struct Seen {
    at: MilliSecondsSinceUnixEpoch,
    /// Forgetting it any sooner would let it ring as if it were new.
    expires_at: MilliSecondsSinceUnixEpoch,
}

struct CallerSeen {
    expires_at: MilliSecondsSinceUnixEpoch,
    left: bool,
}

struct PushedRing {
    room_id: OwnedRoomId,
    raw: Raw<AnySyncTimelineEvent>,
    expires_at: MilliSecondsSinceUnixEpoch,
}

impl RingingCalls {
    fn declined(
        &self,
    ) -> std::sync::MutexGuard<'_, BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch>> {
        self.declined.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn decline(&self, event_id: OwnedEventId, until: MilliSecondsSinceUnixEpoch) {
        self.declined().insert(event_id, until);
    }

    fn declined_now(&self, now: MilliSecondsSinceUnixEpoch) -> BTreeSet<OwnedEventId> {
        let mut declined = self.declined();
        declined.retain(|_, until| *until > now);
        declined.keys().cloned().collect()
    }

    fn answered(
        &self,
    ) -> std::sync::MutexGuard<'_, BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch>> {
        self.answered.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn answered_now(&self, now: MilliSecondsSinceUnixEpoch) -> BTreeSet<OwnedEventId> {
        let mut answered = self.answered();
        answered.retain(|_, until| *until > now);
        answered.keys().cloned().collect()
    }

    fn pushed(&self) -> std::sync::MutexGuard<'_, BTreeMap<OwnedEventId, PushedRing>> {
        self.pushed.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The notifications of `room_id` kept from pushes that may still ring.
    fn pushed_in(
        &self,
        room_id: &RoomId,
        now: MilliSecondsSinceUnixEpoch,
    ) -> Vec<Raw<AnySyncTimelineEvent>> {
        let mut pushed = self.pushed();
        pushed.retain(|_, ring| ring.expires_at > now);
        pushed
            .values()
            .filter(|ring| ring.room_id == room_id)
            .map(|ring| ring.raw.clone())
            .collect()
    }

    /// What only this device knows of `invites` of `room_id`.
    fn local(
        &self,
        session: &Session,
        room_id: &RoomId,
        invites: &RoomInvites,
        now: MilliSecondsSinceUnixEpoch,
    ) -> Local {
        Local {
            answering: is_answering(session, room_id),
            answered: self.answered_now(now),
            first_seen: self.seen(&invites.notifications, now),
            callers_left: self.callers_left(invites, now),
        }
    }

    /// The notifications of `invites` whose caller was seen in the call and
    /// out of it since, as far as this device saw.
    fn callers_left(
        &self,
        invites: &RoomInvites,
        now: MilliSecondsSinceUnixEpoch,
    ) -> BTreeSet<OwnedEventId> {
        let mut callers = self.callers.lock().unwrap_or_else(PoisonError::into_inner);
        callers.retain(|_, seen| seen.expires_at > now);
        for notification in &invites.notifications {
            let Some(invite) = &notification.invite else {
                continue;
            };
            if invite.expires_at <= now || invites.unreadable.contains(&notification.sender) {
                continue;
            }
            let in_call = invites
                .members
                .members
                .iter()
                .any(|member| member.user_id == notification.sender);
            match callers.get_mut(&notification.event_id) {
                None if in_call => {
                    let seen = CallerSeen {
                        expires_at: invite.expires_at,
                        left: false,
                    };
                    callers.insert(notification.event_id.clone(), seen);
                }
                Some(seen) if !in_call => seen.left = true,
                _ => {}
            }
        }
        callers
            .iter()
            .filter(|(_, seen)| seen.left)
            .map(|(event_id, _)| event_id.clone())
            .collect()
    }

    /// When each of `notifications` was first seen, which is now for those
    /// that weren't before.
    fn seen(
        &self,
        notifications: &[NotificationEvent],
        now: MilliSecondsSinceUnixEpoch,
    ) -> BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch> {
        let mut first_seen = self
            .first_seen
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        first_seen.retain(|_, seen| seen.expires_at > now);
        notifications
            .iter()
            .filter_map(|notification| {
                let expires_at = notification.invite.as_ref()?.expires_at;
                if expires_at <= now {
                    return None;
                }
                let seen = first_seen
                    .entry(notification.event_id.clone())
                    .or_insert(Seen {
                        at: now,
                        expires_at,
                    });
                Some((notification.event_id.clone(), seen.at))
            })
            .collect()
    }

    /// When the earliest of the calls told of reads differently by itself.
    pub(crate) async fn next_change(&self) -> Option<MilliSecondsSinceUnixEpoch> {
        self.told
            .lock()
            .await
            .as_ref()?
            .values()
            .map(|told| told.next_change)
            .min()
    }

    /// Changes each time the ringing was worked out anew.
    pub(crate) fn worked_out(&self) -> tokio::sync::watch::Receiver<u64> {
        self.worked_out.subscribe()
    }

    /// The rooms ringing as last told.
    pub(crate) async fn ringing_rooms(&self) -> BTreeSet<OwnedRoomId> {
        self.told
            .lock()
            .await
            .as_ref()
            .map(|told| told.keys().cloned().collect())
            .unwrap_or_default()
    }
}

/// The notifications and own declines of a room's recent timeline. A
/// redacted notification is in it as one that rings nobody, and redacting a
/// sticky event takes it out of the sticky events.
#[derive(Default)]
struct StoredNotifications {
    notifications: Vec<NotificationEvent>,
    declined: BTreeSet<OwnedEventId>,
    /// The notifications the account's push rules notify of.
    push_notified: BTreeSet<OwnedEventId>,
    joins: BTreeMap<OwnedEventId, Option<Join>>,
}

impl StoredNotifications {
    fn add(&mut self, raw: &Raw<AnySyncTimelineEvent>, push: &RoomPush<'_>, own_user_id: &UserId) {
        if let Some(notification) = NotificationEvent::parse(raw) {
            if self
                .notifications
                .iter()
                .any(|known| known.event_id == notification.event_id)
            {
                return;
            }
            if push.verdict(raw).notifies {
                self.push_notified.insert(notification.event_id.clone());
            }
            self.notifications.push(notification);
        } else if let Some((sender, target)) = decline_of(raw)
            && sender == own_user_id
        {
            self.declined.insert(target);
        } else if let Some((event_id, join)) = joined_membership(raw) {
            self.joins.insert(event_id, Some(join));
        }
    }
}

fn since(now: MilliSecondsSinceUnixEpoch) -> MilliSecondsSinceUnixEpoch {
    let horizon = u64::try_from(RINGING_HORIZON.as_millis()).unwrap_or(u64::MAX);
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(
        u64::from(now.0).saturating_sub(horizon),
    ))
}

/// What a room tells of its notifications, read from the store alone, so
/// that whatever has the store, like a notification process, reads the
/// same.
struct RoomInvites {
    notifications: Vec<NotificationEvent>,
    declined: BTreeSet<OwnedEventId>,
    push_notified: BTreeSet<OwnedEventId>,
    members: CallMembers,
    joins: BTreeMap<OwnedEventId, Option<Join>>,
    unreadable: BTreeSet<OwnedUserId>,
    own_activity: Vec<MilliSecondsSinceUnixEpoch>,
    /// The notifications of pushes that neither came in by sync nor had
    /// their caller join or leave the call since, as far as sync told.
    ahead_of_sync: BTreeSet<OwnedEventId>,
    room_notifiers: BTreeSet<OwnedUserId>,
    direct: bool,
    /// When the members or the sticky events may read differently.
    next_change: Option<MilliSecondsSinceUnixEpoch>,
}

/// What only this device knows of a room's notifications.
#[derive(Default)]
struct Local {
    answering: bool,
    answered: BTreeSet<OwnedEventId>,
    first_seen: BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch>,
    callers_left: BTreeSet<OwnedEventId>,
}

/// Events the store may not hold that count among a room's all the same.
#[derive(Default)]
struct Beside<'a> {
    /// What the store may hold only encrypted, read as if stored.
    arrived: &'a [Raw<AnySyncTimelineEvent>],
    /// Notifications a push told of, which the sync filling the store may
    /// not have caught up with.
    pushed: &'a [Raw<AnySyncTimelineEvent>],
}

/// `None` for a room without notifications, or that the user isn't in.
fn read_room_invites(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    own_user_id: &UserId,
    now: MilliSecondsSinceUnixEpoch,
    beside: Beside<'_>,
) -> Result<Option<RoomInvites>, StoreError> {
    let Some(room) = tx
        .room(room_id)?
        .filter(|room| room.membership == MembershipState::Join)
    else {
        return Ok(None);
    };
    let account = AccountView::read(tx, own_user_id)?;
    let push = RoomPush::of(tx, &room, &account)?;
    let mut stored = StoredNotifications::default();
    let since = since(now);
    walk_newest_first(tx, room_id, |event| {
        if event.ts < since {
            return Ok(ControlFlow::Break(()));
        }
        stored.add(effective_raw(event), &push, own_user_id);
        Ok(ControlFlow::Continue(()))
    })?;
    let sticky = map_of(tx.sticky_events(room_id, now)?, now);
    for entry in sticky.entries.values() {
        stored.add(&entry.raw, &push, own_user_id);
    }
    for arrived in beside.arrived {
        stored.add(arrived, &push, own_user_id);
    }
    let synced: BTreeSet<OwnedEventId> = stored
        .notifications
        .iter()
        .map(|notification| notification.event_id.clone())
        .collect();
    for pushed in beside.pushed {
        stored.add(pushed, &push, own_user_id);
    }
    let StoredNotifications {
        notifications,
        declined,
        push_notified,
        mut joins,
    } = stored;
    if notifications.is_empty() {
        return Ok(None);
    }
    for rang_for in notifications.iter().filter_map(|n| n.membership.as_ref()) {
        if joins.contains_key(rang_for) {
            continue;
        }
        if let Some(fetched) = tx.event(room_id, rang_for)?
            && !is_undecrypted(&fetched)
        {
            let join = joined_membership(effective_raw(&fetched)).map(|(_, join)| join);
            joins.insert(rang_for.clone(), join);
        }
    }
    let call = read_stored_call(tx, room_id, &sticky_senders(&sticky))?;
    let own_activity = call.activity_of(&sticky, own_user_id);
    let ahead_of_sync = notifications
        .iter()
        .filter(|notification| !synced.contains(&notification.event_id))
        .filter(|notification| {
            let sent = notification.origin_server_ts;
            let callers = call.activity_of(&sticky, &notification.sender);
            !callers.iter().any(|at| *at >= sent)
        })
        .map(|notification| notification.event_id.clone())
        .collect();
    let room_notifiers = notifications
        .iter()
        .map(|notification| &notification.sender)
        .filter(|sender| call.may_notify_room(sender))
        .cloned()
        .collect();
    let direct = account.direct_targets(room_id).is_some();
    let members = call.at(&sticky, now, own_user_id).members;
    let next_change = [sticky.next_expiry, members.next_expiry]
        .into_iter()
        .flatten()
        .min();
    Ok(Some(RoomInvites {
        notifications,
        declined,
        push_notified,
        members,
        joins,
        unreadable: sticky.undecrypted_senders,
        own_activity,
        ahead_of_sync,
        room_notifiers,
        direct,
        next_change,
    }))
}

impl RoomInvites {
    fn rung<'a>(
        &'a self,
        own_user_id: &'a UserId,
        local: &'a Local,
        now: MilliSecondsSinceUnixEpoch,
    ) -> Rung<'a> {
        Rung {
            notifications: &self.notifications,
            declined: &self.declined,
            push_notified: &self.push_notified,
            members: &self.members,
            joins: &self.joins,
            callers_left: &local.callers_left,
            unreadable: &self.unreadable,
            own_activity: &self.own_activity,
            ahead_of_sync: &self.ahead_of_sync,
            own_user_id,
            room_notifiers: &self.room_notifiers,
            direct: self.direct,
            first_seen: &local.first_seen,
            answering: local.answering,
            answered_here: &local.answered,
            now,
        }
    }
}

/// The call the notification `event` of `room_id` rings, as far as `store`
/// tells: a notification shows what would ring, and nothing else.
pub(crate) async fn notification_ringing(
    store: &Store,
    room_id: &RoomId,
    own_user_id: &UserId,
    event: &Raw<AnySyncTimelineEvent>,
) -> Result<Option<IncomingCallData>, StoreError> {
    let now = now();
    let (room, own, event) = (room_id.to_owned(), own_user_id.to_owned(), event.clone());
    store
        .read(move |tx| notification_ringing_in(tx, &room, &own, &event, now))
        .await
}

/// How the notification `event` of `room_id` rings, as `tx` tells: the
/// room's latest message, which the alerts of the call tell of instead.
pub(crate) fn ringing_kind(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    own_user_id: &UserId,
    event: &Raw<AnySyncTimelineEvent>,
    now: MilliSecondsSinceUnixEpoch,
) -> Result<Option<IncomingCallKindData>, StoreError> {
    Ok(notification_ringing_in(tx, room_id, own_user_id, event, now)?.map(|call| call.kind))
}

/// [`notification_ringing`] as `tx` tells. What only this device knows
/// plays no part: whatever reads the store reads the same.
pub(crate) fn notification_ringing_in(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    own_user_id: &UserId,
    event: &Raw<AnySyncTimelineEvent>,
    now: MilliSecondsSinceUnixEpoch,
) -> Result<Option<IncomingCallData>, StoreError> {
    let Some(notification) = NotificationEvent::parse(event) else {
        return Ok(None);
    };
    let beside = Beside {
        arrived: std::slice::from_ref(event),
        ..Beside::default()
    };
    let invites = read_room_invites(tx, room_id, own_user_id, now, beside)?;
    Ok(invites.and_then(|invites| {
        invites
            .rung(own_user_id, &Local::default(), now)
            .active()
            .into_iter()
            .find(|ringing| ringing.event_id == notification.event_id)
            .map(|ringing| incoming_call(room_id, ringing))
    }))
}

/// How a notification that rang stands now.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum RingStatus {
    /// What tells of it has not come in yet.
    Unknown,
    /// It rings, and reads the same until `next_change` unless something
    /// comes in.
    Ringing {
        next_change: MilliSecondsSinceUnixEpoch,
    },
    Silenced(Silence),
}

/// Where `event_id` of `room_id` stands as `store` tells, with `arrived`
/// read as if stored: what only this process could decrypt.
pub(crate) async fn ring_status_in(
    store: &Store,
    room_id: &RoomId,
    own_user_id: &UserId,
    event_id: &EventId,
    arrived: Vec<Raw<AnySyncTimelineEvent>>,
) -> Result<RingStatus, StoreError> {
    let now = now();
    let (room, own) = (room_id.to_owned(), own_user_id.to_owned());
    let invites = store
        .read(move |tx| {
            let beside = Beside {
                arrived: &arrived,
                ..Beside::default()
            };
            read_room_invites(tx, &room, &own, now, beside)
        })
        .await?;
    Ok(invites.map_or(RingStatus::Unknown, |invites| {
        status_of(&invites, own_user_id, &Local::default(), event_id, now)
    }))
}

/// Where `event_id` of `room_id` stands for the running session, which
/// knows what this device declined and whether it is answering.
pub(crate) async fn ring_status(
    session: &Session,
    room_id: &RoomId,
    own_user_id: &UserId,
    event_id: &EventId,
) -> Result<RingStatus, StoreError> {
    let now = now();
    let Some(invites) = invites_in(session, room_id, own_user_id, now).await? else {
        return Ok(RingStatus::Unknown);
    };
    let local = session.calls.ringing.local(session, room_id, &invites, now);
    Ok(status_of(&invites, own_user_id, &local, event_id, now))
}

fn status_of(
    invites: &RoomInvites,
    own_user_id: &UserId,
    local: &Local,
    event_id: &EventId,
    now: MilliSecondsSinceUnixEpoch,
) -> RingStatus {
    let rung = invites.rung(own_user_id, local, now);
    if let Some(silence) = rung.silenced(event_id) {
        return RingStatus::Silenced(silence);
    }
    match rung.active().into_iter().find(|r| r.event_id == event_id) {
        Some(ringing) => RingStatus::Ringing {
            next_change: invites
                .next_change
                .map_or(ringing.expires_at, |next| next.min(ringing.expires_at)),
        },
        None => RingStatus::Unknown,
    }
}

/// Keeps the notification `raw` of `room_id`, which a push told of and the
/// server said rings, for as long as it says it rings.
pub(crate) fn keep_pushed_ring(
    session: &Session,
    room_id: &RoomId,
    raw: &Raw<AnySyncTimelineEvent>,
) {
    let Some(notification) = NotificationEvent::parse(raw) else {
        return;
    };
    let Some(invite) = notification.invite else {
        return;
    };
    let ring = PushedRing {
        room_id: room_id.to_owned(),
        raw: raw.clone(),
        expires_at: invite.expires_at,
    };
    let ringing_calls = &session.calls.ringing;
    ringing_calls.pushed().insert(notification.event_id, ring);
}

/// The notification kept of the push of `event_id`, with when it stops
/// ringing by what it says itself.
pub(crate) fn pushed_ring(
    session: &Session,
    event_id: &EventId,
) -> Option<(Raw<AnySyncTimelineEvent>, MilliSecondsSinceUnixEpoch)> {
    let pushed = session.calls.ringing.pushed();
    let ring = pushed.get(event_id)?;
    Some((ring.raw.clone(), ring.expires_at))
}

/// Whether a join of `room_id` answers a ring that a push told of: the
/// server showed the caller in the call then, whatever sync told so far.
pub(crate) fn answers_pushed_ring(session: &Session, room_id: &RoomId) -> bool {
    let now = now();
    let ringing_calls = &session.calls.ringing;
    let answered = ringing_calls.answered_now(now);
    let pushed = ringing_calls.pushed();
    pushed.iter().any(|(event_id, ring)| {
        ring.room_id == room_id && ring.expires_at > now && answered.contains(event_id)
    })
}

/// Changes each time the session works out which calls ring.
pub(crate) fn ringing_worked_out(session: &Session) -> tokio::sync::watch::Receiver<u64> {
    session.calls.ringing.worked_out()
}

fn is_answering(session: &Session, room_id: &RoomId) -> bool {
    session.calls.own_status(room_id).is_some_and(|status| {
        matches!(
            status,
            OwnStatus {
                state: OwnCallStateData::Joining | OwnCallStateData::Joined,
                ..
            }
        )
    })
}

/// Who declined `notification` in `room_id`, as its recent timeline and
/// `sticky` tell. Declines come after what they decline, so the walk stops
/// at the notification.
pub(crate) async fn declines_of(
    session: &Session,
    room_id: &RoomId,
    notification: &EventId,
    sticky: &StickyMap,
) -> Result<BTreeSet<OwnedUserId>, StoreError> {
    let declined = |raw: &Raw<AnySyncTimelineEvent>| {
        decline_of(raw)
            .filter(|(_, target)| target == notification)
            .map(|(sender, _)| sender)
    };
    let mut decliners: BTreeSet<OwnedUserId> = sticky
        .entries
        .values()
        .filter_map(|entry| declined(&entry.raw))
        .collect();
    let since = since(now());
    let (room, target) = (room_id.to_owned(), notification.to_owned());
    let from_timeline = session
        .store
        .read(move |tx| {
            let mut senders = BTreeSet::new();
            walk_newest_first(tx, &room, |event| {
                if event.ts < since || event.event_id == target {
                    return Ok(ControlFlow::Break(()));
                }
                if let Some((sender, declined)) = decline_of(effective_raw(event))
                    && declined == target
                {
                    senders.insert(sender);
                }
                Ok(ControlFlow::Continue(()))
            })?;
            Ok(senders)
        })
        .await?;
    decliners.extend(from_timeline);
    Ok(decliners)
}

/// The call ringing in `room_id`, if any, looking up what the memberships
/// it rang for are when the room doesn't tell.
async fn ringing_in(
    account: &Account,
    session: &Arc<Session>,
    room_id: &RoomId,
    own_user_id: &UserId,
) -> Result<Option<Told>, HubError> {
    let now = now();
    let Some(invites) = invites_in(session, room_id, own_user_id, now)
        .await
        .map_err(store_failure)?
    else {
        let none = (BTreeMap::new(), BTreeSet::new());
        look_up_memberships(account, session, room_id, &none.0, &none.1, now);
        return Ok(None);
    };
    let local = session.calls.ringing.local(session, room_id, &invites, now);
    let rung = invites.rung(own_user_id, &local, now);
    let references = rang_for(&invites.notifications, now);
    look_up_memberships(
        account,
        session,
        room_id,
        &references,
        &rung.unresolved(),
        now,
    );
    Ok(rung.ringing().map(|ringing| {
        let next_change = invites
            .next_change
            .map_or(ringing.expires_at, |next| next.min(ringing.expires_at));
        Told {
            call: incoming_call(room_id, ringing),
            next_change,
        }
    }))
}

/// The memberships that notifications which may still ring rang for, with
/// when the last of those expires.
fn rang_for(
    notifications: &[NotificationEvent],
    now: MilliSecondsSinceUnixEpoch,
) -> BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch> {
    let mut rang_for = BTreeMap::new();
    for notification in notifications {
        let (Some(membership), Some(invite)) = (&notification.membership, &notification.invite)
        else {
            continue;
        };
        if invite.expires_at > now {
            let until = rang_for
                .entry(membership.clone())
                .or_insert(invite.expires_at);
            *until = (*until).max(invite.expires_at);
        }
    }
    rang_for
}

fn incoming_call(room_id: &RoomId, ringing: Ringing) -> IncomingCallData {
    IncomingCallData {
        room_id: room_id.to_string(),
        event_id: ringing.event_id.to_string(),
        caller: ringing.sender.to_string(),
        kind: match ringing.kind {
            NotificationKind::Ring => IncomingCallKindData::Ring,
            NotificationKind::Notification => IncomingCallKindData::Notification,
        },
        intent: ringing.intent.map(intent_data),
        expires_at_millis: u64::from(ringing.expires_at.0),
    }
}

fn listed(told: &BTreeMap<OwnedRoomId, Told>) -> Vec<IncomingCallData> {
    told.values().map(|told| told.call.clone()).collect()
}

/// Works out the calls ringing in `rooms`, or in every room for `None` and
/// the first time, and tells of the list when it changed.
pub(crate) async fn publish_incoming_calls(
    account: &Account,
    session: &Arc<Session>,
    rooms: Option<&BTreeSet<OwnedRoomId>>,
) -> Result<Vec<IncomingCallData>, HubError> {
    let own_user_id = own_user(session)?;
    let mut told = session.calls.ringing.told.lock().await;
    let first = told.is_none();
    let due: BTreeSet<OwnedRoomId> = match (rooms, first) {
        (Some(rooms), false) => rooms.clone(),
        _ => session
            .rooms
            .snapshot()
            .rows
            .iter()
            .map(|row| row.room_id.clone())
            .collect(),
    };
    let mut next = told.clone().unwrap_or_default();
    for room_id in due {
        match ringing_in(account, session, &room_id, &own_user_id).await {
            Ok(Some(ringing)) => {
                next.insert(room_id, ringing);
            }
            Ok(None) => {
                next.remove(&room_id);
            }
            Err(error) => {
                eprintln!(
                    "meteor: working out whether a call rings in {room_id} failed: {}",
                    error.message
                );
            }
        }
    }
    let calls = listed(&next);
    let changed = told
        .as_ref()
        .map_or(!calls.is_empty(), |told| listed(told) != calls);
    *told = Some(next);
    drop(told);
    session
        .calls
        .ringing
        .worked_out
        .send_modify(|count| *count = count.wrapping_add(1));
    if changed {
        account.emit(AccountEvent::IncomingCalls(calls.clone()));
    }
    Ok(calls)
}

/// The calls ringing now; changes arrive as `incoming_calls` events.
pub async fn incoming_calls(account: &Arc<Account>) -> Result<Vec<IncomingCallData>, HubError> {
    let session = session_of(account)?;
    let known = session.calls.ringing.told.lock().await.as_ref().map(listed);
    match known {
        Some(calls) => Ok(calls),
        None => publish_incoming_calls(account, &session, None).await,
    }
}

/// Takes the calls ringing in `room_id` as answered here, so that they don't
/// ring again whatever becomes of the join this device starts now.
pub(crate) async fn answer_ringing(session: &Session, room_id: &RoomId) -> Result<(), HubError> {
    let own_user_id = own_user(session)?;
    let now = now();
    let Some(invites) = invites_in(session, room_id, &own_user_id, now)
        .await
        .map_err(store_failure)?
    else {
        return Ok(());
    };
    let ringing_calls = &session.calls.ringing;
    let local = ringing_calls.local(session, room_id, &invites, now);
    let active = invites.rung(&own_user_id, &local, now).active();
    ringing_calls.answered().extend(
        active
            .into_iter()
            .map(|ringing| (ringing.event_id, ringing.expires_at)),
    );
    Ok(())
}

/// The notifications of `room_id` with those its pushes told of, what this
/// device declined and the memberships it looked up.
async fn invites_in(
    session: &Session,
    room_id: &RoomId,
    own_user_id: &UserId,
    now: MilliSecondsSinceUnixEpoch,
) -> Result<Option<RoomInvites>, StoreError> {
    let (room, own) = (room_id.to_owned(), own_user_id.to_owned());
    let ringing_calls = &session.calls.ringing;
    let pushed = ringing_calls.pushed_in(room_id, now);
    let invites = session
        .store
        .read(move |tx| {
            let beside = Beside {
                pushed: &pushed,
                ..Beside::default()
            };
            read_room_invites(tx, &room, &own, now, beside)
        })
        .await?;
    Ok(invites.map(|mut invites| {
        invites.declined.extend(ringing_calls.declined_now(now));
        for (event_id, join) in ringing_calls.memberships.gone(now) {
            invites.joins.entry(event_id).or_insert(join);
        }
        invites
    }))
}

/// Answers the call `event_id` rang in the room with: it rings no more on
/// this device from the moment the user answered, whatever becomes of the
/// join that follows once the microphone is settled. Returns whether it
/// would still ring had it not been answered, which a caller that hung up
/// in the meantime ends. A ring that sync has not told of is asked of the
/// server: sync being behind is no sign of a caller that hung up.
pub async fn answer_call(
    account: &Arc<Account>,
    room_id: &str,
    event_id: &str,
) -> Result<bool, HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let notification =
        EventId::parse(event_id).map_err(|_| HubError::invalid("Invalid event ID"))?;
    let own_user_id = own_user(&session)?;
    let now = now();
    let invites = invites_in(&session, &room, &own_user_id, now)
        .await
        .map_err(store_failure)?;
    let ringing_calls = &session.calls.ringing;
    let status = invites.map_or(RingStatus::Unknown, |invites| {
        let mut local = ringing_calls.local(&session, &room, &invites, now);
        local.answering = false;
        local.answered.remove(&notification);
        let rung = invites.rung(&own_user_id, &local, now);
        let ringing = rung
            .active()
            .into_iter()
            .find(|r| r.event_id == notification);
        match ringing {
            Some(ringing) => RingStatus::Ringing {
                next_change: ringing.expires_at,
            },
            None => rung
                .silenced(&notification)
                .map_or(RingStatus::Unknown, RingStatus::Silenced),
        }
    });
    let (rings, until) = match status {
        RingStatus::Ringing { next_change } => (true, Some(next_change)),
        RingStatus::Silenced(_) => (false, None),
        RingStatus::Unknown => {
            let rings =
                crate::notify::rings_at_server(account, &session, &room, &notification).await;
            let kept = pushed_ring(&session, &notification);
            (rings, kept.map(|(_, expires_at)| expires_at))
        }
    };
    let until = until.unwrap_or_else(|| {
        let horizon = u64::try_from(RINGING_HORIZON.as_millis()).unwrap_or(u64::MAX);
        MilliSecondsSinceUnixEpoch(UInt::new_saturating(
            u64::from(now.0).saturating_add(horizon),
        ))
    });
    session
        .calls
        .ringing
        .answered()
        .insert(notification.clone(), until);
    session.calls.rooms_changed(BTreeSet::from([room]));
    Ok(rings)
}

/// Declines the call `event_id` rang in the room with, on every device of
/// the account and for the caller.
pub async fn decline_call(
    account: &Arc<Account>,
    room_id: &str,
    event_id: &str,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let notification =
        EventId::parse(event_id).map_err(|_| HubError::invalid("Invalid event ID"))?;
    decline_in(&session, &room, &notification).await
}

/// [`decline_call`] with the session at hand.
pub(crate) async fn decline_in(
    session: &Session,
    room: &RoomId,
    notification: &EventId,
) -> Result<(), HubError> {
    let until = MilliSecondsSinceUnixEpoch(UInt::new_saturating(
        u64::from(now().0)
            .saturating_add(u64::try_from(DECLINE_STICKY_DURATION.as_millis()).unwrap_or(u64::MAX)),
    ));
    session
        .calls
        .ringing
        .decline(notification.to_owned(), until);
    session
        .calls
        .rooms_changed(BTreeSet::from([room.to_owned()]));
    let content = message(decline_content(notification))?;
    send(session, room, RTC_DECLINE, content, DECLINE_STICKY_DURATION)
        .await
        .map(|_| ())
        .map_err(|error| sticky_failure(error, "Failed to decline the call"))
}

/// Sends sticky for `duration` where the server makes events sticky, as an
/// ordinary event elsewhere.
async fn send(
    session: &Session,
    room_id: &RoomId,
    event_type: &str,
    content: Raw<AnyMessageLikeEventContent>,
    duration: std::time::Duration,
) -> Result<OwnedEventId, StickyError> {
    if session.calls.capabilities().is_none()
        && let Err(error) = ask_offer(session).await
    {
        eprintln!("meteor: asking what the server offers calls failed: {error}");
    }
    let sticky = session
        .calls
        .capabilities()
        .is_some_and(|capabilities| capabilities.sticky);
    if !sticky {
        return session
            .rtc
            .sticky
            .send_plain(room_id, event_type, content)
            .await;
    }
    match session
        .rtc
        .sticky
        .send(room_id, event_type, content, duration)
        .await
    {
        Err(StickyError::NotHonoured(event_id)) => Ok(event_id),
        other => other,
    }
}

fn sticky_failure(error: StickyError, context: &str) -> HubError {
    match error {
        StickyError::Net(error) => error.to_hub(context),
        other => HubError::new(ErrorCode::Server, format!("{context}: {other}")),
    }
}

/// Rings the others of the room into the call this device just started with
/// the membership `membership`: all of a direct chat, the rest by a
/// notification.
pub(crate) async fn ring_others(
    session: &Session,
    room_id: &RoomId,
    intent: CallIntent,
    membership: &EventId,
) -> Result<SentRing, HubError> {
    let own_user_id = own_user(session)?;
    let room = room_id.to_owned();
    let direct_with: Option<Vec<OwnedUserId>> = session
        .store
        .read(move |tx| {
            let view = AccountView::read(tx, &own_user_id)?;
            Ok(view.direct_targets(&room).map(|targets| {
                targets
                    .iter()
                    .filter(|user| **user != own_user_id)
                    .cloned()
                    .collect()
            }))
        })
        .await
        .map_err(store_failure)?;
    let (kind, mentioned) = match direct_with {
        Some(targets) => (NotificationKind::Ring, targets),
        None => (NotificationKind::Notification, Vec::new()),
    };
    let sent_at = now();
    let content = message(notification_content(
        kind, intent, membership, &mentioned, sent_at,
    ))?;
    let event_id = send(
        session,
        room_id,
        RTC_NOTIFICATION,
        content,
        NOTIFICATION_STICKY_DURATION,
    )
    .await
    .map_err(|error| sticky_failure(error, "Failed to ring the others into the call"))?;
    Ok(SentRing::of(
        event_id,
        mentioned,
        sent_at,
        NOTIFICATION_LIFETIME,
    ))
}

#[cfg(test)]
#[path = "calls_ringing_tests.rs"]
mod tests;
