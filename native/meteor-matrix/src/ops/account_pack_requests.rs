//! The requests that fetch room image packs, one session at a time.
//!
//! Sync does not ask for room packs (see `account_packs::room_pack_contents`), so
//! pickers and completion ask the server on a sliding sync connection of
//! their own. Requests on it must not overlap, so this keeps them in check:
//! the same packs asked for again share the request already on its way,
//! changes that arrive meanwhile add at most one follow-up, and work still
//! queued for packs nobody asks for any more is answered without the server.
//! What each room's packs were the last time the server answered stands in
//! while it cannot be reached.

use crate::accounts::AccountTasks;
use futures_util::{
    FutureExt,
    future::{BoxFuture, Shared},
};
use meteor_net::NetError;
use ruma::{OwnedEventId, OwnedRoomId, RoomId};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
    sync::{Arc, Mutex, MutexGuard},
};
use tokio::sync::oneshot;

/// The packs wanted of one room: all of them, or those with these state keys.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum WantedPacks {
    All,
    Keys(BTreeSet<String>),
}

pub(super) type Wanted = BTreeMap<OwnedRoomId, WantedPacks>;

/// A room pack state event as the server sent it.
#[derive(Clone, Debug)]
pub(super) struct PackState {
    pub event_id: Option<OwnedEventId>,
    pub content: Value,
}

/// The pack state events the server holds of each room it answered for, by
/// state key. A wanted room it left out has none.
pub(super) type Fetched = BTreeMap<OwnedRoomId, BTreeMap<String, PackState>>;

/// What became of a request that reached the server.
#[derive(Debug, Default)]
pub(super) struct Sent {
    pub fetched: Fetched,
    /// Rooms sync moved on in while the request was out, whose part of the
    /// answer says too little to go by.
    pub overtaken: BTreeSet<OwnedRoomId>,
}

impl From<Fetched> for Sent {
    fn from(fetched: Fetched) -> Self {
        Self {
            fetched,
            overtaken: BTreeSet::new(),
        }
    }
}

/// The pack contents of the wanted rooms, by state key, as far as they are
/// known. `unknown` lists the wanted rooms the server could not be asked
/// about, that it never answered for before or that sync changed since.
/// `overtaken` lists the rooms to ask about again.
#[derive(Clone, Debug, Default, PartialEq)]
pub(super) struct Answer {
    pub contents: BTreeMap<OwnedRoomId, BTreeMap<String, Value>>,
    pub unknown: Vec<OwnedRoomId>,
    pub overtaken: BTreeSet<OwnedRoomId>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[derive(Default)]
pub(super) struct PackConnection {
    /// Held while a request is on the connection.
    connection: tokio::sync::Mutex<()>,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    /// Counts the changes sync reported, so that a request sent before the
    /// latest one is not shared any more.
    changes: u64,
    next_request: u64,
    last_wanted: Option<Wanted>,
    requests: Vec<Request>,
    last_answered: BTreeMap<OwnedRoomId, KnownPacks>,
    /// The change count of the last time sync changed a room's packs.
    room_changes: BTreeMap<OwnedRoomId, u64>,
}

struct Request {
    id: u64,
    wanted: Wanted,
    /// The change count when it was sent; `None` while it waits for the
    /// connection, when it still sees every change.
    sent_at: Option<u64>,
    answer: Shared<BoxFuture<'static, Answer>>,
}

/// What the server last said about a room's packs.
#[derive(Default)]
struct KnownPacks {
    /// Every pack of the room is known, not only those of `keys`.
    complete: bool,
    keys: BTreeSet<String>,
    packs: BTreeMap<String, PackState>,
    /// Sync changed the room's packs since, which the store has.
    outdated: bool,
}

impl KnownPacks {
    fn covers(&self, wanted: &WantedPacks) -> bool {
        !self.outdated
            && match wanted {
                WantedPacks::All => self.complete,
                WantedPacks::Keys(keys) => self.complete || keys.is_subset(&self.keys),
            }
    }

    fn contents(&self, wanted: &WantedPacks) -> BTreeMap<String, Value> {
        self.packs
            .iter()
            .filter(|(state_key, _)| match wanted {
                WantedPacks::All => true,
                WantedPacks::Keys(keys) => keys.contains(*state_key),
            })
            .map(|(state_key, pack)| (state_key.clone(), pack.content.clone()))
            .collect()
    }

    fn record(&mut self, wanted: &WantedPacks, mut fetched: BTreeMap<String, PackState>) {
        self.outdated = false;
        match wanted {
            WantedPacks::All => {
                self.complete = true;
                self.keys.clear();
                self.packs = fetched;
            }
            WantedPacks::Keys(keys) => {
                for state_key in keys {
                    match fetched.remove(state_key) {
                        Some(pack) => self.packs.insert(state_key.clone(), pack),
                        None => self.packs.remove(state_key),
                    };
                }
                if !self.complete {
                    self.keys.extend(keys.iter().cloned());
                }
            }
        }
    }
}

impl State {
    fn answer(&self, wanted: &Wanted) -> Answer {
        let mut answer = Answer::default();
        for (room_id, packs) in wanted {
            match self.last_answered.get(room_id) {
                Some(known) if known.covers(packs) => {
                    answer
                        .contents
                        .insert(room_id.clone(), known.contents(packs));
                }
                _ => answer.unknown.push(room_id.clone()),
            }
        }
        answer
    }

