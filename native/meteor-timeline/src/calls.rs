//! The history of a room's calls, one item per call, drawn from the events
//! calls leave in the timeline: the memberships of the room's call slot,
//! sticky and as state, the notifications that rang others in, and their
//! declines. No call sends an event of its own.
//!
//! A call starts with the first membership when nobody is in the slot, or
//! with a notification that came before any membership, and ends when its
//! last member leaves. A member that never says it leaves is in until its
//! membership runs out: a state membership at its `expires`, a sticky one
//! when it stops being sticky. A membership is the one of its state key, as
//! whoever ends it, or of its sender's sticky key. One that comes back with
//! what renewals keep, the `created_ts` and `membershipID` of a state one or
//! the `member.id` of a sticky one, is back in the call it ran out of, as long
//! as no other call started since. Notifications belong to the call of the
//! membership they reference, else to the call going on when they were sent,
//! as do those that reference a state membership of an earlier call while
//! their sender is in the call going on with that same state membership;
//! declines to the call of what they decline, whenever they were sent.
//!
//! Events are taken in the order they were sent, whatever order they came
//! in, so a call reads the same once all its events are there: when history
//! brings the start of a call only shown from its middle so far, the item
//! moves to the start. A call whose last event leaves members in it is open:
//! whether it still goes on, only the room's live call can tell, as only it
//! knows the time.
//!
//! An event that changes takes the events after the last moment before it
//! nobody was in the call taken again, up to the first moment after it the
//! calls go on as they did, so that history and the events of a long call
//! take each of their events once, not all calls each time.

use meteor_rules::calls::{
    CallIntent, Invite, MembershipKind, NotificationKind, after, invite_of, is_decline_type,
    is_notification_type, millis, referenced_event, state_membership, sticky_duration,
    sticky_membership,
};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, UserId,
    events::room::power_levels::RoomPowerLevels, serde::JsonObject,
};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet, HashMap};

/// What one event says of the room's calls.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct CallFact {
    sender: OwnedUserId,
    at: MilliSecondsSinceUnixEpoch,
    kind: FactKind,
}

#[derive(Clone, Debug, PartialEq)]
enum FactKind {
    Join {
        member: MemberKey,
        renewed_as: Option<Renewal>,
        intent: Option<CallIntent>,
        until: MilliSecondsSinceUnixEpoch,
    },
    Leave {
        member: MemberKey,
    },
    /// `None` for a notification taken back, which says nothing of a call.
    Invite {
        invite: Option<Invite>,
        membership: Option<OwnedEventId>,
    },
    Decline {
        notification: OwnedEventId,
    },
}

/// Whose membership an event is of: a state one is its state key's, whoever
/// sends it, a sticky one its sender's under its sticky key.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct MemberKey {
    sticky_sender: Option<OwnedUserId>,
    kind: MembershipKind,
    key: String,
}

/// What every renewal of one membership repeats.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct Renewal {
    member: MemberKey,
    member_id: Option<String>,
    created: Option<MilliSecondsSinceUnixEpoch>,
}

/// Whether events of `event_type` may say something of calls.
pub fn is_call_type(event_type: &str) -> bool {
    meteor_rules::calls::is_member_type(event_type)
        || event_type == meteor_rules::calls::CALL_MEMBER
        || is_notification_type(event_type)
        || is_decline_type(event_type)
}

impl CallFact {
    /// `None` for an event that says nothing of the room's call.
    pub(crate) fn parse(event: &Value) -> Option<Self> {
        let event_type = event.get("type")?.as_str()?;
        let sender: OwnedUserId = event.get("sender")?.as_str()?.try_into().ok()?;
        let at =
            MilliSecondsSinceUnixEpoch(event.get("origin_server_ts")?.as_u64()?.try_into().ok()?);
        let empty = JsonObject::new();
        let content = event
            .get("content")
            .and_then(Value::as_object)
            .unwrap_or(&empty);
        let membership = match event.get("state_key").and_then(Value::as_str) {
            Some(state_key) => state_membership(event_type, &sender, state_key, content, at),
            None => sticky_membership(event_type, &sender, content, at),
        };
        let kind = if let Some(membership) = membership {
            let member = MemberKey {
                sticky_sender: (membership.kind == MembershipKind::Sticky).then(|| sender.clone()),
                kind: membership.kind,
                key: membership.key,
            };
            match membership.joined {
                Some(joined) => FactKind::Join {
                    renewed_as: match member.kind {
                        MembershipKind::State => Some(Renewal {
                            member: member.clone(),
                            member_id: joined.member_id,
                            created: Some(joined.joined_at),
                        }),
                        MembershipKind::Sticky => joined.member_id.map(|member_id| Renewal {
                            member: member.clone(),
                            member_id: Some(member_id),
                            created: None,
                        }),
                    },
                    member,
                    intent: joined.intent,
                    until: joined
                        .expires_at
                        .unwrap_or_else(|| after(u64::from(at.0), millis(sticky_duration(event)))),
                },
                None => FactKind::Leave { member },
            }
        } else if is_notification_type(event_type) {
            FactKind::Invite {
                invite: invite_of(content, at),
                membership: referenced_event(content),
            }
        } else if is_decline_type(event_type) {
            FactKind::Decline {
                notification: referenced_event(content)?,
            }
        } else {
            return None;
        };
        Some(Self { sender, at, kind })
    }
}

