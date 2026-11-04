//! Finds rooms the user left from another session when sync never says so.
//!
//! Continuwuity's sliding sync drops a room the user left elsewhere from the
//! room list without sending the leave, even to a room subscription, so the
//! SDK keeps the room joined. An invite declined elsewhere or withdrawn by
//! the inviter disappears the same way and stays invited. Two server answers
//! still give it away: the room list's count falling below the joined and
//! invited rooms the SDK knows, and a send refused as forbidden. Either asks
//! the server which rooms are joined and which are invited, and marks the
//! others left, which a server that does send the leave makes the SDK do
//! through sync. One check also follows the first sync of each start, since
//! a leave and a join made while the app was closed leave the count
//! unchanged.

use crate::client::{
    rooms::discovery::emit_own_membership, rooms::list::request_room_list_refresh,
    session::tasks::SessionTasks,
};
use futures_util::{Stream, StreamExt, pin_mut, stream};
use http::{Method, StatusCode};
use matrix_sdk::{
    Client, HttpError, Room, RoomState,
    bytes::BufMut,
    ruma::{
        OwnedRoomId, UInt,
        api::{
            Metadata, OutgoingRequest,
            auth_scheme::AuthScheme,
            client::{membership::joined_rooms, sync::sync_events::v5 as sliding_sync},
            error::{ErrorKind, IntoHttpError},
            path_builder::PathBuilder,
        },
    },
};
use matrix_sdk_base::{RoomInfoNotableUpdate, RoomInfoNotableUpdateReasons, RoomStateFilter};
use matrix_sdk_ui::{
    room_list_service::{RoomListLoadingState, State as RoomListState},
    sync_service::SyncService,
};
use serde_json::{Value, json};
use std::{collections::HashSet, future::Future, sync::Arc, time::Duration};
use tokio::sync::{
    Notify,
    broadcast::{self, error::TryRecvError},
};

/// The session's one check for rooms left elsewhere. Asking while it runs
/// makes it run once more afterwards, however often it was asked, so the
/// server is never asked twice at once and answers cannot arrive out of order.
#[derive(Clone)]
pub(in crate::client) struct LeftElsewhereChecks {
    wanted: Arc<Notify>,
}

