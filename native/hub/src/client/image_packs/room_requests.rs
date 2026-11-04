//! The requests that fetch room image packs, one session at a time.
//!
//! Sync never stores room packs (see `packs::room_pack_contents`), so
//! pickers and completion ask the server on a sliding sync connection of
//! their own. Requests on it must not overlap, so this keeps them in check:
//! the same packs asked for again share the request already on its way,
//! changes that arrive meanwhile add at most one follow-up, and work still
//! queued for packs nobody asks for any more is answered without the server.
//! What each room's packs were the last time the server answered stands in
//! while it cannot be reached.

use crate::client::rooms::left_elsewhere::endpoint_unsupported;
use crate::client::session::registry::Session;
use crate::client::session::registry::SessionLocal;
use futures_util::{
    FutureExt,
    future::{BoxFuture, Shared},
};
use matrix_sdk::{
    HttpError,
    ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId},
};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
    sync::{Arc, Mutex, MutexGuard},
};

/// The packs wanted of one room: all of them, or those with these state keys.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(in crate::client) enum WantedPacks {
    All,
    Keys(BTreeSet<String>),
}

pub(in crate::client) type Wanted = BTreeMap<OwnedRoomId, WantedPacks>;

/// A room pack state event as the server sent it.
#[derive(Clone, Debug)]
pub(in crate::client) struct PackState {
    pub event_id: Option<OwnedEventId>,
    pub content: Value,
}

/// The pack state events the server holds of each room it answered for, by
/// state key. A wanted room it left out has none.
pub(in crate::client) type Fetched = BTreeMap<OwnedRoomId, BTreeMap<String, PackState>>;

/// The pack contents of the wanted rooms, by state key, as far as they are
/// known. `unknown` lists the wanted rooms the server could not be asked
/// about and that it never answered for before.
#[derive(Clone, Debug, Default, PartialEq)]
pub(in crate::client) struct Answer {
    pub contents: BTreeMap<OwnedRoomId, BTreeMap<String, Value>>,
    pub unknown: Vec<OwnedRoomId>,
}

static CONNECTION: SessionLocal<Mutex<Option<Arc<PackConnection>>>> =
    SessionLocal::new(|| Mutex::new(None));

/// The current session's connection. A command must check that its session
/// is still current after taking it.
pub(in crate::client) fn pack_connection() -> Arc<PackConnection> {
    lock(&CONNECTION.current())
        .get_or_insert_with(|| Arc::new(PackConnection::default()))
        .clone()
}