/// One call, as far as the events known tell.
#[derive(Clone, Debug, PartialEq)]
pub struct CallSession {
    /// The event the call shows at: the first of it.
    pub anchor: OwnedEventId,
    pub started_by: OwnedUserId,
    pub started_at: MilliSecondsSinceUnixEpoch,
    /// What the caller's notification or first membership asked for.
    pub intent: Option<CallIntent>,
    /// Everyone who was in it, in the order they first joined.
    pub participants: Vec<OwnedUserId>,
    /// In the order they were sent.
    pub invites: Vec<SessionInvite>,
    /// Who declined, by the notification they declined.
    pub declines: Vec<(OwnedUserId, OwnedEventId)>,
    /// When the last member left. `None` while members are in it, and for a
    /// call whose members ran out without saying they left.
    pub ended_at: Option<MilliSecondsSinceUnixEpoch>,
    /// The last call, which no later one followed and nobody left: it may be
    /// going on.
    pub is_open: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SessionInvite {
    pub event_id: OwnedEventId,
    pub sender: OwnedUserId,
    pub at: MilliSecondsSinceUnixEpoch,
    pub invite: Invite,
}

/// How a call went for the user.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CallOutcome {
    /// The user was in it, with someone, or nobody asked anyone in.
    Ended,
    /// It rang for the user, who was never in it and didn't decline.
    Missed,
    /// The user declined it and was never in it.
    DeclinedByUser,
    /// The user called, and the others declined: nobody else came.
    DeclinedByOthers,
    /// The user called and nobody else came or declined.
    NoAnswer,
}

/// Who may ring the whole room.
pub(crate) fn may_notify_room(power_levels: Option<&RoomPowerLevels>, sender: &UserId) -> bool {
    power_levels.is_some_and(|power_levels| power_levels.user_can_trigger_room_notification(sender))
}

impl CallSession {
    /// `direct` tells whether the room is a direct chat, where a
    /// notification that doesn't say how to tell of it rings.
    pub fn outcome(
        &self,
        own_user_id: &UserId,
        power_levels: Option<&RoomPowerLevels>,
        direct: bool,
    ) -> CallOutcome {
        let was_in = self.participants.iter().any(|user| user == own_user_id);
        let others_came = self.participants.iter().any(|user| user != own_user_id);
        if was_in {
            let others_declined = self.declines.iter().any(|(user, _)| user != own_user_id);
            let called = self
                .invites
                .iter()
                .any(|invite| invite.sender == own_user_id);
            return match (others_came, others_declined, called) {
                (true, _, _) | (false, false, false) => CallOutcome::Ended,
                (false, true, _) => CallOutcome::DeclinedByOthers,
                (false, false, true) => CallOutcome::NoAnswer,
            };
        }
        if self.declines.iter().any(|(user, _)| user == own_user_id) {
            return CallOutcome::DeclinedByUser;
        }
        let rang = self.invites.iter().any(|invite| {
            invite.sender != own_user_id
                && invite.invite.tells(
                    own_user_id,
                    may_notify_room(power_levels, &invite.sender),
                    direct,
                ) == Some(NotificationKind::Ring)
        });
        match rang {
            true => CallOutcome::Missed,
            false => CallOutcome::Ended,
        }
    }