impl LeftElsewhereChecks {
    pub(in crate::client) fn spawn(client: Arc<Client>, tasks: &SessionTasks) -> Self {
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

    pub(in crate::client) fn request(&self) {
        self.wanted.notify_one();
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::client) enum CheckOutcome {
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
pub(in crate::client) fn spawn_room_count_watcher(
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

/// Asks the server which rooms are joined and invited, and marks the rooms
/// the SDK still holds joined or invited but the server does not as left,
/// unless they changed while the server was asked. Invites the server could
/// not list stay as they are, but joined rooms are still checked.
pub(in crate::client) async fn mark_rooms_left_elsewhere(client: &Client) -> CheckOutcome {
    let mut asked = AskedRooms::before_asking(client);
    let invited = match asked.invited() {
        0 => Ok(HashSet::new()),
        expected => invited_rooms_on_server(client, expected).await,
    };
    // Asked after the invites, so that an invite accepted elsewhere in
    // between, which neither answer would otherwise hold, is among these.
    let Ok(response) = client.send(joined_rooms::v3::Request::new()).await else {
        return CheckOutcome::Failed;
    };
    let (invited, invites_failed) = match invited {
        Ok(invited) => (Some(invited), false),
        Err(InvitesUnknown::Unsupported) => (None, false),
        Err(InvitesUnknown::Failed(error)) => {
            eprintln!("meteor: asking the server for the pending invites failed: {error}");
            (None, true)
        }
    };
    let on_server = OnServer {
        joined: response.joined_rooms.into_iter().collect(),
        invited,
    };
    match asked.mark_left_unless_changed(&on_server).await {
        CheckOutcome::Done if invites_failed => CheckOutcome::Failed,
        outcome => outcome,
    }
}

/// The rooms the server holds the user joined to and invited to; `None`
/// invites when the server could not list them.
#[derive(Default)]
struct OnServer {
    joined: HashSet<OwnedRoomId>,
    invited: Option<HashSet<OwnedRoomId>>,
}

impl OnServer {
    /// An invite the server shows joined was accepted elsewhere, which sync
    /// does deliver, so it is not left.
    fn still_holds(&self, room: &Room, asked_as: RoomState) -> bool {
        self.joined.contains(room.room_id())
            || (asked_as == RoomState::Invited
                && self
                    .invited
                    .as_ref()
                    .is_none_or(|invited| invited.contains(room.room_id())))
    }
}

/// Why the server's pending invites are not known.
#[derive(Debug)]
enum InvitesUnknown {
    /// The server has no sliding sync, or answered without the invite list.
    Unsupported,
    /// Asking again later may succeed.
    Failed(HttpError),
}

impl From<HttpError> for InvitesUnknown {
    fn from(error: HttpError) -> Self {
        if endpoint_unsupported(&error) {
            Self::Unsupported
        } else {
            Self::Failed(error)
        }
    }
}

/// The server does not know the endpoint, so asking again cannot succeed.
pub(in crate::client) fn endpoint_unsupported(error: &HttpError) -> bool {
    error.client_api_error_kind() == Some(&ErrorKind::Unrecognized)
        || error.as_client_api_error().is_some_and(|error| {
            matches!(
                error.status_code,
                StatusCode::NOT_FOUND | StatusCode::METHOD_NOT_ALLOWED
            ) && error.error_kind().is_none()
        })
}

/// Continuwuity's sliding sync filters a list down to invites, as the spec
/// asks, even though it never tells the room list that an invite went away.
/// The request has a connection of its own, so the room list's stays as it
/// is, and starts it afresh each time; it asks for no room details at all.
/// The list is sorted by recency, so a newer invite the SDK has yet to see
/// can push a known one out of the first `expected` rooms: then the server's
/// count says how many to ask for.
async fn invited_rooms_on_server(
    client: &Client,
    expected: usize,
) -> Result<HashSet<OwnedRoomId>, InvitesUnknown> {
    let mut wanted = expected;
    loop {
        let response = client.send(InviteCheck::asking_for(wanted)).await?;
        let listed = response
            .lists
            .get(InviteCheck::LIST)
            .ok_or(InvitesUnknown::Unsupported)?;
        let count = usize::try_from(listed.count).unwrap_or(usize::MAX);
        if count <= wanted {
            return Ok(response.rooms.into_keys().collect());
        }
        wanted = count;
    }
}

/// A sliding sync request for the first rooms of a list of invites only.
///
/// Synapse refuses a list without `required_state`, which Ruma leaves out
/// when it is empty, so the body gets it back after serializing.
#[derive(Clone, Debug)]
struct InviteCheck(sliding_sync::Request);

impl InviteCheck {
    const LIST: &str = "invites";

    fn asking_for(rooms: usize) -> Self {
        let last = UInt::try_from(rooms.saturating_sub(1)).unwrap_or(UInt::MAX);
        let mut list = sliding_sync::request::List::default();
        list.ranges = vec![(UInt::MIN, last)];
        let mut filters = sliding_sync::request::ListFilters::default();
        filters.is_invite = Some(true);
        list.filters = Some(filters);
        let mut request = sliding_sync::Request::new();
        request.conn_id = Some("meteor-invite-check".to_owned());
        request.timeout = Some(Duration::ZERO);
        request.lists.insert(Self::LIST.to_owned(), list);
        Self(request)
    }
}

impl Metadata for InviteCheck {
    const METHOD: Method = sliding_sync::Request::METHOD;
    const RATE_LIMITED: bool = sliding_sync::Request::RATE_LIMITED;
    type Authentication = <sliding_sync::Request as Metadata>::Authentication;
    type PathBuilder = <sliding_sync::Request as Metadata>::PathBuilder;
    const PATH_BUILDER: Self::PathBuilder = sliding_sync::Request::PATH_BUILDER;
}

impl OutgoingRequest for InviteCheck {
    type EndpointError = <sliding_sync::Request as OutgoingRequest>::EndpointError;
    type IncomingResponse = sliding_sync::Response;

    fn try_into_http_request<T: Default + BufMut + AsRef<[u8]>>(
        self,
        base_url: &str,
        authentication_input: <Self::Authentication as AuthScheme>::Input<'_>,
        path_builder_input: <Self::PathBuilder as PathBuilder>::Input<'_>,
    ) -> Result<http::Request<T>, IntoHttpError> {
        let (parts, body) = self
            .0
            .try_into_http_request::<Vec<u8>>(base_url, authentication_input, path_builder_input)?
            .into_parts();
        let mut body: Value = serde_json::from_slice(&body)?;
        if let Some(lists) = body.get_mut("lists").and_then(Value::as_object_mut) {
            for list in lists.values_mut().filter_map(Value::as_object_mut) {
                list.entry("required_state").or_insert_with(|| json!([]));
            }
        }
        let mut buffer = T::default();
        buffer.put_slice(&serde_json::to_vec(&body)?);
        Ok(http::Request::from_parts(parts, buffer))
    }
}

/// The rooms joined or invited to when the server was asked, and every
/// change to any room since: sync and every other writer announce each room
/// info they store while they hold the store lock.
struct AskedRooms {
    rooms: Vec<(Room, RoomState)>,
    changes: broadcast::Receiver<RoomInfoNotableUpdate>,
    changed: HashSet<OwnedRoomId>,
    missed_changes: bool,
}

impl AskedRooms {
    /// Listens before taking the rooms, so that no change is missed between
    /// the two; a room joined or invited to after this may be missing from
    /// the answer without having been left, which is why it is not among
    /// them.
    fn before_asking(client: &Client) -> Self {
        let changes = client.room_info_notable_update_receiver();
        let rooms = client
            .rooms_filtered(RoomStateFilter::JOINED | RoomStateFilter::INVITED)
            .into_iter()
            .map(|room| {
                let state = room.state();
                (room, state)
            })
            .collect();
        Self {
            rooms,
            changes,
            changed: HashSet::new(),
            missed_changes: false,
        }
    }

    fn invited(&self) -> usize {
        self.rooms
            .iter()
            .filter(|(_, state)| *state == RoomState::Invited)
            .count()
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

    async fn mark_left_unless_changed(&mut self, on_server: &OnServer) -> CheckOutcome {
        let mut outcome = CheckOutcome::Done;
        let mut any_left = false;
        for (room, asked_as) in std::mem::take(&mut self.rooms) {
            if on_server.still_holds(&room, asked_as) {
                continue;
            }
            match self.mark_left_unless_changed_now(&room, asked_as).await {
                Some(Marking::Left) => {
                    emit_own_membership(&room);
                    any_left = true;
                }
                Some(Marking::Settled) => {}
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
    async fn mark_left_unless_changed_now(
        &mut self,
        room: &Room,
        asked_as: RoomState,
    ) -> Option<Marking> {
        // Settled without the lock, which would store the room info again.
        if room.state() != asked_as {
            return Some(Marking::Settled);
        }
        if self.changed_since_asking(room) {
            return Some(Marking::Changed);
        }
        let mut marking = Marking::Changed;
        room.update_and_save_room_info(|mut info| {
            if info.state() != asked_as {
                marking = Marking::Settled;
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
    /// Sync, or the user in this app, already moved the room on from the
    /// membership it had when the server was asked, which settles it.
    Settled,
    /// As it was when the server was asked, but changed since.
    Changed,
}

#[cfg(test)]
mod tests {
    use super::{
        AskedRooms, CheckOutcome, CountComparison, LeftElsewhereChecks, OnServer,
        mark_rooms_left_elsewhere, watch_room_counts,
    };
    use crate::client::{
        messages::send_queue::spawn_send_queue_resumer,
        session::tasks::SessionTasks,
        testing::homeserver::{Route, routed_client},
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
        sync::{
            Arc,
            atomic::{AtomicBool, AtomicUsize, Ordering},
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

    fn joined_rooms_requests(requests: &crate::client::testing::homeserver::Requests) -> usize {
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
        let outcome = asked.mark_left_unless_changed(&OnServer::default()).await;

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
        let outcome = asked.mark_left_unless_changed(&OnServer::default()).await;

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
        let outcome = asked.mark_left_unless_changed(&OnServer::default()).await;

        assert_eq!(outcome, CheckOutcome::Done);
        assert_eq!(room.state(), RoomState::Invited);
    }

    async fn mark_invited(room: &Room) {
        if let Err(error) = room
            .update_and_save_room_info(|mut info| {
                info.mark_as_invited();
                (info, RoomInfoNotableUpdateReasons::MEMBERSHIP)
            })
            .await
        {
            panic!("storing the invite failed: {error:?}");
        }
    }

    /// Answers the invite check with `answers` in turn, the last one again
    /// once they run out, and everything else with `otherwise`.
    fn invites_answering(
        answers: Vec<Value>,
        otherwise: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
    ) -> impl Fn(&str) -> Option<Route> + Send + Sync + 'static {
        let asked = AtomicUsize::new(0);
        move |line: &str| {
            if line.contains("/org.matrix.simplified_msc3575/sync") {
                let index = asked.fetch_add(1, Ordering::SeqCst).min(answers.len() - 1);
                Some(Route::ok(answers[index].clone()))
            } else {
                otherwise(line)
            }
        }
    }

    fn invites_response(room_ids: &[&str], count: usize) -> Value {
        let rooms: serde_json::Map<String, Value> = room_ids
            .iter()
            .map(|room_id| ((*room_id).to_owned(), json!({ "invite_state": [] })))
            .collect();
        json!({
            "pos": "1",
            "lists": { "invites": { "count": count } },
            "rooms": rooms,
        })
    }

    fn invite_check_ranges(requests: &crate::client::testing::homeserver::Requests) -> Vec<Value> {
        requests
            .json_bodies("/org.matrix.simplified_msc3575/sync")
            .into_iter()
            .map(|body| {
                let list = &body["lists"]["invites"];
                assert_eq!(list["filters"]["is_invite"], json!(true));
                assert_eq!(list["required_state"], json!([]), "Synapse requires it");
                list["ranges"].clone()
            })
            .collect()
    }

    /// Continuwuity sends nothing for an invite declined in another session
    /// or withdrawn by the inviter; it is just no longer among the invites.
    #[tokio::test]
    async fn an_invite_the_server_no_longer_has_is_marked_left() {
        const ROOM: &str = "!invite-gone:localhost";
        let (client, requests) = routed_client(
            ROOM,
            invites_answering(vec![invites_response(&[], 0)], joined_rooms(&[])),
        )
        .await;
        let client = Arc::new(client);
        let room = room_of(&client, ROOM);
        mark_invited(&room).await;
        let tasks = SessionTasks::new();
        let checks = LeftElsewhereChecks::spawn(client.clone(), &tasks);

        checks.request();

        wait_until_left(&room).await;
        tasks.end().await;
        for ranges in invite_check_ranges(&requests) {
            assert_eq!(ranges, json!([[0, 0]]));
        }
    }

    #[tokio::test]
    async fn an_invite_still_pending_on_the_server_stays_invited() {
        const ROOM: &str = "!invite-pending:localhost";
        let (client, _) = routed_client(
            ROOM,
            invites_answering(vec![invites_response(&[ROOM], 1)], joined_rooms(&[])),
        )
        .await;
        let room = room_of(&client, ROOM);
        mark_invited(&room).await;

        assert_eq!(mark_rooms_left_elsewhere(&client).await, CheckOutcome::Done);

        assert_eq!(room.state(), RoomState::Invited);
    }

    /// Sync delivers the join of an invite accepted elsewhere, so the check
    /// leaves it to sync instead of marking it left.
    #[tokio::test]
    async fn an_invite_accepted_elsewhere_is_left_to_sync() {
        const ROOM: &str = "!invite-accepted:localhost";
        let (client, _) = routed_client(
            ROOM,
            invites_answering(vec![invites_response(&[], 0)], joined_rooms(&[ROOM])),
        )
        .await;
        let room = room_of(&client, ROOM);
        mark_invited(&room).await;

        assert_eq!(mark_rooms_left_elsewhere(&client).await, CheckOutcome::Done);

        assert_eq!(room.state(), RoomState::Invited);
    }

    /// A newer invite the SDK has not synced yet comes first in the list
    /// and pushes the known one out of the range asked for.
    #[tokio::test]
    async fn invites_beyond_the_range_asked_for_are_asked_for_again() {
        const ROOM: &str = "!invite-older:localhost";
        const NEWER: &str = "!invite-newer:localhost";
        let (client, requests) = routed_client(
            ROOM,
            invites_answering(
                vec![
                    invites_response(&[NEWER], 2),
                    invites_response(&[NEWER, ROOM], 2),
                ],
                joined_rooms(&[]),
            ),
        )
        .await;
        let room = room_of(&client, ROOM);
        mark_invited(&room).await;

        assert_eq!(mark_rooms_left_elsewhere(&client).await, CheckOutcome::Done);

        assert_eq!(room.state(), RoomState::Invited);
        assert_eq!(
            invite_check_ranges(&requests),
            vec![json!([[0, 0]]), json!([[0, 1]])]
        );
    }

    /// Synapse refuses a list without `required_state`, even an empty one.
    #[tokio::test]
    async fn the_invite_check_sends_an_empty_required_state() {
        const ROOM: &str = "!invite-body:localhost";
        let (client, requests) = routed_client(
            ROOM,
            invites_answering(vec![invites_response(&[ROOM], 1)], joined_rooms(&[])),
        )
        .await;
        mark_invited(&room_of(&client, ROOM)).await;

        assert_eq!(mark_rooms_left_elsewhere(&client).await, CheckOutcome::Done);

        let bodies = requests.json_bodies("/org.matrix.simplified_msc3575/sync");
        assert_eq!(
            bodies,
            vec![json!({
                "conn_id": "meteor-invite-check",
                "lists": { "invites": {
                    "ranges": [[0, 0]],
                    "required_state": [],
                    "timeline_limit": 0,
                    "filters": { "is_invite": true },
                } },
            })]
        );
    }

    /// Another session accepts the invite after the server answered one of
    /// the two questions, and sync has yet to bring the join.
    #[tokio::test]
    async fn an_invite_accepted_elsewhere_between_the_questions_stays_invited() {
        const ROOM: &str = "!invite-accepted-meanwhile:localhost";
        let accepted = Arc::new(AtomicBool::new(false));
        let (client, _) = routed_client(ROOM, move |line: &str| {
            let body = if line.contains("/org.matrix.simplified_msc3575/sync") {
                if accepted.load(Ordering::SeqCst) {
                    invites_response(&[], 0)
                } else {
                    invites_response(&[ROOM], 1)
                }
            } else if line.starts_with("GET") && line.contains("/joined_rooms") {
                let joined: &[&str] = if accepted.load(Ordering::SeqCst) {
                    &[ROOM]
                } else {
                    &[]
                };
                json!({ "joined_rooms": joined })
            } else {
                return None;
            };
            accepted.store(true, Ordering::SeqCst);
            Some(Route::ok(body))
        })
        .await;
        let room = room_of(&client, ROOM);
        mark_invited(&room).await;

        assert_eq!(mark_rooms_left_elsewhere(&client).await, CheckOutcome::Done);

        assert_eq!(room.state(), RoomState::Invited);
    }

    /// A joined room the server no longer has and an invite, with the invite
    /// check answered by `invites`.
    async fn joined_and_invited_with_invites_answered(invites: Route) -> (Client, Room, Room) {
        const JOINED: &str = "!joined-left-elsewhere:localhost";
        const INVITED: &str = "!invited-unchecked:localhost";
        let invites = std::sync::Mutex::new(Some(invites));
        let sync_answered = AtomicBool::new(false);
        let (client, _) = routed_client(JOINED, move |line: &str| {
            if !line.contains("/org.matrix.simplified_msc3575/sync") {
                return joined_rooms(&[])(line);
            }
            if !sync_answered.swap(true, Ordering::SeqCst) {
                return Some(Route::ok(own_membership_response(INVITED, "invite", 2)));
            }
            invites
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .take()
        })
        .await;
        sync_once(&client).await;
        let joined = room_of(&client, JOINED);
        let invited = room_of(&client, INVITED);
        assert_eq!(joined.state(), RoomState::Joined);
        assert_eq!(invited.state(), RoomState::Invited);
        (client, joined, invited)
    }

    fn error_route(status: &'static str, errcode: &str) -> Route {
        Route {
            status,
            body: json!({ "errcode": errcode, "error": "" }).to_string(),
            delay: Duration::ZERO,
        }
    }

    #[tokio::test]
    async fn invites_a_server_cannot_list_stay_while_joined_rooms_are_checked() {
        let (client, joined, invited) = joined_and_invited_with_invites_answered(error_route(
            "404 Not Found",
            "M_UNRECOGNIZED",
        ))
        .await;

        assert_eq!(mark_rooms_left_elsewhere(&client).await, CheckOutcome::Done);

        assert_eq!(joined.state(), RoomState::Left);
        assert_eq!(invited.state(), RoomState::Invited);
    }

    #[tokio::test]
    async fn a_failed_invite_check_still_checks_joined_rooms_and_reports_the_failure() {
        let (client, joined, invited) = joined_and_invited_with_invites_answered(error_route(
            "500 Internal Server Error",
            "M_UNKNOWN",
        ))
        .await;

        assert_eq!(
            mark_rooms_left_elsewhere(&client).await,
            CheckOutcome::Failed
        );

        assert_eq!(joined.state(), RoomState::Left);
        assert_eq!(invited.state(), RoomState::Invited);
    }

    #[tokio::test]
    async fn without_invites_the_server_is_not_asked_for_them() {
        const ROOM: &str = "!no-invites:localhost";
        let (client, requests) = routed_client(ROOM, joined_rooms(&[ROOM])).await;

        assert_eq!(mark_rooms_left_elsewhere(&client).await, CheckOutcome::Done);

        assert!(invite_check_ranges(&requests).is_empty());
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
