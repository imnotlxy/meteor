//! Who may end a poll, and which votes then count.
//!
//! The SDK timeline ends a poll at the first end event it sees, whoever sent
//! it, keeps it ended when that end is redacted or fails to send, and from
//! then on drops every later vote. MSC3381 only accepts an end from the
//! poll's creator or from someone allowed to redact other people's events, as
//! Element does. So once the SDK shows a poll as ended, its votes and end are
//! counted again from the poll's relations in the event cache. That lookup is
//! async, so it runs ahead of each projection and its result is remembered by
//! poll event id, like [`super::redactions`].
//!
//! While the SDK shows a poll as open it has seen no end at all, so its own
//! count stands; it is also the only one that knows unsent votes.
//!
//! The SDK also drops an edit of the poll once it has seen an end, even an
//! edit sent before that end that only arrived after it, through federation
//! delay or late decryption. So the poll's content is looked up again too:
//! the latest valid edit sent before the end, or the original.
//!
//! The SDK timeline does not change a poll's item for an end after the first
//! one, nor for a redacted or unsent end, so [`PollWatch`] follows the event
//! cache and the send queue for those, and a poll is only looked up again
//! when one of them touches it.

use crate::client::session::registry::Session;
use crate::client::session::registry::SessionLocal;
use eyeball_im::VectorDiff;
use matrix_sdk::{
    Room, check_validity_of_replacement_events,
    deserialized_responses::TimelineEvent,
    event_cache::{RoomEventCache, RoomEventCacheSubscriber, RoomEventCacheUpdate},
    ruma::{
        EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedTransactionId, OwnedUserId, UInt,
        UserId,
        events::{
            AnyMessageLikeEventContent, AnySyncMessageLikeEvent, AnySyncTimelineEvent,
            SyncMessageLikeEvent,
            poll::{
                PollResponseData, compile_unstable_poll_results,
                start::PollKind,
                unstable_start::{
                    UnstablePollAnswer, UnstablePollAnswers, UnstablePollStartContentBlock,
                    UnstablePollStartEventContent,
                },
            },
            relation::RelationType,
            room::power_levels::RoomPowerLevels,
        },
    },
    send_queue::{LocalEcho, LocalEchoContent, RoomSendQueueUpdate},
};
use matrix_sdk_ui::timeline::{PollResult, TimelineItem};
use serde::Deserialize;
use std::{
    collections::{HashMap, HashSet},
    sync::RwLock,
};
use tokio::sync::broadcast::{self, error::RecvError};

#[derive(Clone, Debug, PartialEq)]
pub(in crate::client) struct PollAnswer {
    pub(in crate::client) id: String,
    pub(in crate::client) text: String,
}

/// A poll as the hub shows it.
pub(in crate::client) struct ResolvedPoll {
    pub(in crate::client) content: PollContent,
    /// Voters per answer id.
    pub(in crate::client) votes: HashMap<String, Vec<String>>,
    pub(in crate::client) is_closed: bool,
}

#[derive(Default)]
struct KnownPoll {
    relations: PollRelations,
    /// The votes and ends that relate to the poll itself, whose redaction
    /// changes the count.
    related_event_ids: HashSet<OwnedEventId>,
    /// Whether each end was accepted when it was first seen. Ending a poll is
    /// a one-off fact, so a later change of power levels does not overturn
    /// it, as in Element.
    end_verdicts: HashMap<OwnedEventId, bool>,
}

static KNOWN_POLLS: SessionLocal<RwLock<HashMap<OwnedEventId, KnownPoll>>> =
    SessionLocal::new(|| RwLock::new(HashMap::new()));

/// The poll's content and votes, and whether it is closed, looked up again
/// when the SDK has seen it end and the event cache has been asked about it.
pub(in crate::client) fn resolve_poll(
    poll_event_id: Option<&EventId>,
    result: &PollResult,
) -> ResolvedPoll {
    let sdk_poll = || ResolvedPoll {
        content: PollContent::from_result(result),
        votes: result.votes.clone(),
        is_closed: result.end_time.is_some(),
    };
    let Some(relations) = result.end_time.and(poll_event_id).and_then(|event_id| {
        KNOWN_POLLS
            .current()
            .read()
            .ok()
            .and_then(|known| known.get(event_id).map(|poll| poll.relations.clone()))
    }) else {
        return sdk_poll();
    };
    let content = relations
        .content
        .clone()
        .unwrap_or_else(|| PollContent::from_result(result));
    match recount(&content, &relations) {
        Some(votes) => ResolvedPoll {
            content,
            votes,
            is_closed: relations.end_time.is_some() || relations.own_end_pending,
        },
        None => sdk_poll(),
    }
}

