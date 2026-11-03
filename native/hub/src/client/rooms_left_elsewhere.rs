//! Finds rooms the user left from another session when sync never says so.
//!
//! Continuwuity's sliding sync drops a room the user left elsewhere from the
//! room list without sending the leave, even to a room subscription, so the
//! SDK keeps the room joined. Two server answers still give it away: the room
//! list's count falling below the joined and invited rooms the SDK knows, and
//! a send refused as forbidden. Either asks the server which rooms are joined
//! and marks the others left, which a server that does send the leave makes
//! the SDK do through sync. One check also follows the first sync of each
//! start, since a leave and a join made while the app was closed leave the
//! count unchanged.

use super::{
    discovery::emit_own_membership, rooms::request_room_list_refresh, session_tasks::SessionTasks,
};
use futures_util::{Stream, StreamExt, pin_mut, stream};
use matrix_sdk::{
    Client, Room, RoomState,
    ruma::{OwnedRoomId, api::client::membership::joined_rooms},
};
use matrix_sdk_base::{RoomInfoNotableUpdate, RoomInfoNotableUpdateReasons, RoomStateFilter};
use matrix_sdk_ui::{
    room_list_service::{RoomListLoadingState, State as RoomListState},
    sync_service::SyncService,
};
use std::{collections::HashSet, future::Future, sync::Arc};
use tokio::sync::{
    Notify,
    broadcast::{self, error::TryRecvError},
};

/// The session's one check for rooms left elsewhere. Asking while it runs
/// makes it run once more afterwards, however often it was asked, so the
/// server is never asked twice at once and answers cannot arrive out of order.
#[derive(Clone)]
pub(super) struct LeftElsewhereChecks {
    wanted: Arc<Notify>,
}

impl LeftElsewhereChecks {
    pub(super) fn spawn(client: Arc<Client>, tasks: &SessionTasks) -> Self {
        Self::spawn_running(tasks, move || {
            let client = client.clone();
            async move { mark_rooms_left_elsewhere(&client).await }
        })
    }

    fn spawn_running<F, Fut>(tasks: &SessionTasks, check: F) -> Self
    where
        F: Fn() -> Fut + Send + 'static,
        Fut: Future<Output = CheckOutcome> + Send,
    {
        let wanted = Arc::new(Notify::new());
        let checks = Self {
            wanted: wanted.clone(),
        };
        tasks.spawn(async move {
            loop {
                wanted.notified().await;
                if check().await == CheckOutcome::Inconclusive {
                    wanted.notify_one();
                }
            }
        });
        checks
    }