    /// Who declined, other than `own_user_id`.
    pub fn decliners<'a>(
        &'a self,
        own_user_id: &'a UserId,
    ) -> impl Iterator<Item = &'a OwnedUserId> {
        let mut seen = BTreeSet::new();
        self.declines
            .iter()
            .map(|(user, _)| user)
            .filter(move |user| *user != own_user_id && seen.insert(*user))
    }
}

/// The calls of a room drawn from its events of calls at once, the same way
/// its timeline draws them as they come: what a history of calls across rooms
/// is made of. Events that are redacted or not of calls belong left out, as
/// the timeline leaves them out.
pub fn calls_of<'a>(events: impl IntoIterator<Item = &'a Value>) -> Vec<CallSession> {
    room_calls_of(events).sessions
}

/// The calls of a room as [`calls_of`] draws them, with when the open one
/// runs out unless more events come.
#[derive(Clone, Debug, PartialEq)]
pub struct RoomCalls {
    pub sessions: Vec<CallSession>,
    /// When the members of the open call run out, or, for one nobody joined,
    /// its notifications stop ringing: the moment it is over unless an event
    /// says otherwise first. `None` without an open call.
    pub open_until: Option<MilliSecondsSinceUnixEpoch>,
}

pub fn room_calls_of<'a>(events: impl IntoIterator<Item = &'a Value>) -> RoomCalls {
    let mut history = CallHistory::default();
    for event in events {
        let Some(event_id) = event
            .get("event_id")
            .and_then(Value::as_str)
            .and_then(|id| OwnedEventId::try_from(id).ok())
        else {
            continue;
        };
        history.set(&event_id, CallFact::parse(event));
    }
    history.settle();
    let open_until = history.open_until();
    RoomCalls {
        sessions: history.sessions.into_values().collect(),
        open_until,
    }
}

/// Where an event is in the order events are taken in.
type Key = (MilliSecondsSinceUnixEpoch, OwnedEventId);

/// The calls of a room, kept up as the events of calls come and go. See the
/// module's introduction.
#[derive(Debug, Default)]
pub(crate) struct CallHistory {
    facts: HashMap<OwnedEventId, CallFact>,
    /// The facts other than declines, which are taken in this order.
    order: BTreeSet<Key>,
    /// The declines of each notification.
    declines: HashMap<OwnedEventId, BTreeSet<OwnedEventId>>,
    /// The notifications that reference each event.
    citing: HashMap<OwnedEventId, BTreeSet<Key>>,
    /// By the key of their anchor.
    sessions: BTreeMap<Key, CallSession>,
    /// The anchor of the call each fact taken is part of.
    belongs: BTreeMap<Key, Key>,
    /// The facts before which no call went on, with the call they may take
    /// up again.
    idle_before: BTreeMap<Key, Option<RunOut>>,
    /// The last fact taken, and how things stood after it.
    last_taken: Option<Key>,
    tail: Sweep,
    /// The facts that changed since calls were last settled.
    pending: BTreeSet<Key>,
    declines_changed: BTreeSet<OwnedEventId>,
    /// How many facts were taken since the history began, which is what
    /// keeping it up costs.
    pub(crate) taken: usize,
}

/// A call that ended, with the memberships that ran out of it, which may
/// come back to it.
#[derive(Clone, Debug, PartialEq)]
struct RunOut {
    anchor: Key,
    renewals: BTreeSet<Renewal>,
}

/// How things stand between two facts.
#[derive(Clone, Debug, Default, PartialEq)]
struct Sweep {
    /// The anchor of the call going on.
    current: Option<Key>,
    /// Its members, by when they run out.
    members: BTreeMap<MemberKey, (MilliSecondsSinceUnixEpoch, Option<Renewal>)>,
    ran_out: BTreeSet<Renewal>,
    /// The last call, while nothing goes on.
    last: Option<RunOut>,
}

impl CallHistory {
    /// The call `event_id` starts.
    pub(crate) fn started_by(&self, event_id: &EventId) -> Option<&CallSession> {
        let at = self.facts.get(event_id)?.at;
        self.sessions.get(&(at, event_id.to_owned()))
    }

    /// When the call going on after the last fact is over unless another
    /// fact comes: the moments [`Draft::run_out`] ends it at.
    fn open_until(&self) -> Option<MilliSecondsSinceUnixEpoch> {
        let session = self.sessions.get(self.tail.current.as_ref()?)?;
        if !session.is_open {
            return None;
        }
        match session.participants.is_empty() {
            false => self.tail.members.values().map(|(until, _)| *until).max(),
            true => session
                .invites
                .iter()
                .map(|invite| invite.invite.expires_at)
                .max(),
        }
    }