/// Follows what can change a known poll's count without changing its
/// timeline item: votes, ends and redactions arriving in the event cache,
/// and this client's own ends in the send queue.
pub(in crate::client) struct PollWatch {
    event_cache_updates: Option<RoomEventCacheSubscriber>,
    own_ends: OwnPollEnds,
    touched: Touched,
}

#[derive(Default)]
enum Touched {
    #[default]
    None,
    Polls(HashSet<OwnedEventId>),
    /// Updates were missed, so any poll may have changed.
    All,
}

impl Touched {
    fn add(&mut self, polls: impl IntoIterator<Item = OwnedEventId>) {
        match self {
            Self::All => {}
            Self::Polls(touched) => touched.extend(polls),
            Self::None => {
                let polls = polls.into_iter().collect::<HashSet<_>>();
                if !polls.is_empty() {
                    *self = Self::Polls(polls);
                }
            }
        }
    }

    fn contains(&self, poll_event_id: &EventId) -> bool {
        match self {
            Self::None => false,
            Self::Polls(touched) => touched.contains(poll_event_id),
            Self::All => true,
        }
    }
}

impl PollWatch {
    pub(in crate::client) async fn subscribe(room: &Room) -> Self {
        let event_cache_updates = match room.event_cache().await {
            Ok((event_cache, _drop_handles)) => event_cache
                .subscribe()
                .await
                .ok()
                .map(|(_, updates)| updates),
            Err(_) => None,
        };
        Self {
            event_cache_updates,
            own_ends: OwnPollEnds::subscribe(room).await,
            touched: Touched::None,
        }
    }

    /// Waits until a known poll may count differently. Cancel safe: what an
    /// update touched is noted before the next one is awaited.
    pub(in crate::client) async fn changed(&mut self) {
        loop {
            tokio::select! {
                update = recv_or_pending(self.event_cache_updates.as_deref_mut()) => match update {
                    Ok(RoomEventCacheUpdate::UpdateTimelineEvents(update)) => {
                        let events = update.diffs.into_iter().flat_map(diff_events);
                        self.touched.add(polls_touched_by(events));
                    }
                    Ok(_) => continue,
                    Err(RecvError::Lagged(_)) => self.touched = Touched::All,
                    Err(RecvError::Closed) => {
                        self.event_cache_updates = None;
                        continue;
                    }
                },
                touched = self.own_ends.changed() => self.touched.add(touched),
            }
            if !matches!(self.touched, Touched::None) {
                return;
            }
        }
    }
}

/// The events a diff adds or replaces. Removed ones are only unloaded: a
/// redaction comes as an event of its own.
fn diff_events(diff: VectorDiff<TimelineEvent>) -> Vec<TimelineEvent> {
    match diff {
        VectorDiff::Append { values } | VectorDiff::Reset { values } => {
            values.into_iter().collect()
        }
        VectorDiff::PushFront { value }
        | VectorDiff::PushBack { value }
        | VectorDiff::Insert { value, .. }
        | VectorDiff::Set { value, .. } => vec![value],
        VectorDiff::Clear
        | VectorDiff::PopFront
        | VectorDiff::PopBack
        | VectorDiff::Remove { .. }
        | VectorDiff::Truncate { .. } => Vec::new(),
    }
}

async fn recv_or_pending<T: Clone>(
    receiver: Option<&mut broadcast::Receiver<T>>,
) -> Result<T, RecvError> {
    match receiver {
        Some(receiver) => receiver.recv().await,
        None => std::future::pending().await,
    }
}

/// The fields of any event that say what it relates to or redacts.
#[derive(Deserialize)]
struct EventLinks {
    event_id: Option<OwnedEventId>,
    redacts: Option<OwnedEventId>,
    #[serde(default)]
    content: EventLinksContent,
}

#[derive(Default, Deserialize)]
struct EventLinksContent {
    redacts: Option<OwnedEventId>,
    #[serde(rename = "m.relates_to")]
    relates_to: Option<RelatesTo>,
}

#[derive(Deserialize)]
struct RelatesTo {
    event_id: Option<OwnedEventId>,
}