    pub(super) fn request(&self) {
        self.wanted.notify_one();
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum CheckOutcome {
    Done,
    /// A room the server no longer has joined changed while the server was
    /// asked, so its answer may already be out of date for that room.
    Inconclusive,
    Failed,
}

/// Remembers the server's latest room count and compares it with the rooms
/// the SDK holds joined or invited whenever either changes.
#[derive(Default)]
struct CountComparison {
    listed: Option<u32>,
    compared: Option<(u32, usize)>,
}

impl CountComparison {
    fn shows_rooms_left(&mut self, known: usize) -> bool {
        let Some(listed) = self.listed else {
            return false;
        };
        if self.compared == Some((listed, known)) {
            return false;
        }
        self.compared = Some((listed, known));
        usize::try_from(listed).is_ok_and(|listed| listed < known)
    }
}

fn known_rooms(client: &Client) -> usize {
    client
        .rooms_filtered(RoomStateFilter::JOINED | RoomStateFilter::INVITED)
        .len()
}

enum CountSignal {
    Listed(u32),
    RoomsChanged,
    FirstSync,
}

/// Checks after the first sync, and whenever the server's room count or the
/// rooms the SDK knows change so that the count falls short.
pub(super) fn spawn_room_count_watcher(
    client: Arc<Client>,
    service: Arc<SyncService>,
    checks: LeftElsewhereChecks,
    tasks: &SessionTasks,
) {
    let room_updates = client.subscribe_to_all_room_updates();
    let room_list_states = service.room_list_service().state();
    tasks.spawn(async move {
        let Ok(room_list) = service.room_list_service().all_rooms().await else {
            return;
        };
        watch_room_counts(
            &client,
            room_list.loading_state(),
            room_list_states,
            room_updates,
            &checks,
        )
        .await;
    });
}

async fn watch_room_counts(
    client: &Client,
    loading_states: impl Stream<Item = RoomListLoadingState> + Send,
    room_list_states: impl Stream<Item = RoomListState> + Send,
    room_updates: broadcast::Receiver<impl Clone + Send + 'static>,
    checks: &LeftElsewhereChecks,
) {
    let listed = loading_states.filter_map(|state| async move {
        match state {
            RoomListLoadingState::Loaded {
                maximum_number_of_rooms: Some(listed),
            } => Some(CountSignal::Listed(listed)),
            _ => None,
        }
    });
    let first_sync = room_list_states
        .filter(|state| {
            let synced = matches!(
                state,
                RoomListState::SettingUp | RoomListState::Recovering | RoomListState::Running
            );
            async move { synced }
        })
        .take(1)
        .map(|_| CountSignal::FirstSync);
    // A lagged receiver missed some changes, which is still a change.
    let rooms_changed = stream::unfold(room_updates, |mut updates| async move {
        match updates.recv().await {
            Ok(_) | Err(broadcast::error::RecvError::Lagged(_)) => {
                Some((CountSignal::RoomsChanged, updates))
            }
            Err(broadcast::error::RecvError::Closed) => None,
        }
    });
    let signals = stream::select(listed, stream::select(first_sync, rooms_changed));
    pin_mut!(signals);
    let mut comparison = CountComparison::default();
    while let Some(signal) = signals.next().await {
        match signal {
            CountSignal::FirstSync => {
                checks.request();
                continue;
            }
            CountSignal::Listed(listed) => comparison.listed = Some(listed),
            CountSignal::RoomsChanged => {}
        }
        if comparison.shows_rooms_left(known_rooms(client)) {
            checks.request();
        }
    }
}

/// Asks the server which rooms are joined and marks the rooms the SDK still
/// holds joined but the server does not as left, unless they changed while
/// the server was asked.
pub(super) async fn mark_rooms_left_elsewhere(client: &Client) -> CheckOutcome {
    let mut asked = AskedRooms::before_asking(client);
    let Ok(response) = client.send(joined_rooms::v3::Request::new()).await else {
        return CheckOutcome::Failed;
    };
    let joined_on_server: HashSet<OwnedRoomId> = response.joined_rooms.into_iter().collect();
    asked.mark_left_unless_changed(&joined_on_server).await
}

/// The rooms joined when the server was asked, and every change to any room
/// since: sync and every other writer announce each room info they store
/// while they hold the store lock.
struct AskedRooms {
    joined: Vec<Room>,
    changes: broadcast::Receiver<RoomInfoNotableUpdate>,
    changed: HashSet<OwnedRoomId>,
    missed_changes: bool,
}

impl AskedRooms {
    /// Listens before taking the rooms, so that no change is missed between
    /// the two; a room joined after this may be missing from the answer
    /// without having been left, which is why it is not among them.
    fn before_asking(client: &Client) -> Self {
        let changes = client.room_info_notable_update_receiver();
        Self {
            joined: client.joined_rooms(),
            changes,
            changed: HashSet::new(),
            missed_changes: false,
        }
    }

    fn collect_changes(&mut self) {
        loop {
            match self.changes.try_recv() {
                Ok(update) => {
                    self.changed.insert(update.room_id);
                }
                Err(TryRecvError::Lagged(_)) => self.missed_changes = true,
                Err(TryRecvError::Empty | TryRecvError::Closed) => break,
            }
        }
    }

    fn changed_since_asking(&mut self, room: &Room) -> bool {
        self.collect_changes();
        self.missed_changes || self.changed.contains(room.room_id())
    }

    async fn mark_left_unless_changed(
        &mut self,
        joined_on_server: &HashSet<OwnedRoomId>,
    ) -> CheckOutcome {
        let mut outcome = CheckOutcome::Done;
        let mut any_left = false;
        for room in std::mem::take(&mut self.joined) {
            if joined_on_server.contains(room.room_id()) {
                continue;
            }
            match self.mark_left_unless_changed_now(&room).await {
                Some(Marking::Left) => {
                    emit_own_membership(&room);
                    any_left = true;
                }
                Some(Marking::NoLongerJoined) => {}
                Some(Marking::Changed) => outcome = CheckOutcome::Inconclusive,
                None => outcome = CheckOutcome::Failed,
            }
        }
        if any_left {
            request_room_list_refresh();
        }
        outcome
    }

    /// Decides under the store lock, which every writer holds while it
    /// stores a room info and announces it: whatever changed the room before
    /// is collected here, and nothing can change it until it is marked left.
    /// `None` when the room info could not be stored.
    async fn mark_left_unless_changed_now(&mut self, room: &Room) -> Option<Marking> {
        // Settled without the lock, which would store the room info again.
        if room.state() != RoomState::Joined {
            return Some(Marking::NoLongerJoined);
        }
        if self.changed_since_asking(room) {
            return Some(Marking::Changed);
        }
        let mut marking = Marking::Changed;
        room.update_and_save_room_info(|mut info| {
            if info.state() != RoomState::Joined {
                marking = Marking::NoLongerJoined;
                return (info, RoomInfoNotableUpdateReasons::empty());
            }
            if self.changed_since_asking(room) {
                return (info, RoomInfoNotableUpdateReasons::empty());
            }
            info.mark_as_left();
            info.mark_state_partially_synced();
            info.mark_members_missing();
            marking = Marking::Left;
            (info, RoomInfoNotableUpdateReasons::MEMBERSHIP)
        })
        .await
        .ok()
        .map(|()| marking)
    }
}

enum Marking {
    Left,
    /// Sync, or the user in this app, already took the room out of the
    /// joined ones, which settles it.
    NoLongerJoined,
    /// Joined still, but changed since the server was asked.
    Changed,
}

#[cfg(test)]
mod tests {
    use super::{
        AskedRooms, CheckOutcome, CountComparison, LeftElsewhereChecks, mark_rooms_left_elsewhere,
        watch_room_counts,
    };
    use crate::client::{
        send_queue::spawn_send_queue_resumer,
        session_tasks::SessionTasks,
        test_homeserver::{Route, routed_client},
    };
    use futures_util::{StreamExt, pin_mut, stream};
    use matrix_sdk::{
        Client, Room, RoomState,
        ruma::{RoomId, events::room::message::RoomMessageEventContent},
        sliding_sync::{SlidingSyncList, Version as SlidingSyncVersion},
    };
    use matrix_sdk_base::RoomInfoNotableUpdateReasons;
    use matrix_sdk_ui::room_list_service::{RoomListLoadingState, State as RoomListState};
    use serde_json::{Value, json};
    use std::{
        collections::HashSet,
        sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        },
        time::Duration,
    };
    use tokio::sync::{broadcast, mpsc};

    fn joined_rooms(room_ids: &[&str]) -> impl Fn(&str) -> Option<Route> + Send + Sync + 'static {
        let body = json!({ "joined_rooms": room_ids });
        move |line: &str| {
            (line.starts_with("GET") && line.contains("/joined_rooms"))
                .then(|| Route::ok(body.clone()))
        }
    }