    pub(crate) fn knows(&self, event_id: &EventId) -> bool {
        self.facts.contains_key(event_id)
    }

    /// Takes what `event_id` now says of calls; [`Self::settle`] gives what
    /// it changes.
    pub(crate) fn set(&mut self, event_id: &EventId, fact: Option<CallFact>) {
        if self.facts.get(event_id) == fact.as_ref() {
            return;
        }
        if let Some(old) = self.facts.remove(event_id) {
            self.unindex(event_id, &old);
        }
        if let Some(fact) = fact {
            self.index(event_id, &fact);
            self.facts.insert(event_id.to_owned(), fact);
        }
    }

    fn index(&mut self, event_id: &EventId, fact: &CallFact) {
        let key = (fact.at, event_id.to_owned());
        match &fact.kind {
            FactKind::Decline { notification } => {
                self.declines
                    .entry(notification.clone())
                    .or_default()
                    .insert(key.1);
                self.declines_changed.insert(notification.clone());
                return;
            }
            FactKind::Invite {
                membership: Some(membership),
                ..
            } => {
                self.citing
                    .entry(membership.clone())
                    .or_default()
                    .insert(key.clone());
            }
            _ => {}
        }
        self.order.insert(key.clone());
        self.pending.insert(key);
    }

    fn unindex(&mut self, event_id: &EventId, fact: &CallFact) {
        let key = (fact.at, event_id.to_owned());
        match &fact.kind {
            FactKind::Decline { notification } => {
                if let Some(declines) = self.declines.get_mut(notification) {
                    declines.remove(event_id);
                    if declines.is_empty() {
                        self.declines.remove(notification);
                    }
                }
                self.declines_changed.insert(notification.clone());
                return;
            }
            FactKind::Invite {
                membership: Some(membership),
                ..
            } => {
                if let Some(citing) = self.citing.get_mut(membership) {
                    citing.remove(&key);
                    if citing.is_empty() {
                        self.citing.remove(membership);
                    }
                }
            }
            _ => {}
        }
        self.order.remove(&key);
        self.pending.insert(key);
    }

    /// Brings the calls up to the facts set, and returns the anchors of the
    /// calls that read differently now, those that no longer are among them.
    pub(crate) fn settle(&mut self) -> BTreeSet<OwnedEventId> {
        let mut changed = BTreeSet::new();
        while let Some(first) = self.pending.first().cloned() {
            if self.last_taken.as_ref().is_none_or(|last| first > *last) {
                self.append(first, &mut changed);
            } else {
                self.retake(first, &mut changed);
            }
        }
        for notification in std::mem::take(&mut self.declines_changed) {
            let Some(anchor) = self.belongs_of(&notification).cloned() else {
                continue;
            };
            self.refresh_declines(&anchor, &mut changed);
        }
        changed
    }

    fn belongs_of(&self, event_id: &EventId) -> Option<&Key> {
        let at = self.facts.get(event_id)?.at;
        self.belongs.get(&(at, event_id.to_owned()))
    }

    /// Takes the facts after all those taken so far, from how things stood
    /// after the last.
    fn append(&mut self, first: Key, changed: &mut BTreeSet<OwnedEventId>) {
        let mut draft = Draft::new(self, first.clone(), self.tail.clone());
        draft.take_from(&first, |_, _| false);
        let draft = draft.finish();
        self.pending.clear();
        self.commit(first, None, draft, changed);
    }

    /// Takes the facts again from the last moment before `first` nobody was
    /// in a call, up to where things stand as they did before.
    fn retake(&mut self, first: Key, changed: &mut BTreeSet<OwnedEventId>) {
        let (mut from, mut last) = match self.idle_before.range(..=first.clone()).next_back() {
            Some((key, last)) => (key.clone(), last.clone()),
            None => (first.clone(), None),
        };
        // A call that may be taken up again is taken from its start, so
        // that it is made anew rather than patched.
        while let Some(run_out) = &last
            && let Some(before) = self.idle_before.get(&run_out.anchor)
        {
            from = run_out.anchor.clone();
            last = before.clone();
        }
        let start = Sweep {
            last,
            ..Sweep::default()
        };
        let mut draft = Draft::new(self, from.clone(), start);
        let idle_before = &self.idle_before;
        let pending = &self.pending;
        // Where a call may still be taken up again, later facts may change
        // a call made anew here.
        let converged = draft.take_from(&from, |key, sweep| {
            *key > first
                && sweep.last.is_none()
                && !pending.contains(key)
                && idle_before.get(key) == Some(&None)
        });
        let draft = draft.finish();
        match &converged {
            Some(until) => {
                let later = self.pending.split_off(until);
                self.pending = later;
            }
            None => self.pending.clear(),
        }
        self.commit(from, converged, draft, changed);
    }

