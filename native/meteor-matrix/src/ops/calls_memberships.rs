//! The memberships that ringing notifications rang for and that the room's
//! recent events don't hold, looked up by their ID: whether the caller is
//! still in the call as that join decides whether a notification rings.
//!
//! What the server answers goes to the store, unplaced, where the room's
//! notifications are read from: an encrypted membership is decrypted there,
//! or its key asked for and the membership decrypted once the key comes,
//! which tells the calls through `events_decrypted` like any other event.
//!
//! Until the answer is in, a notification keeps ringing: it is a valid
//! notification that only lacks the evidence, and one whose caller this
//! device saw leave the call since needs none (see `Rung::callers_left`). An
//! event the server doesn't know (404) is no join the caller is in, so its
//! notifications stop ringing. A lost connection or a rate limit is waited
//! out, which lasts only while a ringing notification still needs the
//! answer: a membership is asked for once while what rang for it may ring.

use crate::accounts::Account;
use crate::rtc::Join;
use crate::runtime::Session;
use meteor_net::NetError;
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, RoomId,
    api::{client::room::get_room_event, error::ErrorKind},
    events::AnySyncTimelineEvent,
    serde::Raw,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;

/// What is known of the memberships looked up, each for as long as a
/// notification that rang for it may ring.
pub(crate) struct MembershipLookups {
    lookups: Mutex<Lookups>,
    /// How many lookups are on their way.
    running: watch::Sender<usize>,
}

#[derive(Default)]
struct Lookups {
    by_event: BTreeMap<OwnedEventId, Lookup>,
    /// Tells a lookup apart from one started anew for the same event.
    started: u64,
}

struct Lookup {
    room_id: OwnedRoomId,
    until: MilliSecondsSinceUnixEpoch,
    state: LookupState,
}

enum LookupState {
    Asking {
        id: u64,
        cancel: CancellationToken,
    },
    /// In the store, readable or waiting for its key there.
    Stored,
    /// The server doesn't know it.
    Gone,
    /// The server won't show it.
    Unknowable,
}

/// A lookup to start.
pub(crate) struct Asking {
    pub(crate) event_id: OwnedEventId,
    id: u64,
    cancel: CancellationToken,
}

/// How a lookup ended.
enum Outcome {
    Stored,
    Gone,
    Unknowable,
    /// The session ended, or the server failed in a way the next attempt
    /// may not: asked for again when the room's calls change next.
    Unanswered,
}

impl Default for MembershipLookups {
    fn default() -> Self {
        Self {
            lookups: Mutex::default(),
            running: watch::channel(0).0,
        }
    }
}

impl MembershipLookups {
    fn lookups(&self) -> MutexGuard<'_, Lookups> {
        self.lookups.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The memberships the server doesn't know, which are of no join.
    pub(crate) fn gone(
        &self,
        now: MilliSecondsSinceUnixEpoch,
    ) -> BTreeMap<OwnedEventId, Option<Join>> {
        let mut lookups = self.lookups();
        forget_ended(&mut lookups, now);
        lookups
            .by_event
            .iter()
            .filter(|(_, lookup)| matches!(lookup.state, LookupState::Gone))
            .map(|(event_id, _)| (event_id.clone(), None))
            .collect()
    }

    /// Brings the lookups of `room_id` in line with its notifications:
    /// `references` are the memberships its notifications that may still
    /// ring rang for, with when the last of those stops ringing, and
    /// `unresolved` those of them that tell whether one rings. Lookups no
    /// longer needed are called off; returns those to start.
    pub(crate) fn plan(
        &self,
        room_id: &RoomId,
        references: &BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch>,
        unresolved: &BTreeSet<OwnedEventId>,
        now: MilliSecondsSinceUnixEpoch,
    ) -> Vec<Asking> {
        let mut lookups = self.lookups();
        forget_ended(&mut lookups, now);
        lookups.by_event.retain(|event_id, lookup| {
            let unneeded = lookup.room_id == room_id && !unresolved.contains(event_id);
            match &lookup.state {
                LookupState::Asking { cancel, .. } if unneeded => {
                    cancel.cancel();
                    false
                }
                _ => true,
            }
        });
        for (event_id, until) in references {
            if let Some(lookup) = lookups.by_event.get_mut(event_id) {
                lookup.until = lookup.until.max(*until);
            }
        }
        let mut asking = Vec::new();
        for event_id in unresolved {
            if lookups.by_event.contains_key(event_id) {
                continue;
            }
            lookups.started += 1;
            let (id, cancel) = (lookups.started, CancellationToken::new());
            let until = references.get(event_id).copied().unwrap_or(now);
            let lookup = Lookup {
                room_id: room_id.to_owned(),
                until,
                state: LookupState::Asking {
                    id,
                    cancel: cancel.clone(),
                },
            };
            lookups.by_event.insert(event_id.clone(), lookup);
            asking.push(Asking {
                event_id: event_id.clone(),
                id,
                cancel,
            });
        }
        asking
    }