    fn joined_rooms_requests(requests: &crate::client::test_homeserver::Requests) -> usize {
        requests
            .beyond_sync()
            .iter()
            .filter(|line| line.contains("/joined_rooms"))
            .count()
    }

    fn room_of(client: &Client, room_id: &str) -> Room {
        let Ok(room_id) = RoomId::parse(room_id) else {
            panic!("{room_id} is not a room id");
        };
        match client.get_room(&room_id) {
            Some(room) => room,
            None => panic!("{room_id} was not synced"),
        }
    }

    async fn wait_until_left(room: &Room) {
        let infos = room.subscribe_info();
        pin_mut!(infos);
        while room.state() != RoomState::Left {
            infos.next().await;
        }
    }

    /// Room updates that end at once, for watchers fed other signals.
    fn no_room_updates() -> broadcast::Receiver<()> {
        broadcast::channel(1).1
    }

    /// A sliding sync response with the user's own `membership` of `room_id`.
    fn own_membership_response(room_id: &str, membership: &str, count: u32) -> Value {
        json!({
            "pos": "1",
            "lists": { "all": { "count": count } },
            "rooms": { room_id: {
                "required_state": [{
                    "type": "m.room.member",
                    "state_key": "@me:localhost",
                    "sender": "@me:localhost",
                    "event_id": format!("${membership}"),
                    "origin_server_ts": 3,
                    "content": { "membership": membership },
                }],
                "timeline": [],
            } },
        })
    }