    /// Puts what was taken from `from` up to `until` in place of what was
    /// taken of the same facts before.
    fn commit(
        &mut self,
        from: Key,
        until: Option<Key>,
        draft: Finished,
        changed: &mut BTreeSet<OwnedEventId>,
    ) {
        self.taken += draft.taken;
        let before_until = |key: &Key| until.as_ref().is_none_or(|until| key < until);
        let old_belongs: Vec<(Key, Key)> = self
            .belongs
            .range(from.clone()..)
            .take_while(|(key, _)| before_until(key))
            .map(|(key, anchor)| (key.clone(), anchor.clone()))
            .collect();
        let stale_sessions: Vec<Key> = self
            .sessions
            .range(from.clone()..)
            .map(|(key, _)| key)
            .take_while(|key| before_until(key))
            .filter(|key| !draft.sessions.contains_key(*key))
            .cloned()
            .collect();
        for anchor in stale_sessions {
            self.sessions.remove(&anchor);
            changed.insert(anchor.1);
        }
        for (key, _) in &old_belongs {
            self.belongs.remove(key);
        }
        let stale_idle: Vec<Key> = self
            .idle_before
            .range(from.clone()..)
            .map(|(key, _)| key)
            .take_while(|key| before_until(key))
            .cloned()
            .collect();
        for key in stale_idle {
            self.idle_before.remove(&key);
        }
        let mut touched: BTreeSet<Key> = draft.sessions.keys().cloned().collect();
        for (anchor, session) in draft.sessions {
            if self.sessions.get(&anchor) != Some(&session) {
                changed.insert(anchor.1.clone());
            }
            self.sessions.insert(anchor, session);
        }
        // A notification taken again that no longer goes to a call it went
        // to before the facts taken again.
        for (key, anchor) in &old_belongs {
            if *anchor < from && draft.belongs.get(key) != Some(anchor) {
                if let Some(session) = self.sessions.get_mut(anchor) {
                    session.invites.retain(|invite| invite.event_id != key.1);
                    changed.insert(anchor.1.clone());
                }
                touched.insert(anchor.clone());
            }
        }
        // Notifications after the facts taken again that reference one of
        // them are taken again as well, as their call may have changed.
        if let Some(until) = &until {
            for key in old_belongs
                .iter()
                .map(|(key, _)| key)
                .chain(draft.belongs.keys())
            {
                if let Some(citing) = self.citing.get(&key.1) {
                    self.pending.extend(citing.range(until..).cloned());
                }
            }
        }
        self.belongs.extend(draft.belongs);
        self.idle_before.extend(draft.idle_before);
        if until.is_none() {
            let was_open = self.tail.current.take();
            self.tail = draft.tail;
            self.last_taken = self.order.last().cloned();
            if let Some(anchor) = was_open {
                touched.insert(anchor);
            }
            if let Some(anchor) = &self.tail.current {
                touched.insert(anchor.clone());
            }
        }
        for anchor in touched {
            let open = self.tail.current.as_ref() == Some(&anchor);
            if let Some(session) = self.sessions.get_mut(&anchor)
                && session.is_open != open
            {
                session.is_open = open;
                changed.insert(anchor.1.clone());
            }
            self.refresh_declines(&anchor, changed);
        }
    }

    fn refresh_declines(&mut self, anchor: &Key, changed: &mut BTreeSet<OwnedEventId>) {
        let Some(session) = self.sessions.get(anchor) else {
            return;
        };
        let mut declines: Vec<(OwnedUserId, OwnedEventId)> = session
            .invites
            .iter()
            .flat_map(|invite| {
                self.declines
                    .get(&invite.event_id)
                    .into_iter()
                    .flatten()
                    .filter_map(|decline| self.facts.get(decline))
                    .map(|decline| (decline.sender.clone(), invite.event_id.clone()))
            })
            .collect();
        declines.sort();
        declines.dedup();
        if let Some(session) = self.sessions.get_mut(anchor)
            && session.declines != declines
        {
            session.declines = declines;
            changed.insert(anchor.1.clone());
        }
    }
}