    /// Takes in how the lookup `asking` ended, unless it was called off.
    fn settle(&self, asking: &Asking, outcome: Outcome) {
        let mut lookups = self.lookups();
        let Some(lookup) = lookups.by_event.get_mut(&asking.event_id) else {
            return;
        };
        if !matches!(lookup.state, LookupState::Asking { id, .. } if id == asking.id) {
            return;
        }
        lookup.state = match outcome {
            Outcome::Stored => LookupState::Stored,
            Outcome::Gone => LookupState::Gone,
            Outcome::Unknowable => LookupState::Unknowable,
            Outcome::Unanswered => {
                lookups.by_event.remove(&asking.event_id);
                return;
            }
        };
    }

    /// Returns once no lookup is on its way.
    #[cfg(test)]
    pub(crate) async fn until_idle(&self) {
        let mut running = self.running.subscribe();
        let _ = running.wait_for(|running| *running == 0).await;
    }
}

fn forget_ended(lookups: &mut Lookups, now: MilliSecondsSinceUnixEpoch) {
    lookups.by_event.retain(|_, lookup| {
        let ended = lookup.until <= now;
        if ended && let LookupState::Asking { cancel, .. } = &lookup.state {
            cancel.cancel();
        }
        !ended
    });
}

/// Counts a lookup as on its way for as long as it lives.
struct Running(watch::Sender<usize>);

impl Running {
    fn start(running: &watch::Sender<usize>) -> Self {
        running.send_modify(|count| *count += 1);
        Self(running.clone())
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        self.0.send_modify(|count| *count = count.saturating_sub(1));
    }
}

/// Starts the lookups of `room_id` that [`MembershipLookups::plan`] gives,
/// and works the room out again once one is in.
pub(crate) fn look_up_memberships(
    account: &Account,
    session: &Arc<Session>,
    room_id: &RoomId,
    references: &BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch>,
    unresolved: &BTreeSet<OwnedEventId>,
    now: MilliSecondsSinceUnixEpoch,
) {
    let lookups = &session.calls.ringing.memberships;
    for asking in lookups.plan(room_id, references, unresolved, now) {
        let running = Running::start(&lookups.running);
        let (session, room_id) = (session.clone(), room_id.to_owned());
        account.tasks().spawn(async move {
            let _running = running;
            let outcome = tokio::select! {
                () = asking.cancel.cancelled() => return,
                outcome = fetch(&session, &room_id, &asking.event_id) => outcome,
            };
            let changed = !matches!(outcome, Outcome::Unanswered | Outcome::Unknowable);
            session.calls.ringing.memberships.settle(&asking, outcome);
            if changed {
                session.calls.rooms_changed(BTreeSet::from([room_id]));
            }
        });
    }
}

/// Looking an event up can safely happen twice, so a lost connection is
/// tried again like a rate limit is waited out, for as long as the lookup is
/// needed.
async fn fetch(session: &Session, room_id: &RoomId, event_id: &OwnedEventId) -> Outcome {
    let request = get_room_event::v3::Request::new(room_id.to_owned(), event_id.clone());
    match session.send_while_wanted(request).await {
        Ok(response) => {
            let raw: Raw<AnySyncTimelineEvent> = response.event.cast_unchecked();
            match session.timelines.store_fetched(room_id, raw).await {
                Ok(()) => Outcome::Stored,
                Err(error) => {
                    eprintln!(
                        "meteor: storing the membership {event_id} a call rang for failed: {}",
                        error.message
                    );
                    Outcome::Unknowable
                }
            }
        }
        Err(error) if is_gone(&error) => Outcome::Gone,
        Err(error) if error.is_transient() || matches!(error, NetError::NotSignedIn) => {
            Outcome::Unanswered
        }
        Err(error) => {
            eprintln!(
                "meteor: looking up the membership {event_id} a call rang for failed: {error}"
            );
            Outcome::Unknowable
        }
    }
}

fn is_gone(error: &NetError) -> bool {
    error.status().is_some_and(|status| status.as_u16() == 404)
        || error.api_kind() == Some(&ErrorKind::NotFound)
}

#[cfg(test)]
#[path = "calls_memberships_tests.rs"]
mod tests;