    fn sliding_sync_answering(
        response: Value,
        otherwise: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
    ) -> impl Fn(&str) -> Option<Route> + Send + Sync + 'static {
        move |line: &str| {
            if line.contains("/org.matrix.simplified_msc3575/sync") {
                Some(Route::ok(response.clone()))
            } else {
                otherwise(line)
            }
        }
    }

    /// Runs one sliding sync request, which the SDK applies like any sync.
    async fn sync_once(client: &Client) {
        client.set_sliding_sync_version(SlidingSyncVersion::Native);
        let sliding_sync = match client
            .sliding_sync("left-elsewhere")
            .map(|builder| builder.add_list(SlidingSyncList::builder("all")))
        {
            Ok(builder) => match builder.build().await {
                Ok(sliding_sync) => sliding_sync,
                Err(error) => panic!("building sliding sync failed: {error:?}"),
            },
            Err(error) => panic!("starting sliding sync failed: {error:?}"),
        };
        let responses = sliding_sync.sync();
        pin_mut!(responses);
        match responses.next().await {
            Some(Ok(_)) => {}
            other => panic!("the sliding sync response was not applied: {other:?}"),
        }
    }

    #[tokio::test]
    async fn a_room_the_server_no_longer_has_joined_is_marked_left() {
        const ROOM: &str = "!left-elsewhere:localhost";
        let (client, _) = routed_client(ROOM, joined_rooms(&[])).await;

        assert_eq!(mark_rooms_left_elsewhere(&client).await, CheckOutcome::Done);

        assert_eq!(room_of(&client, ROOM).state(), RoomState::Left);
        assert!(client.joined_rooms().is_empty());
    }

    #[tokio::test]
    async fn a_room_still_joined_on_the_server_stays_joined() {
        const ROOM: &str = "!still-joined:localhost";
        let (client, requests) = routed_client(ROOM, joined_rooms(&[ROOM])).await;

        assert_eq!(mark_rooms_left_elsewhere(&client).await, CheckOutcome::Done);

        assert_eq!(room_of(&client, ROOM).state(), RoomState::Joined);
        assert_eq!(joined_rooms_requests(&requests), 1);
    }

    /// The server answered while the room was left there, but another
    /// session joined it again and sync applied the join before the answer
    /// arrived.
    #[tokio::test]
    async fn a_room_joined_again_while_the_server_was_asked_stays_joined() {
        const ROOM: &str = "!joined-again:localhost";
        let (client, _) = routed_client(
            ROOM,
            sliding_sync_answering(own_membership_response(ROOM, "join", 1), joined_rooms(&[])),
        )
        .await;
        let mut asked = AskedRooms::before_asking(&client);

        sync_once(&client).await;
        let outcome = asked.mark_left_unless_changed(&HashSet::new()).await;

        assert_eq!(outcome, CheckOutcome::Inconclusive);
        assert_eq!(room_of(&client, ROOM).state(), RoomState::Joined);
    }

    #[tokio::test]
    async fn a_room_banned_from_while_the_server_was_asked_stays_banned() {
        const ROOM: &str = "!banned-meanwhile:localhost";
        let (client, _) = routed_client(
            ROOM,
            sliding_sync_answering(own_membership_response(ROOM, "ban", 0), joined_rooms(&[])),
        )
        .await;
        let mut asked = AskedRooms::before_asking(&client);

        sync_once(&client).await;
        let outcome = asked.mark_left_unless_changed(&HashSet::new()).await;

        assert_eq!(outcome, CheckOutcome::Done);
        assert_eq!(room_of(&client, ROOM).state(), RoomState::Banned);
    }

    #[tokio::test]
    async fn a_room_invited_to_while_the_server_was_asked_stays_invited() {
        const ROOM: &str = "!invited-meanwhile:localhost";
        let (client, _) = routed_client(ROOM, joined_rooms(&[])).await;
        let room = room_of(&client, ROOM);
        let mut asked = AskedRooms::before_asking(&client);

        if let Err(error) = room
            .update_and_save_room_info(|mut info| {
                info.mark_as_invited();
                (info, RoomInfoNotableUpdateReasons::MEMBERSHIP)
            })
            .await
        {
            panic!("storing the invite failed: {error:?}");
        }
        let outcome = asked.mark_left_unless_changed(&HashSet::new()).await;

        assert_eq!(outcome, CheckOutcome::Done);
        assert_eq!(room.state(), RoomState::Invited);
    }

    /// The server's count stays the same when one room is left and another
    /// joined while the app is closed; only the SDK learning of the joined
    /// one shows the difference.
    #[test]
    fn counts_are_compared_again_when_either_side_changes() {
        let mut comparison = CountComparison::default();
        assert!(!comparison.shows_rooms_left(3));

        comparison.listed = Some(2);
        assert!(!comparison.shows_rooms_left(2));
        assert!(comparison.shows_rooms_left(3));
        assert!(!comparison.shows_rooms_left(3), "the same counts again");

        comparison.listed = Some(1);
        assert!(comparison.shows_rooms_left(3));
        comparison.listed = Some(3);
        assert!(!comparison.shows_rooms_left(3));
    }

    #[tokio::test]
    async fn a_room_list_that_shrank_below_the_joined_rooms_marks_the_missing_one_left() {
        const ROOM: &str = "!shrunk-list:localhost";
        let (client, _) = routed_client(ROOM, joined_rooms(&[])).await;
        let client = Arc::new(client);
        let tasks = SessionTasks::new();
        let checks = LeftElsewhereChecks::spawn(client.clone(), &tasks);
        let counts = stream::iter([
            RoomListLoadingState::NotLoaded,
            RoomListLoadingState::Loaded {
                maximum_number_of_rooms: Some(0),
            },
        ]);

        watch_room_counts(&client, counts, stream::empty(), no_room_updates(), &checks).await;

        wait_until_left(&room_of(&client, ROOM)).await;
        tasks.end().await;
    }

    #[tokio::test]
    async fn the_first_sync_checks_once_even_when_the_counts_match() {
        const ROOM: &str = "!first-sync:localhost";
        let (client, requests) = routed_client(ROOM, joined_rooms(&[])).await;
        let client = Arc::new(client);
        let tasks = SessionTasks::new();
        let checks = LeftElsewhereChecks::spawn(client.clone(), &tasks);
        let counts = stream::iter([RoomListLoadingState::Loaded {
            maximum_number_of_rooms: Some(1),
        }]);
        let states = stream::iter([
            RoomListState::Init,
            RoomListState::SettingUp,
            RoomListState::Running,
        ]);

        watch_room_counts(&client, counts, states, no_room_updates(), &checks).await;

        wait_until_left(&room_of(&client, ROOM)).await;
        tasks.end().await;
        assert_eq!(joined_rooms_requests(&requests), 1);
    }

    #[tokio::test]
    async fn a_room_list_count_matching_the_joined_rooms_asks_the_server_nothing() {
        const ROOM: &str = "!matching-list:localhost";
        let (client, requests) = routed_client(ROOM, joined_rooms(&[])).await;
        let client = Arc::new(client);
        let tasks = SessionTasks::new();
        let checks = LeftElsewhereChecks::spawn(client.clone(), &tasks);
        let counts = stream::iter([RoomListLoadingState::Loaded {
            maximum_number_of_rooms: Some(1),
        }]);

        watch_room_counts(&client, counts, stream::empty(), no_room_updates(), &checks).await;
        tasks.end().await;

        assert_eq!(room_of(&client, ROOM).state(), RoomState::Joined);
        assert_eq!(joined_rooms_requests(&requests), 0);
    }

    /// Paused time only moves on once every task waits, so each sleep below
    /// returns once the checks are idle or blocked in a check.
    #[tokio::test(start_paused = true)]
    async fn checks_asked_for_while_one_runs_run_once_more_and_never_at_once() {
        let tasks = SessionTasks::new();
        let running = Arc::new(AtomicUsize::new(0));
        let (started, mut starts) = mpsc::unbounded_channel();
        let (finish, finishes) = mpsc::unbounded_channel::<()>();
        let finishes = Arc::new(tokio::sync::Mutex::new(finishes));
        let checks = LeftElsewhereChecks::spawn_running(&tasks, {
            let running = running.clone();
            move || {
                let running = running.clone();
                let started = started.clone();
                let finishes = finishes.clone();
                async move {
                    let overlapping = running.fetch_add(1, Ordering::SeqCst);
                    let _ = started.send(overlapping);
                    finishes.lock().await.recv().await;
                    running.fetch_sub(1, Ordering::SeqCst);
                    CheckOutcome::Done
                }
            }
        });
        let idle = || tokio::time::sleep(Duration::from_secs(1));

        checks.request();
        idle().await;
        assert_eq!(starts.try_recv().ok(), Some(0));
        checks.request();
        checks.request();
        checks.request();
        idle().await;
        assert!(
            starts.try_recv().is_err(),
            "a check ran while one was running"
        );

        let _ = finish.send(());
        idle().await;
        assert_eq!(starts.try_recv().ok(), Some(0));
        let _ = finish.send(());
        idle().await;
        assert!(
            starts.try_recv().is_err(),
            "the requests ran more than once more"
        );
        tasks.end().await;
    }

    #[tokio::test]
    async fn an_inconclusive_check_runs_again() {
        let tasks = SessionTasks::new();
        let (started, mut starts) = mpsc::unbounded_channel();
        let outcomes = Arc::new(std::sync::Mutex::new(vec![
            CheckOutcome::Done,
            CheckOutcome::Inconclusive,
        ]));
        let checks = LeftElsewhereChecks::spawn_running(&tasks, move || {
            let started = started.clone();
            let outcome = outcomes
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .pop()
                .unwrap_or(CheckOutcome::Done);
            async move {
                let _ = started.send(outcome);
                outcome
            }
        });

        checks.request();

        assert_eq!(starts.recv().await, Some(CheckOutcome::Inconclusive));
        assert_eq!(starts.recv().await, Some(CheckOutcome::Done));
        tasks.end().await;
    }

    #[tokio::test]
    async fn a_send_refused_as_forbidden_finds_the_room_left() {
        const ROOM: &str = "!send-forbidden:localhost";
        let joined = joined_rooms(&[]);
        let (client, _) = routed_client(ROOM, move |line| {
            if line.starts_with("PUT") && line.contains("/send/") {
                Some(Route {
                    status: "403 Forbidden",
                    body: json!({ "errcode": "M_FORBIDDEN", "error": "Event is not authorized." })
                        .to_string(),
                    delay: Duration::ZERO,
                })
            } else {
                joined(line)
            }
        })
        .await;
        let client = Arc::new(client);
        let tasks = SessionTasks::new();
        let checks = LeftElsewhereChecks::spawn(client.clone(), &tasks);
        spawn_send_queue_resumer(client.clone(), 0, checks, &tasks);
        let room = room_of(&client, ROOM);

        if let Err(error) = room
            .send_queue()
            .send(RoomMessageEventContent::text_plain("still here?").into())
            .await
        {
            panic!("queueing the message failed: {error:?}");
        }

        wait_until_left(&room).await;
        tasks.end().await;
    }

    /// What a server that follows the sliding sync spec sends: the room with
    /// the user's leave, which the SDK applies itself.
    #[tokio::test]
    async fn a_sliding_sync_leave_moves_the_room_to_left() {
        const ROOM: &str = "!synced-leave:localhost";
        let (client, _) = routed_client(
            ROOM,
            sliding_sync_answering(own_membership_response(ROOM, "leave", 0), |_| None),
        )
        .await;
        let mut updates = client.subscribe_to_all_room_updates();

        sync_once(&client).await;

        assert_eq!(room_of(&client, ROOM).state(), RoomState::Left);
        let left = match updates.recv().await {
            Ok(updates) => updates.left,
            Err(error) => panic!("no room updates: {error:?}"),
        };
        assert!(left.keys().any(|room_id| room_id.as_str() == ROOM));
    }
}