/// Known polls that `events` relate to directly, or whose votes or ends
/// they redact or replace with their redacted form.
fn polls_touched_by(events: impl IntoIterator<Item = TimelineEvent>) -> HashSet<OwnedEventId> {
    let links = events
        .into_iter()
        .filter_map(|event| event.raw().deserialize_as_unchecked::<EventLinks>().ok())
        .collect::<Vec<_>>();
    if links.is_empty() {
        return HashSet::new();
    }
    let known_polls = KNOWN_POLLS.current();
    let Ok(known) = known_polls.read() else {
        return HashSet::new();
    };
    known
        .iter()
        .filter(|(poll_event_id, poll)| {
            links.iter().any(|links| {
                let relates_to_poll = links
                    .content
                    .relates_to
                    .as_ref()
                    .and_then(|relates_to| relates_to.event_id.as_ref())
                    == Some(*poll_event_id);
                relates_to_poll
                    || [&links.event_id, &links.redacts, &links.content.redacts]
                        .into_iter()
                        .flatten()
                        .any(|event_id| poll.related_event_ids.contains(event_id))
            })
        })
        .map(|(poll_event_id, _)| poll_event_id.clone())
        .collect()
}

/// This client's ends of polls in one room, from their local echo until the
/// event cache holds the sent end. An end whose sending failed for good or
/// was cancelled no longer ends the poll.
struct OwnPollEnds {
    room: Room,
    updates: Option<broadcast::Receiver<RoomSendQueueUpdate>>,
    /// Updates were missed, so the local echoes are read again; kept until
    /// that is done in case waiting for changes is cancelled meanwhile.
    missed_updates: bool,
    by_transaction: HashMap<OwnedTransactionId, OwnPollEnd>,
}

#[derive(Clone, Debug, PartialEq)]
struct OwnPollEnd {
    poll_event_id: OwnedEventId,
    state: OwnPollEndState,
}

#[derive(Clone, Debug, PartialEq)]
enum OwnPollEndState {
    Queued,
    /// Failed with an error that retrying does not fix, until it is retried
    /// by hand or cancelled.
    Wedged,
    /// Sent, but maybe not yet in the event cache.
    Sent(OwnedEventId),
}

impl OwnPollEnds {
    async fn subscribe(room: &Room) -> Self {
        let mut own_ends = Self {
            room: room.clone(),
            updates: None,
            missed_updates: false,
            by_transaction: HashMap::new(),
        };
        own_ends.resubscribe().await;
        own_ends
    }

    /// Ends that were sent stay until the event cache holds them; the send
    /// queue no longer knows them.
    async fn resubscribe(&mut self) -> HashSet<OwnedEventId> {
        let (local_echoes, updates) = match self.room.send_queue().subscribe().await {
            Ok((local_echoes, updates)) => (local_echoes, Some(updates)),
            Err(_) => (Vec::new(), None),
        };
        self.updates = updates;
        self.missed_updates = false;
        let mut touched = self
            .by_transaction
            .values()
            .map(|end| end.poll_event_id.clone())
            .collect::<HashSet<_>>();
        self.by_transaction
            .retain(|_, end| matches!(end.state, OwnPollEndState::Sent(_)));
        for local_echo in local_echoes {
            if let Some((transaction_id, end)) = own_poll_end_from_local_echo(local_echo) {
                touched.insert(end.poll_event_id.clone());
                self.by_transaction.insert(transaction_id, end);
            }
        }
        touched
    }

    async fn changed(&mut self) -> HashSet<OwnedEventId> {
        loop {
            if self.missed_updates {
                return self.resubscribe().await;
            }
            match recv_or_pending(self.updates.as_mut()).await {
                Ok(update) => {
                    if let Some(poll_event_id) = self.apply(update) {
                        return HashSet::from([poll_event_id]);
                    }
                }
                Err(RecvError::Lagged(_)) => self.missed_updates = true,
                Err(RecvError::Closed) => self.updates = None,
            }
        }
    }

    /// The poll whose end changed whether it is pending.
    fn apply(&mut self, update: RoomSendQueueUpdate) -> Option<OwnedEventId> {
        match update {
            RoomSendQueueUpdate::NewLocalEvent(local_echo) => {
                let (transaction_id, end) = own_poll_end_from_local_echo(local_echo)?;
                let poll_event_id = end.poll_event_id.clone();
                self.by_transaction.insert(transaction_id, end);
                Some(poll_event_id)
            }
            RoomSendQueueUpdate::CancelledLocalEvent { transaction_id } => self
                .by_transaction
                .remove(&transaction_id)
                .map(|end| end.poll_event_id),
            RoomSendQueueUpdate::SendError {
                transaction_id,
                is_recoverable: false,
                ..
            } => self.set_state(&transaction_id, OwnPollEndState::Wedged),
            RoomSendQueueUpdate::RetryEvent { transaction_id } => {
                self.set_state(&transaction_id, OwnPollEndState::Queued)
            }
            RoomSendQueueUpdate::SentEvent {
                transaction_id,
                event_id,
            } => {
                // Still pending until the event cache holds it, which it
                // announces itself.
                self.set_state(&transaction_id, OwnPollEndState::Sent(event_id));
                None
            }
            _ => None,
        }
    }