/// The facts taken from one on, kept apart until they replace what was taken
/// of them before.
struct Draft<'a> {
    history: &'a CallHistory,
    from: Key,
    sweep: Sweep,
    /// The calls the facts made or changed, those before `from` as copies.
    sessions: BTreeMap<Key, CallSession>,
    belongs: BTreeMap<Key, Key>,
    idle_before: BTreeMap<Key, Option<RunOut>>,
    taken: usize,
}

struct Finished {
    sessions: BTreeMap<Key, CallSession>,
    belongs: BTreeMap<Key, Key>,
    idle_before: BTreeMap<Key, Option<RunOut>>,
    tail: Sweep,
    taken: usize,
}

impl<'a> Draft<'a> {
    fn new(history: &'a CallHistory, from: Key, sweep: Sweep) -> Self {
        Self {
            history,
            from,
            sweep,
            sessions: BTreeMap::new(),
            belongs: BTreeMap::new(),
            idle_before: BTreeMap::new(),
            taken: 0,
        }
    }

    /// Takes the facts from `from` on, up to the first before which
    /// `converged` says things stand as they did; returns that one.
    fn take_from(&mut self, from: &Key, converged: impl Fn(&Key, &Sweep) -> bool) -> Option<Key> {
        let history = self.history;
        for key in history.order.range(from..) {
            let Some(fact) = history.facts.get(&key.1) else {
                continue;
            };
            self.run_out(fact.at);
            if self.sweep.current.is_none() {
                if converged(key, &self.sweep) {
                    return Some(key.clone());
                }
                self.idle_before
                    .insert(key.clone(), self.sweep.last.clone());
            }
            self.taken += 1;
            self.take(key, fact);
        }
        None
    }

    fn finish(self) -> Finished {
        Finished {
            sessions: self.sessions,
            belongs: self.belongs,
            idle_before: self.idle_before,
            tail: self.sweep,
            taken: self.taken,
        }
    }

    fn session(&mut self, anchor: &Key) -> Option<&mut CallSession> {
        if !self.sessions.contains_key(anchor) {
            let session = self.history.sessions.get(anchor)?.clone();
            self.sessions.insert(anchor.clone(), session);
        }
        self.sessions.get_mut(anchor)
    }

    fn belongs_of(&self, event_id: &EventId) -> Option<Key> {
        let at = self.history.facts.get(event_id)?.at;
        let key = (at, event_id.to_owned());
        match key >= self.from {
            true => self.belongs.get(&key),
            false => self.history.belongs.get(&key),
        }
        .cloned()
    }

    fn take(&mut self, key: &Key, fact: &CallFact) {
        match &fact.kind {
            FactKind::Join {
                member,
                renewed_as,
                intent,
                until,
            } => {
                let anchor = self
                    .resumed(renewed_as.as_ref())
                    .unwrap_or_else(|| self.current_or_start(key, fact, *intent));
                if let Some(session) = self.session(&anchor) {
                    if !session.participants.contains(&fact.sender) {
                        session.participants.push(fact.sender.clone());
                    }
                    session.intent = session.intent.or(*intent);
                }
                self.sweep
                    .members
                    .insert(member.clone(), (*until, renewed_as.clone()));
                self.belongs.insert(key.clone(), anchor);
            }
            FactKind::Leave { member } => {
                let Some(anchor) = self.sweep.current.clone() else {
                    return;
                };
                self.belongs.insert(key.clone(), anchor);
                let left = self.sweep.members.remove(member);
                if left.is_some() && self.sweep.members.is_empty() {
                    self.end(Some(fact.at));
                }
            }
            FactKind::Invite {
                invite: Some(invite),
                membership,
            } => {
                let referenced = membership.as_ref().and_then(|membership| {
                    self.belongs_of(membership)
                        .filter(|anchor| !self.joined_anew_since(membership, &fact.sender, anchor))
                });
                let anchor = match referenced {
                    Some(anchor) => anchor,
                    None => self.current_or_start(key, fact, invite.intent),
                };
                if let Some(session) = self.session(&anchor) {
                    if session.anchor == key.1 || session.participants.is_empty() {
                        session.intent = invite.intent.or(session.intent);
                    }
                    let invite = SessionInvite {
                        event_id: key.1.clone(),
                        sender: fact.sender.clone(),
                        at: fact.at,
                        invite: invite.clone(),
                    };
                    session
                        .invites
                        .retain(|known| known.event_id != invite.event_id);
                    let at = session.invites.partition_point(|known| {
                        (known.at, &known.event_id) < (invite.at, &invite.event_id)
                    });
                    session.invites.insert(at, invite);
                }
                self.belongs.insert(key.clone(), anchor);
            }
            FactKind::Invite { invite: None, .. } => {
                if let Some(anchor) = self.sweep.current.clone() {
                    self.belongs.insert(key.clone(), anchor);
                }
            }
            FactKind::Decline { .. } => {}
        }
    }