/// The next session starts without the ended one's packs, and its requests
/// never wait for the ended one's.
pub(in crate::client) fn forget_pack_connection(ended: &Session) {
    lock(&CONNECTION.of(ended)).take();
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[derive(Default)]
pub(in crate::client) struct PackConnection {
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
}

impl KnownPacks {
    fn covers(&self, wanted: &WantedPacks) -> bool {
        match wanted {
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

    fn record(&mut self, wanted: &Wanted, mut fetched: Fetched) {
        for (room_id, packs) in wanted {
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
    pub(in crate::client) async fn packs<F, Fut>(
        self: &Arc<Self>,
        wanted: Wanted,
        send: F,
    ) -> Answer
    where
        F: FnOnce(Wanted) -> Fut + Send + 'static,
        Fut: Future<Output = Result<Fetched, HttpError>> + Send + 'static,
    {
        let answer = {
            let mut state = lock(&self.state);
            state.last_wanted = Some(wanted.clone());
            match state.shareable(&wanted) {
                Some(request) => request.answer.clone(),
                None => {
                    let id = state.next_request;
                    state.next_request += 1;
                    let task = crate::client::session::registry::spawn(self.clone().request(
                        id,
                        wanted.clone(),
                        send,
                    ));
                    let answer = async move { task.await.unwrap_or_default() }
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
        Fut: Future<Output = Result<Fetched, HttpError>>,
    {
        // Requests without a position each start the connection afresh, so
        // two at once would interleave on it.
        let _connection = self.connection.lock().await;
        {
            let mut state = lock(&self.state);
            if state.last_wanted.as_ref() != Some(&wanted) {
                state.finish(id);
                return state.answer(&wanted);
            }
            let changes = state.changes;
            if let Some(request) = state.requests.iter_mut().find(|request| request.id == id) {
                request.sent_at = Some(changes);
            }
        }
        let fetched = send(wanted.clone()).await;
        let mut state = lock(&self.state);
        state.finish(id);
        match fetched {
            Ok(fetched) => state.record(&wanted, fetched),
            Err(error) if endpoint_unsupported(&error) => {
                eprintln!("meteor: the server has no sliding sync to fetch room packs: {error}");
            }
            Err(error) => eprintln!("meteor: fetching room packs failed: {error}"),
        }
        state.answer(&wanted)
    }

    /// Sync reported that packs may have changed.
    pub(in crate::client) fn note_change(&self) {
        lock(&self.state).changes += 1;
    }

    /// Whether the server ever answered for `room_id`'s packs, so that
    /// anything sync missed of it may leave them stale.
    pub(in crate::client) fn has_answered_for(&self, room_id: &RoomId) -> bool {
        lock(&self.state).last_answered.contains_key(room_id)
    }

    /// Whether `event_id` is one of the pack state events the server last
    /// sent of `room_id`.
    pub(in crate::client) fn holds_pack_event(&self, room_id: &RoomId, event_id: &EventId) -> bool {
        lock(&self.state)
            .last_answered
            .get(room_id)
            .is_some_and(|known| {
                known
                    .packs
                    .values()
                    .any(|pack| pack.event_id.as_deref() == Some(event_id))
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::{owned_event_id, owned_room_id};
    use serde_json::json;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::sync::oneshot;

    fn all_of(room_id: &str) -> Wanted {
        BTreeMap::from([(room_id_of(room_id), WantedPacks::All)])
    }

    fn room_id_of(room_id: &str) -> OwnedRoomId {
        RoomId::parse(room_id).unwrap_or_else(|error| panic!("{error:?}"))
    }

    fn fetched(room_id: &str, packs: &[(&str, &str)]) -> Fetched {
        BTreeMap::from([(
            room_id_of(room_id),
            packs
                .iter()
                .map(|(state_key, shortcode)| {
                    (
                        (*state_key).to_owned(),
                        PackState {
                            event_id: EventId::parse(format!("${shortcode}")).ok(),
                            content: json!({"images": {*shortcode: {}}}),
                        },
                    )
                })
                .collect(),
        )])
    }

    fn contents(answer: &Answer, room_id: &str) -> Vec<String> {
        answer
            .contents
            .get(&room_id_of(room_id))
            .map(|packs| packs.keys().cloned().collect())
            .unwrap_or_default()
    }

    fn failure() -> HttpError {
        HttpError::RefreshToken(matrix_sdk::RefreshTokenError::RefreshTokenRequired)
    }

    async fn answered(
        connection: &Arc<PackConnection>,
        wanted: Wanted,
        result: Result<Fetched, HttpError>,
    ) -> Answer {
        connection
            .packs(wanted, move |_| async move { result })
            .await
    }

    /// A request whose answer the test gives once it was sent.
    struct Pending {
        sent: oneshot::Receiver<()>,
        answer: oneshot::Sender<Result<Fetched, HttpError>>,
        task: tokio::task::JoinHandle<Answer>,
    }

    fn pending(
        connection: &Arc<PackConnection>,
        wanted: Wanted,
        sends: &Arc<AtomicUsize>,
    ) -> Pending {
        let (sent_tx, sent) = oneshot::channel();
        let (answer, answer_rx) = oneshot::channel();
        let connection = connection.clone();
        let sends = sends.clone();
        let task = tokio::spawn(async move {
            connection
                .packs(wanted, move |_| async move {
                    sends.fetch_add(1, Ordering::SeqCst);
                    let _ = sent_tx.send(());
                    answer_rx.await.unwrap_or_else(|_| Err(failure()))
                })
                .await
        });
        Pending { sent, answer, task }
    }

    async fn joined(task: tokio::task::JoinHandle<Answer>) -> Answer {
        task.await.unwrap_or_else(|error| panic!("{error:?}"))
    }

    /// Lets the spawned requests run as far as they can.
    async fn settle() {
        for _ in 0..16 {
            tokio::task::yield_now().await;
        }
    }

    #[tokio::test]
    async fn a_failed_request_answers_with_the_packs_last_fetched() {
        let connection = Arc::new(PackConnection::default());
        let room = "!room:localhost";

        let first = answered(
            &connection,
            all_of(room),
            Ok(fetched(room, &[("cats", "cat")])),
        )
        .await;
        let offline = answered(&connection, all_of(room), Err(failure())).await;

        assert_eq!(contents(&first, room), ["cats"]);
        assert_eq!(offline, first);
    }

    #[tokio::test]
    async fn an_empty_answer_clears_the_packs() {
        let connection = Arc::new(PackConnection::default());
        let room = "!room:localhost";

        answered(
            &connection,
            all_of(room),
            Ok(fetched(room, &[("cats", "cat")])),
        )
        .await;
        let cleared = answered(&connection, all_of(room), Ok(Fetched::new())).await;
        let offline = answered(&connection, all_of(room), Err(failure())).await;

        assert_eq!(
            cleared.contents.get(&room_id_of(room)),
            Some(&BTreeMap::new())
        );
        assert!(cleared.unknown.is_empty());
        assert_eq!(offline, cleared);
    }

    #[tokio::test]
    async fn a_room_never_answered_for_is_unknown_when_the_request_fails() {
        let connection = Arc::new(PackConnection::default());
        let room = "!room:localhost";
        let other = "!other:localhost";
        answered(
            &connection,
            all_of(room),
            Ok(fetched(room, &[("cats", "cat")])),
        )
        .await;
        let mut both = all_of(room);
        both.insert(
            room_id_of(other),
            WantedPacks::Keys(BTreeSet::from(["dogs".to_owned()])),
        );

        let offline = answered(&connection, both, Err(failure())).await;

        assert_eq!(contents(&offline, room), ["cats"]);
        assert_eq!(offline.unknown, [room_id_of(other)]);
    }

    #[tokio::test]
    async fn a_known_key_answers_for_it_alone_and_not_for_all_packs() {
        let connection = Arc::new(PackConnection::default());
        let room = "!room:localhost";
        let dogs = BTreeMap::from([(
            room_id_of(room),
            WantedPacks::Keys(BTreeSet::from(["dogs".to_owned()])),
        )]);
        answered(
            &connection,
            dogs.clone(),
            Ok(fetched(room, &[("dogs", "dog")])),
        )
        .await;

        let only_dogs = answered(&connection, dogs, Err(failure())).await;
        let all = answered(&connection, all_of(room), Err(failure())).await;

        assert_eq!(contents(&only_dogs, room), ["dogs"]);
        assert_eq!(all.unknown, [room_id_of(room)]);
    }

    #[tokio::test]
    async fn the_same_packs_asked_for_meanwhile_share_one_request() {
        let connection = Arc::new(PackConnection::default());
        let sends = Arc::new(AtomicUsize::new(0));
        let room = "!room:localhost";
        let mut first = pending(&connection, all_of(room), &sends);
        let _ = (&mut first.sent).await;
        let second = pending(&connection, all_of(room), &sends);
        settle().await;

        let _ = first.answer.send(Ok(fetched(room, &[("cats", "cat")])));

        let (first, second) = (joined(first.task).await, joined(second.task).await);
        assert_eq!(contents(&first, room), ["cats"]);
        assert_eq!(second, first);
        assert_eq!(sends.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn changes_during_a_request_add_a_single_follow_up() {
        let connection = Arc::new(PackConnection::default());
        let sends = Arc::new(AtomicUsize::new(0));
        let room = "!room:localhost";
        let mut stale = pending(&connection, all_of(room), &sends);
        let _ = (&mut stale.sent).await;

        connection.note_change();
        let mut follow_up = pending(&connection, all_of(room), &sends);
        settle().await;
        connection.note_change();
        let joining = pending(&connection, all_of(room), &sends);
        settle().await;
        assert_eq!(sends.load(Ordering::SeqCst), 1, "the follow-up waits");

        let _ = stale.answer.send(Ok(fetched(room, &[("cats", "cat")])));
        let _ = (&mut follow_up.sent).await;
        let _ = follow_up
            .answer
            .send(Ok(fetched(room, &[("cats", "cat"), ("dogs", "dog")])));

        assert_eq!(contents(&joined(stale.task).await, room), ["cats"]);
        let follow_up = joined(follow_up.task).await;
        assert_eq!(contents(&follow_up, room), ["cats", "dogs"]);
        assert_eq!(joined(joining.task).await, follow_up);
        assert_eq!(sends.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn a_queued_request_for_packs_no_longer_asked_for_is_not_sent() {
        let connection = Arc::new(PackConnection::default());
        let sends = Arc::new(AtomicUsize::new(0));
        let (old, new) = ("!old:localhost", "!new:localhost");
        answered(
            &connection,
            all_of(old),
            Ok(fetched(old, &[("cats", "cat")])),
        )
        .await;
        let mut running = pending(&connection, all_of(new), &sends);
        let _ = (&mut running.sent).await;
        let left_behind = pending(&connection, all_of(old), &sends);
        settle().await;
        let current = pending(&connection, all_of(new), &sends);
        settle().await;

        let _ = running.answer.send(Ok(fetched(new, &[("dogs", "dog")])));

        assert_eq!(contents(&joined(left_behind.task).await, old), ["cats"]);
        assert_eq!(contents(&joined(current.task).await, new), ["dogs"]);
        assert_eq!(sends.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn the_next_session_does_not_wait_for_the_ended_ones_request() {
        let ended = pack_connection();
        let sends = Arc::new(AtomicUsize::new(0));
        let room = "!room:localhost";
        let mut hanging = pending(&ended, all_of(room), &sends);
        let _ = (&mut hanging.sent).await;

        forget_pack_connection(&crate::client::session::registry::current());
        let next = pack_connection();
        let answer = answered(&next, all_of(room), Ok(fetched(room, &[("dogs", "dog")]))).await;

        assert!(!Arc::ptr_eq(&ended, &next));
        assert_eq!(contents(&answer, room), ["dogs"]);
        drop(hanging.answer);
        let _ = hanging.task.await;
    }

    #[tokio::test]
    async fn only_the_pack_events_last_fetched_are_held() {
        let connection = Arc::new(PackConnection::default());
        let room = owned_room_id!("!room:localhost");
        answered(
            &connection,
            all_of(room.as_str()),
            Ok(fetched(room.as_str(), &[("cats", "cat")])),
        )
        .await;

        assert!(connection.has_answered_for(&room));
        assert!(!connection.has_answered_for(&owned_room_id!("!other:localhost")));
        assert!(connection.holds_pack_event(&room, &owned_event_id!("$cat")));
        assert!(!connection.holds_pack_event(&room, &owned_event_id!("$message")));
    }
}