    fn set_state(
        &mut self,
        transaction_id: &OwnedTransactionId,
        state: OwnPollEndState,
    ) -> Option<OwnedEventId> {
        let end = self.by_transaction.get_mut(transaction_id)?;
        end.state = state;
        Some(end.poll_event_id.clone())
    }

    /// Whether an end of `poll_event_id` is still on its way, forgetting the
    /// sent ones the event cache now holds.
    async fn is_pending(&mut self, poll_event_id: &EventId, event_cache: &RoomEventCache) -> bool {
        let mut pending = false;
        let mut arrived = Vec::new();
        for (transaction_id, end) in &self.by_transaction {
            if end.poll_event_id != poll_event_id {
                continue;
            }
            match &end.state {
                OwnPollEndState::Queued => pending = true,
                OwnPollEndState::Wedged => {}
                OwnPollEndState::Sent(event_id) => {
                    if matches!(event_cache.find_event(event_id).await, Ok(Some(_))) {
                        arrived.push(transaction_id.clone());
                    } else {
                        pending = true;
                    }
                }
            }
        }
        for transaction_id in arrived {
            self.by_transaction.remove(&transaction_id);
        }
        pending
    }
}

fn own_poll_end_from_local_echo(local_echo: LocalEcho) -> Option<(OwnedTransactionId, OwnPollEnd)> {
    let LocalEchoContent::Event {
        serialized_event,
        send_error,
        ..
    } = local_echo.content
    else {
        return None;
    };
    let AnyMessageLikeEventContent::UnstablePollEnd(end) = serialized_event.deserialize().ok()?
    else {
        return None;
    };
    Some((
        local_echo.transaction_id,
        OwnPollEnd {
            poll_event_id: end.relates_to.event_id,
            state: if send_error.is_some() {
                OwnPollEndState::Wedged
            } else {
                OwnPollEndState::Queued
            },
        },
    ))
}

/// Asks the event cache about every poll the SDK shows as ended that is new
/// in `changed`, not looked up yet, or touched since according to `watch`.
/// Returns the polls whose count changed.
pub(in crate::client) async fn resolve_poll_outcomes<'a>(
    room: &Room,
    items: impl IntoIterator<Item = &'a TimelineItem>,
    changed: impl IntoIterator<Item = &'a TimelineItem>,
    watch: &mut PollWatch,
) -> HashSet<OwnedEventId> {
    let touched = std::mem::take(&mut watch.touched);
    let changed_polls = ended_polls(changed).collect::<HashMap<_, _>>();
    let to_load = {
        let known_polls = KNOWN_POLLS.current();
        let Ok(known) = known_polls.read() else {
            return HashSet::new();
        };
        ended_polls(items)
            .filter(|(event_id, _)| !known.contains_key(event_id) || touched.contains(event_id))
            .chain(changed_polls)
            .collect::<HashMap<_, _>>()
    };
    if to_load.is_empty() {
        return HashSet::new();
    }
    let Ok((event_cache, _drop_handles)) = room.event_cache().await else {
        return HashSet::new();
    };
    let power_levels = room.power_levels().await.ok();
    let own_user_id = room.own_user_id().to_owned();

    let mut loaded = Vec::with_capacity(to_load.len());
    for (poll_event_id, creator) in to_load {
        let Ok(related) = event_cache
            .find_event_relations(
                &poll_event_id,
                Some(vec![RelationType::Reference, RelationType::Replacement]),
            )
            .await
        else {
            continue;
        };
        let original = event_cache.find_event(&poll_event_id).await.ok().flatten();
        let own_end_pending = watch
            .own_ends
            .is_pending(&poll_event_id, &event_cache)
            .await
            && may_end_poll(&own_user_id, &creator, power_levels.as_ref());
        let end_verdicts = KNOWN_POLLS
            .current()
            .read()
            .ok()
            .and_then(|known| {
                known
                    .get(&poll_event_id)
                    .map(|poll| poll.end_verdicts.clone())
            })
            .unwrap_or_default();
        let poll = known_poll(
            &poll_event_id,
            original.as_ref(),
            &related,
            end_verdicts,
            |sender| may_end_poll(sender, &creator, power_levels.as_ref()),
            power_levels.is_some(),
            own_end_pending,
        );
        loaded.push((poll_event_id, poll));
    }

    let mut changed = HashSet::new();
    let known_polls = KNOWN_POLLS.current();
    let Ok(mut known) = known_polls.write() else {
        return changed;
    };
    for (poll_event_id, poll) in loaded {
        let previous = known.insert(poll_event_id.clone(), poll);
        if previous.map(|previous| previous.relations).as_ref()
            != known.get(&poll_event_id).map(|poll| &poll.relations)
        {
            changed.insert(poll_event_id);
        }
    }
    changed
}