    /// Whether `sender` is in the call going on with the state membership
    /// that joined `referenced`, a call that ended before. Element Call
    /// opened on a device whose state membership just ended may still read
    /// that membership as its own and reference it in the notification of
    /// its next join, which is of the call it joined anew.
    fn joined_anew_since(&self, membership: &EventId, sender: &UserId, referenced: &Key) -> bool {
        if self
            .sweep
            .current
            .as_ref()
            .is_none_or(|current| current == referenced)
        {
            return false;
        }
        match self.history.facts.get(membership) {
            Some(CallFact {
                sender: joined_by,
                kind: FactKind::Join { member, .. },
                ..
            }) => {
                joined_by == sender
                    && member.kind == MembershipKind::State
                    && self.sweep.members.contains_key(member)
            }
            _ => false,
        }
    }

    /// The last call, if `renewal` comes back to it after running out.
    fn resumed(&mut self, renewal: Option<&Renewal>) -> Option<Key> {
        if self.sweep.current.is_some() {
            return None;
        }
        let last = self.sweep.last.as_ref()?;
        if !last.renewals.contains(renewal?) {
            return None;
        }
        let last = self.sweep.last.take()?;
        self.sweep.ran_out = last.renewals;
        self.sweep.current = Some(last.anchor.clone());
        if let Some(session) = self.session(&last.anchor) {
            session.ended_at = None;
        }
        Some(last.anchor)
    }

    fn end(&mut self, at: Option<MilliSecondsSinceUnixEpoch>) {
        let Some(anchor) = self.sweep.current.take() else {
            return;
        };
        if at.is_some()
            && let Some(session) = self.session(&anchor)
        {
            session.ended_at = at;
        }
        self.sweep.members.clear();
        let renewals = std::mem::take(&mut self.sweep.ran_out);
        self.sweep.last = (!renewals.is_empty()).then_some(RunOut { anchor, renewals });
    }

    /// Ends the call going on if all its members ran out by `at`, or, for one
    /// nobody joined, all its notifications stopped ringing.
    fn run_out(&mut self, at: MilliSecondsSinceUnixEpoch) {
        let Some(anchor) = self.sweep.current.clone() else {
            return;
        };
        let Sweep {
            members, ran_out, ..
        } = &mut self.sweep;
        members.retain(|_, (until, renewal)| {
            let in_call = *until > at;
            if !in_call && let Some(renewal) = renewal.take() {
                ran_out.insert(renewal);
            }
            in_call
        });
        let members_left = !self.sweep.members.is_empty();
        let Some(session) = self.session(&anchor) else {
            return;
        };
        let over = match session.participants.is_empty() {
            false => !members_left,
            true => session
                .invites
                .iter()
                .all(|invite| invite.invite.expires_at <= at),
        };
        if over {
            self.end(None);
        }
    }

    fn current_or_start(&mut self, key: &Key, fact: &CallFact, intent: Option<CallIntent>) -> Key {
        if let Some(anchor) = &self.sweep.current {
            return anchor.clone();
        }
        self.sessions.insert(
            key.clone(),
            CallSession {
                anchor: key.1.clone(),
                started_by: fact.sender.clone(),
                started_at: fact.at,
                intent,
                participants: Vec::new(),
                invites: Vec::new(),
                declines: Vec::new(),
                ended_at: None,
                is_open: false,
            },
        );
        self.sweep.last = None;
        self.sweep.ran_out.clear();
        self.sweep.current = Some(key.clone());
        key.clone()
    }
}