    /// Takes in an answer to a request sent at change count `sent_at`, except
    /// for the rooms sync has newer news of.
    fn record(&mut self, wanted: &Wanted, sent: Sent, sent_at: u64) {
        let Sent {
            mut fetched,
            overtaken,
        } = sent;
        for (room_id, packs) in wanted {
            if overtaken.contains(room_id) {
                // Sync committed the change but may not have reported it yet.
                if let Some(known) = self.last_answered.get_mut(room_id) {
                    known.outdated = true;
                }
                continue;
            }
            let changed_since = self
                .room_changes
                .get(room_id)
                .is_some_and(|changed_at| *changed_at > sent_at);
            if changed_since {
                continue;
            }
            self.last_answered
                .entry(room_id.clone())
                .or_default()
                .record(packs, fetched.remove(room_id).unwrap_or_default());
        }
    }

    fn shareable(&self, wanted: &Wanted) -> Option<&Request> {
        self.requests.iter().rev().find(|request| {
            request.wanted == *wanted
                && request
                    .sent_at
                    .is_none_or(|sent_at| sent_at == self.changes)
        })
    }

    fn finish(&mut self, id: u64) {
        self.requests.retain(|request| request.id != id);
    }
}

impl PackConnection {
    /// The packs of `wanted`, asked for with `send` unless a request that
    /// sees the latest changes is already on its way.
    pub(super) async fn packs<F, Fut>(
        self: &Arc<Self>,
        tasks: &AccountTasks,
        wanted: Wanted,
        send: F,
    ) -> Answer
    where
        F: FnOnce(Wanted) -> Fut + Send + 'static,
        Fut: Future<Output = Result<Sent, NetError>> + Send + 'static,
    {
        let answer = {
            let mut state = lock(&self.state);
            state.last_wanted = Some(wanted.clone());
            match state.shareable(&wanted) {
                Some(request) => request.answer.clone(),
                None => {
                    let id = state.next_request;
                    state.next_request += 1;
                    let (answered, answer) = oneshot::channel();
                    let request = self.clone().request(id, wanted.clone(), send);
                    tasks.spawn(async move {
                        let _ = answered.send(request.await);
                    });
                    let answer = async move { answer.await.unwrap_or_default() }
                        .boxed()
                        .shared();
                    state.requests.push(Request {
                        id,
                        wanted,
                        sent_at: None,
                        answer: answer.clone(),
                    });
                    answer
                }
            }
        };
        answer.await
    }

    async fn request<F, Fut>(self: Arc<Self>, id: u64, wanted: Wanted, send: F) -> Answer
    where
        F: FnOnce(Wanted) -> Fut,
        Fut: Future<Output = Result<Sent, NetError>>,
    {
        // Requests without a position each start the connection afresh, so
        // two at once would interleave on it.
        let _connection = self.connection.lock().await;
        let sent_at = {
            let mut state = lock(&self.state);
            if state.last_wanted.as_ref() != Some(&wanted) {
                state.finish(id);
                return state.answer(&wanted);
            }
            let changes = state.changes;
            if let Some(request) = state.requests.iter_mut().find(|request| request.id == id) {
                request.sent_at = Some(changes);
            }
            changes
        };
        let sent = send(wanted.clone()).await;
        let mut state = lock(&self.state);
        state.finish(id);
        let overtaken = match sent {
            Ok(sent) => {
                let overtaken = sent.overtaken.clone();
                state.record(&wanted, sent, sent_at);
                overtaken
            }
            Err(error) => {
                eprintln!("meteor: fetching room packs failed: {error}");
                BTreeSet::new()
            }
        };
        Answer {
            overtaken,
            ..state.answer(&wanted)
        }
    }

    /// Sync reported that packs may have changed.
    pub(super) fn note_change(&self) {
        lock(&self.state).changes += 1;
    }

    /// Sync changed the packs of `rooms`, and the store has them as they are
    /// now: what the server said before no longer goes.
    pub(super) fn note_rooms_changed<'a>(&self, rooms: impl Iterator<Item = &'a OwnedRoomId>) {
        let mut state = lock(&self.state);
        state.changes += 1;
        let changes = state.changes;
        for room_id in rooms {
            state.room_changes.insert(room_id.clone(), changes);
            if let Some(known) = state.last_answered.get_mut(room_id) {
                known.outdated = true;
            }
        }
    }

    /// Whether the server ever answered for `room_id`'s packs, so that
    /// anything sync missed of it may leave them stale.
    pub(super) fn has_answered_for(&self, room_id: &RoomId) -> bool {
        lock(&self.state).last_answered.contains_key(room_id)
    }
}

#[cfg(test)]
#[path = "account_pack_requests_tests.rs"]
mod tests;