/// Only events that relate to the poll itself count: the event cache also
/// returns what relates to its votes and ends, and so on. Redacted votes and
/// ends lose their relation, so they are not among `related`; undecryptable
/// ones count as little for the SDK. A verdict on an end is only kept when
/// the power levels it was judged by are known.
///
/// An edit counts when it is a valid replacement of `original` sent before
/// the end, as MSC3381 closes a poll to edits only from its end on; the
/// latest of them wins.
fn known_poll(
    poll_event_id: &EventId,
    original: Option<&TimelineEvent>,
    related: &[TimelineEvent],
    mut end_verdicts: HashMap<OwnedEventId, bool>,
    may_end: impl Fn(&UserId) -> bool,
    keep_verdicts: bool,
    own_end_pending: bool,
) -> KnownPoll {
    let mut relations = PollRelations {
        own_end_pending,
        ..PollRelations::default()
    };
    let mut related_event_ids = HashSet::new();
    let mut end_times = Vec::new();
    let mut edits = Vec::new();
    for related_event in related {
        let Ok(AnySyncTimelineEvent::MessageLike(event)) = related_event.raw().deserialize() else {
            continue;
        };
        match event {
            AnySyncMessageLikeEvent::UnstablePollStart(SyncMessageLikeEvent::Original(edit)) => {
                let UnstablePollStartEventContent::Replacement(replacement) = edit.content else {
                    continue;
                };
                let is_valid = replacement.relates_to.event_id == poll_event_id
                    && original.is_some_and(|original| {
                        check_validity_of_replacement_events(
                            original.raw(),
                            original.encryption_info().map(|info| info.as_ref()),
                            related_event.raw(),
                            related_event.encryption_info().map(|info| info.as_ref()),
                        )
                        .is_ok()
                    });
                if is_valid {
                    related_event_ids.insert(edit.event_id);
                    edits.push((
                        edit.origin_server_ts,
                        replacement.relates_to.new_content.poll_start,
                    ));
                }
            }
            AnySyncMessageLikeEvent::UnstablePollResponse(SyncMessageLikeEvent::Original(
                response,
            )) if response.content.relates_to.event_id == poll_event_id => {
                related_event_ids.insert(response.event_id);
                relations.responses.push(PollResponse {
                    sender: response.sender,
                    timestamp: response.origin_server_ts,
                    answers: response.content.poll_response.answers,
                });
            }
            AnySyncMessageLikeEvent::UnstablePollEnd(SyncMessageLikeEvent::Original(end))
                if end.content.relates_to.event_id == poll_event_id =>
            {
                let accepted = match end_verdicts.get(&end.event_id) {
                    Some(accepted) => *accepted,
                    None => {
                        let accepted = may_end(&end.sender);
                        if keep_verdicts {
                            end_verdicts.insert(end.event_id.clone(), accepted);
                        }
                        accepted
                    }
                };
                if accepted {
                    end_times.push(end.origin_server_ts);
                }
                related_event_ids.insert(end.event_id);
            }
            _ => {}
        }
    }
    relations.end_time = end_times.into_iter().min();
    relations.content = original.and_then(|original| {
        let latest_edit = edits
            .into_iter()
            .filter(|(timestamp, _)| relations.end_time.is_none_or(|end| *timestamp < end))
            .max_by_key(|(timestamp, _)| *timestamp);
        match latest_edit {
            Some((_, poll)) => Some(PollContent::new(&poll, true)),
            None => original_poll(original).map(|poll| PollContent::new(&poll, false)),
        }
    });
    KnownPoll {
        relations,
        related_event_ids,
        end_verdicts,
    }
}

fn original_poll(original: &TimelineEvent) -> Option<UnstablePollStartContentBlock> {
    let Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::UnstablePollStart(
        SyncMessageLikeEvent::Original(event),
    ))) = original.raw().deserialize()
    else {
        return None;
    };
    match event.content {
        UnstablePollStartEventContent::New(poll) => Some(poll.poll_start),
        _ => None,
    }
}

pub(in crate::client) fn clear_poll_outcomes(ended: &Session) {
    if let Ok(mut known) = KNOWN_POLLS.of(ended).write() {
        known.clear();
    }
}
