//! A minimal homeserver for tests that need a real SDK client and timeline:
//! it answers `/versions` and `/sync` with one joined room, forwards
//! `/messages` to the test, accepts or refuses state events and media
//! uploads, and rejects everything else with a 404.

use matrix_sdk::{
    Client, SessionMeta, SessionTokens,
    authentication::matrix::MatrixSession,
    config::{StoreConfig, SyncSettings},
    cross_process_lock::CrossProcessLockConfig,
    ruma::owned_user_id,
};
use matrix_sdk_base::event_cache::store::DynEventCacheStore;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;

pub(in crate::client) const ROOM_ID: &str = "!room:localhost";
/// The room of [`recorded_client`], apart from [`ROOM_ID`] so that its tests
/// share no per-room state (typing, timelines) with the others.
pub(in crate::client) const RECORDED_ROOM_ID: &str = "!recorded:localhost";
/// The room of [`profile_client`].
pub(in crate::client) const PROFILE_ROOM_ID: &str = "!profile:localhost";
/// The room of [`moderation_client`].
pub(in crate::client) const MODERATION_ROOM_ID: &str = "!moderation:localhost";
pub(in crate::client) const OWN_USER_ID: &str = "@me:localhost";

/// How the homeserver answers `PUT /state/...`.
#[derive(Clone, Copy)]
pub(in crate::client) enum StateWrites {
    Accept,
    /// As when the user's power level was lowered after the client last synced.
    Forbid,
}

pub(in crate::client) fn text_event(event_id: &str, body: &str, timestamp: u64) -> Value {
    json!({
        "type": "m.room.message",
        "sender": OWN_USER_ID,
        "event_id": event_id,
        "origin_server_ts": timestamp,
        "content": { "msgtype": "m.text", "body": body },
    })
}

type MessagesHandler = dyn Fn() -> Value + Send + Sync;

/// An answer to a request the server does not handle itself.
pub(in crate::client) struct Route {
    pub status: &'static str,
    pub body: String,
    /// Before the answer; long enough stands in for a request that hangs.
    pub delay: Duration,
}

impl Route {
    pub(in crate::client) fn ok(body: Value) -> Self {
        Self {
            status: "200 OK",
            body: body.to_string(),
            delay: Duration::ZERO,
        }
    }
}

/// Answers a request line sent with an access token, or `None` to fall back
/// to the server's own handling.
type RouteHandler = dyn Fn(&str, Option<&str>) -> Option<Route> + Send + Sync;

/// Starts the server with `timeline` as the room's latest sync batch, logs
/// a client in and syncs once.
pub(in crate::client) async fn synced_client(
    timeline: Vec<Value>,
    messages: impl Fn() -> Value + Send + Sync + 'static,
) -> Client {
    synced_client_with_ephemeral(timeline, Vec::new(), messages).await
}

/// Like [`synced_client`], with `ephemeral` events such as `m.typing` in
/// every sync response.
pub(in crate::client) async fn synced_client_with_ephemeral(
    timeline: Vec<Value>,
    ephemeral: Vec<Value>,
    messages: impl Fn() -> Value + Send + Sync + 'static,
) -> Client {
    start(Server {
        room_id: ROOM_ID,
        state: Vec::new(),
        timeline,
        ephemeral,
        messages: Arc::new(messages),
        device_id: "DEVICE",
        refresh_token: None,
        requests: Requests::default(),
        state_writes: StateWrites::Accept,
        routes: None,
        event_cache_store: None,
        room_account_data: Vec::new(),
        account_data: Vec::new(),
    })
    .await
}

/// Like [`synced_client`], with `room_account_data` such as `m.fully_read`
/// in every sync response.
pub(in crate::client) async fn synced_client_with_room_account_data(
    timeline: Vec<Value>,
    room_account_data: Vec<Value>,
    messages: impl Fn() -> Value + Send + Sync + 'static,
) -> Client {
    start(Server {
        room_id: ROOM_ID,
        state: Vec::new(),
        timeline,
        ephemeral: Vec::new(),
        messages: Arc::new(messages),
        device_id: "DEVICE",
        refresh_token: None,
        requests: Requests::default(),
        state_writes: StateWrites::Accept,
        routes: None,
        event_cache_store: None,
        room_account_data,
        account_data: Vec::new(),
    })
    .await
}

/// A synced client with `timeline`, `ephemeral` events and
/// `room_account_data` in [`ROOM_ID`], whose homeserver lets `routes` answer
/// what it does not handle itself, and records every request.
pub(in crate::client) async fn routed_client_with_room(
    timeline: Vec<Value>,
    ephemeral: Vec<Value>,
    room_account_data: Vec<Value>,
    routes: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> (Client, Requests) {
    let requests = Requests::default();
    let client = start(Server {
        room_id: ROOM_ID,
        state: Vec::new(),
        timeline,
        ephemeral,
        messages: Arc::new(|| json!({ "chunk": [] })),
        device_id: "DEVICE",
        refresh_token: None,
        requests: requests.clone(),
        state_writes: StateWrites::Accept,
        routes: Some(Arc::new(move |line: &str, _: Option<&str>| routes(line))),
        event_cache_store: None,
        room_account_data,
        account_data: Vec::new(),
    })
    .await;
    (client, requests)
}

/// Like [`routed_client`] with an empty [`ROOM_ID`], with the global
/// `account_data` in every sync response.
pub(in crate::client) async fn routed_client_with_account_data(
    account_data: Vec<Value>,
    routes: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> (Client, Requests) {
    let requests = Requests::default();
    let client = start(Server {
        room_id: ROOM_ID,
        state: Vec::new(),
        timeline: Vec::new(),
        ephemeral: Vec::new(),
        messages: Arc::new(|| json!({})),
        device_id: "DEVICE",
        refresh_token: None,
        requests: requests.clone(),
        state_writes: StateWrites::Accept,
        routes: Some(Arc::new(move |line: &str, _: Option<&str>| routes(line))),
        event_cache_store: None,
        room_account_data: Vec::new(),
        account_data,
    })
    .await;
    (client, requests)
}

/// The request lines and bodies a test homeserver received.
#[derive(Clone, Default)]
pub(in crate::client) struct Requests(
    Arc<Mutex<Vec<RecordedRequest>>>,
    Arc<Mutex<Vec<(String, HeldAnswers)>>>,
);

/// Answers kept from the client until a test releases them, which also shows
/// whether the client hung up on them in the meantime.
#[derive(Clone)]
pub(in crate::client) struct HeldAnswers {
    released: tokio::sync::watch::Sender<bool>,
    hung_up: tokio::sync::watch::Sender<bool>,
}

impl HeldAnswers {
    fn new() -> Self {
        Self {
            released: tokio::sync::watch::channel(false).0,
            hung_up: tokio::sync::watch::channel(false).0,
        }
    }

    pub(in crate::client) fn release(&self) {
        self.released.send_replace(true);
    }

    pub(in crate::client) async fn until_hung_up(&self) {
        let mut hung_up = self.hung_up.subscribe();
        let seen = hung_up.wait_for(|hung_up| *hung_up).await.is_ok();
        assert!(seen, "the held answers went away");
    }

    /// Returns whether the client is still there to get its answer.
    async fn wait(&self, stream: &TcpStream) -> bool {
        let mut released = self.released.subscribe();
        let mut next_byte = [0];
        tokio::select! {
            _ = released.wait_for(|released| *released) => true,
            _ = stream.peek(&mut next_byte) => {
                self.hung_up.send_replace(true);
                false
            }
        }
    }
}

struct RecordedRequest {
    line: String,
    body: Vec<u8>,
}

impl Requests {
    /// Keeps back the answers to requests whose line contains `fragment`.
    pub(in crate::client) fn hold(&self, fragment: &str) -> HeldAnswers {
        let held = HeldAnswers::new();
        self.1
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .push((fragment.to_owned(), held.clone()));
        held
    }

    fn held(&self, line: &str) -> Option<HeldAnswers> {
        self.1
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .iter()
            .find(|(fragment, _)| line.contains(fragment))
            .map(|(_, held)| held.clone())
    }

    /// Every request but the ones that set up and sync the session.
    pub(in crate::client) fn beyond_sync(&self) -> Vec<String> {
        self.0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .iter()
            .map(|request| &request.line)
            .filter(|line| !line.contains("/versions") && !line.contains("/sync"))
            .cloned()
            .collect()
    }

    /// Whether a request line contains `fragment`.
    pub(in crate::client) fn has(&self, fragment: &str) -> bool {
        self.beyond_sync()
            .iter()
            .any(|line| line.contains(fragment))
    }

    /// The JSON body of the latest request whose line contains `fragment`.
    pub(in crate::client) fn json_body(&self, fragment: &str) -> Option<Value> {
        self.0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .iter()
            .rev()
            .find(|request| request.line.contains(fragment))
            .and_then(|request| serde_json::from_slice(&request.body).ok())
    }

    /// The JSON bodies of every request whose line contains `fragment`, in
    /// the order they arrived.
    pub(in crate::client) fn json_bodies(&self, fragment: &str) -> Vec<Value> {
        self.0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .iter()
            .filter(|request| request.line.contains(fragment))
            .filter_map(|request| serde_json::from_slice(&request.body).ok())
            .collect()
    }

    fn record(&self, request_line: &str, body: Vec<u8>) {
        self.0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .push(RecordedRequest {
                line: request_line.to_owned(),
                body,
            });
    }
}

/// Like [`synced_client`] with an empty [`RECORDED_ROOM_ID`], logged in on
/// `device_id` and recording every request its homeserver receives.
pub(in crate::client) async fn recorded_client(device_id: &str) -> (Client, Requests) {
    let requests = Requests::default();
    let client = start(Server {
        room_id: RECORDED_ROOM_ID,
        state: Vec::new(),
        timeline: Vec::new(),
        ephemeral: Vec::new(),
        messages: Arc::new(|| json!({})),
        device_id,
        refresh_token: None,
        requests: requests.clone(),
        state_writes: StateWrites::Accept,
        routes: None,
        event_cache_store: None,
        room_account_data: Vec::new(),
        account_data: Vec::new(),
    })
    .await;
    (client, requests)
}

/// The room of [`focused_room_client`].
pub(crate) const FOCUSED_ROOM_ID: &str = "!focused:localhost";
/// The event `/context` loads the room of [`focused_room_client`] around.
pub(crate) const FOCUSED_EVENT_ID: &str = "$focused";

/// A synced client whose homeserver answers `/context` around
/// [`FOCUSED_EVENT_ID`] in [`FOCUSED_ROOM_ID`] with a few messages on each
/// side, as when a room opens on unread messages the live timeline has not
/// loaded.
pub(crate) async fn focused_room_client() -> Client {
    let (client, _) = routed_client(FOCUSED_ROOM_ID, |line| {
        line.contains("/context/").then(|| {
            let around = |range: std::ops::Range<u64>| {
                range
                    .map(|index| text_event(&format!("$around{index}"), "Around", index))
                    .collect::<Vec<_>>()
            };
            Route::ok(json!({
                "event": text_event(FOCUSED_EVENT_ID, "Focused", 10),
                "events_before": around(0..5),
                "events_after": around(11..16),
                "start": "before",
                "end": "after",
                "state": [],
            }))
        })
    })
    .await;
    client
}

/// A synced client with an empty `room_id` whose homeserver lets `routes`
/// answer what it does not handle itself, and records every request.
pub(in crate::client) async fn routed_client(
    room_id: &str,
    routes: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> (Client, Requests) {
    let requests = Requests::default();
    let client = start(Server {
        room_id,
        state: Vec::new(),
        timeline: Vec::new(),
        ephemeral: Vec::new(),
        messages: Arc::new(|| json!({})),
        device_id: "DEVICE",
        refresh_token: None,
        requests: requests.clone(),
        state_writes: StateWrites::Accept,
        routes: Some(Arc::new(move |line: &str, _: Option<&str>| routes(line))),
        event_cache_store: None,
        room_account_data: Vec::new(),
        account_data: Vec::new(),
    })
    .await;
    (client, requests)
}

/// Like [`routed_client`], keeping the event cache in `event_cache_store`.
pub(in crate::client) async fn routed_client_with_event_cache_store(
    room_id: &str,
    event_cache_store: Arc<DynEventCacheStore>,
    routes: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> (Client, Requests) {
    let requests = Requests::default();
    let client = start(Server {
        room_id,
        state: Vec::new(),
        timeline: Vec::new(),
        ephemeral: Vec::new(),
        messages: Arc::new(|| json!({})),
        device_id: "DEVICE",
        refresh_token: None,
        requests: requests.clone(),
        state_writes: StateWrites::Accept,
        routes: Some(Arc::new(move |line: &str, _: Option<&str>| routes(line))),
        event_cache_store: Some(event_cache_store),
        room_account_data: Vec::new(),
        account_data: Vec::new(),
    })
    .await;
    (client, requests)
}

/// A client synced with `timeline` as the latest events of the encrypted
/// [`ROOM_ID`], keeping its event cache in `event_cache_store`, whose
/// homeserver lets `routes` answer what it does not handle itself, such as
/// `/messages`.
pub(in crate::client) async fn encrypted_room_client(
    timeline: Vec<Value>,
    event_cache_store: Arc<DynEventCacheStore>,
    routes: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> (Client, Requests) {
    let requests = Requests::default();
    let client = start(Server {
        room_id: ROOM_ID,
        state: vec![json!({
            "type": "m.room.encryption",
            "state_key": "",
            "sender": OWN_USER_ID,
            "event_id": "$encryption",
            "origin_server_ts": 1,
            "content": { "algorithm": "m.megolm.v1.aes-sha2" },
        })],
        timeline,
        ephemeral: Vec::new(),
        messages: Arc::new(|| json!({ "chunk": [] })),
        device_id: "DEVICE",
        refresh_token: None,
        requests: requests.clone(),
        state_writes: StateWrites::Accept,
        routes: Some(Arc::new(move |line: &str, _: Option<&str>| routes(line))),
        event_cache_store: Some(event_cache_store),
        room_account_data: Vec::new(),
        account_data: Vec::new(),
    })
    .await;
    (client, requests)
}

/// A synced client with an empty `room_id`, logged in with a refresh token,
/// whose homeserver lets `routes` answer what it does not handle itself
/// given the access token each request carries, and records every request.
pub(in crate::client) async fn refreshing_client(
    room_id: &str,
    routes: impl Fn(&str, Option<&str>) -> Option<Route> + Send + Sync + 'static,
) -> (Client, Requests) {
    let requests = Requests::default();
    let client = start(Server {
        room_id,
        state: Vec::new(),
        timeline: Vec::new(),
        ephemeral: Vec::new(),
        messages: Arc::new(|| json!({})),
        device_id: "DEVICE",
        refresh_token: Some("refresh"),
        requests: requests.clone(),
        state_writes: StateWrites::Accept,
        routes: Some(Arc::new(routes)),
        event_cache_store: None,
        room_account_data: Vec::new(),
        account_data: Vec::new(),
    })
    .await;
    (client, requests)
}

/// A client joined to [`PROFILE_ROOM_ID`], whose state also holds `state`
/// (e.g. power levels), recording every request its homeserver receives.
pub(in crate::client) async fn profile_client(
    state: Vec<Value>,
    state_writes: StateWrites,
) -> (Client, Requests) {
    let requests = Requests::default();
    let client = start(Server {
        room_id: PROFILE_ROOM_ID,
        state,
        timeline: Vec::new(),
        ephemeral: Vec::new(),
        messages: Arc::new(|| json!({})),
        device_id: "PROFILE",
        refresh_token: None,
        requests: requests.clone(),
        state_writes,
        routes: None,
        event_cache_store: None,
        room_account_data: Vec::new(),
        account_data: Vec::new(),
    })
    .await;
    (client, requests)
}

/// A client joined to [`MODERATION_ROOM_ID`] whose state also holds `state`
/// (other members, power levels). Its homeserver lists the members in
/// `state` on `/members` and lets `routes` answer the moderation requests,
/// recording every request it receives.
pub(in crate::client) async fn moderation_client(
    state: Vec<Value>,
    state_writes: StateWrites,
    routes: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> (Client, Requests) {
    let mut members = vec![own_member_event()];
    members.extend(
        state
            .iter()
            .filter(|event| event["type"] == "m.room.member")
            .cloned(),
    );
    let members = json!({ "chunk": members });
    let requests = Requests::default();
    let client = start(Server {
        room_id: MODERATION_ROOM_ID,
        state,
        timeline: Vec::new(),
        ephemeral: Vec::new(),
        messages: Arc::new(|| json!({})),
        device_id: "MODERATION",
        refresh_token: None,
        requests: requests.clone(),
        state_writes,
        routes: Some(Arc::new(move |line: &str, _: Option<&str>| {
            if line.starts_with("GET") && line.contains("/members") {
                Some(Route::ok(members.clone()))
            } else {
                routes(line)
            }
        })),
        event_cache_store: None,
        room_account_data: Vec::new(),
        account_data: Vec::new(),
    })
    .await;
    (client, requests)
}

/// A synced client joined to `room_id` whose state also holds `state`
/// (other members, encryption). Its homeserver lists the members in `state`
/// on `/members`, records every request in `requests` before answering it,
/// and lets `routes` answer what it does not handle itself; `routes` may read
/// `requests` to answer with what the client uploaded.
pub(in crate::client) async fn routed_client_with_state(
    room_id: &str,
    state: Vec<Value>,
    requests: Requests,
    routes: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> Client {
    let mut members = vec![own_member_event()];
    members.extend(
        state
            .iter()
            .filter(|event| event["type"] == "m.room.member")
            .cloned(),
    );
    let members = json!({ "chunk": members });
    start(Server {
        room_id,
        state,
        timeline: Vec::new(),
        ephemeral: Vec::new(),
        messages: Arc::new(|| json!({})),
        device_id: "DEVICE",
        refresh_token: None,
        requests,
        state_writes: StateWrites::Accept,
        routes: Some(Arc::new(move |line: &str, _: Option<&str>| {
            if line.starts_with("GET") && line.contains("/members") {
                Some(Route::ok(members.clone()))
            } else {
                routes(line)
            }
        })),
        event_cache_store: None,
        room_account_data: Vec::new(),
        account_data: Vec::new(),
    })
    .await
}

/// A synced client whose direct chat `room_id` with `other_user_id` holds
/// `state` (the other member) and `timeline`. Its homeserver lists the
/// members in `state` on `/members` and serves the events of `timeline` on
/// `/event`, and answers sliding sync with `sliding_sync`, if any.
pub(in crate::client) async fn direct_chat_client(
    room_id: &str,
    other_user_id: &str,
    state: Vec<Value>,
    timeline: Vec<Value>,
    sliding_sync: Option<Value>,
) -> Client {
    let mut members = vec![own_member_event()];
    members.extend(
        state
            .iter()
            .filter(|event| event["type"] == "m.room.member")
            .cloned(),
    );
    let members = json!({ "chunk": members });
    let events = timeline.clone();
    start(Server {
        room_id,
        state,
        timeline,
        ephemeral: Vec::new(),
        messages: Arc::new(|| json!({})),
        device_id: "DIRECT",
        refresh_token: None,
        requests: Requests::default(),
        state_writes: StateWrites::Accept,
        routes: Some(Arc::new(move |line: &str, _: Option<&str>| {
            if line.contains("/org.matrix.simplified_msc3575/sync") {
                sliding_sync.clone().map(Route::ok)
            } else if !line.starts_with("GET") {
                None
            } else if line.contains("/members") {
                Some(Route::ok(members.clone()))
            } else if line.contains("/event/") {
                events
                    .iter()
                    .find(|event| {
                        event["event_id"]
                            .as_str()
                            .is_some_and(|id| line.contains(id.trim_start_matches('$')))
                    })
                    .map(|event| Route::ok(event.clone()))
            } else {
                None
            }
        })),
        event_cache_store: None,
        room_account_data: Vec::new(),
        account_data: vec![json!({
            "type": "m.direct",
            "content": { other_user_id: [room_id] },
        })],
    })
    .await
}

/// A synced client with one direct chat with `other_user_id` per entry of
/// `chats`: its room id and the other user's membership there. Every chat is
/// listed in `m.direct`, and `/members` lists both members of each.
pub(in crate::client) async fn direct_chats_client(
    other_user_id: &str,
    chats: &[(&str, &str)],
) -> Client {
    let member_of = |membership: &str| {
        json!({
            "type": "m.room.member",
            "state_key": other_user_id,
            "sender": other_user_id,
            "event_id": format!("$member-{membership}"),
            "origin_server_ts": 3,
            "content": { "membership": membership },
        })
    };
    let members_by_room: Vec<(String, Value)> = chats
        .iter()
        .map(|(room_id, membership)| {
            let members = json!({ "chunk": [own_member_event(), member_of(membership)] });
            ((*room_id).to_owned(), members)
        })
        .collect();
    let room_ids: Vec<&str> = chats.iter().map(|(room_id, _)| *room_id).collect();
    let extra_rooms: Vec<(String, Value)> = chats
        .iter()
        .skip(1)
        .map(|(room_id, membership)| {
            let sync = sync_response(room_id, vec![member_of(membership)], Vec::new(), Vec::new());
            (
                (*room_id).to_owned(),
                sync["rooms"]["join"][*room_id].clone(),
            )
        })
        .collect();
    let Some((first_room_id, first_membership)) = chats.first() else {
        panic!("a direct chat is needed");
    };
    start_with_sync(
        Server {
            room_id: first_room_id,
            state: vec![member_of(first_membership)],
            timeline: Vec::new(),
            ephemeral: Vec::new(),
            messages: Arc::new(|| json!({})),
            device_id: "DIRECTS",
            refresh_token: None,
            requests: Requests::default(),
            state_writes: StateWrites::Accept,
            routes: Some(Arc::new(move |line: &str, _: Option<&str>| {
                members_by_room
                    .iter()
                    .find(|(room_id, _)| {
                        let encoded = room_id.replace('!', "%21").replace(':', "%3A");
                        line.starts_with("GET")
                            && line.contains("/members")
                            && (line.contains(room_id.as_str()) || line.contains(&encoded))
                    })
                    .map(|(_, members)| Route::ok(members.clone()))
            })),
            event_cache_store: None,
            room_account_data: Vec::new(),
            account_data: vec![json!({
                "type": "m.direct",
                "content": { other_user_id: room_ids },
            })],
        },
        |sync| {
            for (room_id, room) in extra_rooms {
                sync["rooms"]["join"][room_id] = room;
            }
        },
    )
    .await
}

struct Server<'a> {
    room_id: &'a str,
    state: Vec<Value>,
    timeline: Vec<Value>,
    ephemeral: Vec<Value>,
    messages: Arc<MessagesHandler>,
    device_id: &'a str,
    refresh_token: Option<&'a str>,
    requests: Requests,
    state_writes: StateWrites,
    routes: Option<Arc<RouteHandler>>,
    event_cache_store: Option<Arc<DynEventCacheStore>>,
    /// Global account data, such as `m.direct`.
    account_data: Vec<Value>,
    /// Account data of the room, such as `m.fully_read`.
    room_account_data: Vec<Value>,
}

async fn start(server: Server<'_>) -> Client {
    start_with_sync(server, |_| {}).await
}

/// A synced client that is invited to `room_id` with `invite_state` and has
/// joined only the empty [`ROOM_ID`].
pub(in crate::client) async fn invited_client(room_id: &str, invite_state: Vec<Value>) -> Client {
    invited_client_with_account_data(room_id, invite_state, Vec::new()).await
}

/// Like [`invited_client`], with `m.direct` listing the room as a direct chat
/// with `other_user_id`.
pub(in crate::client) async fn invited_direct_chat_client(
    room_id: &str,
    other_user_id: &str,
    invite_state: Vec<Value>,
) -> Client {
    let direct = json!({
        "type": "m.direct",
        "content": { other_user_id: [room_id] },
    });
    invited_client_with_account_data(room_id, invite_state, vec![direct]).await
}

async fn invited_client_with_account_data(
    room_id: &str,
    invite_state: Vec<Value>,
    account_data: Vec<Value>,
) -> Client {
    let room_id = room_id.to_owned();
    start_with_sync(
        Server {
            room_id: ROOM_ID,
            state: Vec::new(),
            timeline: Vec::new(),
            ephemeral: Vec::new(),
            messages: Arc::new(|| json!({})),
            device_id: "DEVICE",
            refresh_token: None,
            requests: Requests::default(),
            state_writes: StateWrites::Accept,
            routes: None,
            event_cache_store: None,
            room_account_data: Vec::new(),
            account_data,
        },
        move |sync| {
            sync["rooms"]["invite"][room_id] =
                json!({ "invite_state": { "events": invite_state } });
        },
    )
    .await
}

/// Serves plain HTTP on a local port and returns its address, answering each
/// request with the status line and body `answer` gives for its request line.
/// For addresses that are not a homeserver the client is signed in to.
pub(in crate::client) async fn plain_http_server(
    answer: impl Fn(&str) -> (&'static str, String) + Send + Sync + 'static,
) -> String {
    let listener = match TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("binding the server failed: {error}"),
    };
    let address = match listener.local_addr() {
        Ok(address) => address,
        Err(error) => panic!("the server has no address: {error}"),
    };
    let answer = Arc::new(answer);
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let answer = answer.clone();
            tokio::spawn(async move {
                let mut buffer = vec![0; 8192];
                let Ok(read) = stream.read(&mut buffer).await else {
                    return;
                };
                let request = String::from_utf8_lossy(&buffer[..read]);
                let (status, body) = answer(request.lines().next().unwrap_or_default());
                let response = format!(
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(response.as_bytes()).await;
            });
        }
    });
    format!("http://{address}")
}

/// Like [`start`], with every sync response changed by `customize`.
async fn start_with_sync(server: Server<'_>, customize: impl FnOnce(&mut Value)) -> Client {
    let Server {
        room_id,
        state,
        timeline,
        ephemeral,
        messages,
        device_id,
        refresh_token,
        requests,
        state_writes,
        routes,
        event_cache_store,
        account_data,
        room_account_data,
    } = server;
    let listener = match TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("binding failed: {error:?}"),
    };
    let address = match listener.local_addr() {
        Ok(address) => address,
        Err(error) => panic!("reading the address failed: {error:?}"),
    };
    let mut sync = sync_response(room_id, state, timeline, ephemeral);
    sync["account_data"] = json!({ "events": account_data });
    sync["rooms"]["join"][room_id]["account_data"] = json!({ "events": room_account_data });
    customize(&mut sync);
    let sync = Arc::new(sync);
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(serve(
                stream,
                sync.clone(),
                messages.clone(),
                requests.clone(),
                state_writes,
                routes.clone(),
            ));
        }
    });

    let mut builder = Client::builder().homeserver_url(format!("http://{address}"));
    if let Some(event_cache_store) = event_cache_store {
        builder = builder.store_config(
            StoreConfig::new(CrossProcessLockConfig::SingleProcess)
                .event_cache_store(event_cache_store),
        );
    }
    let client = match builder.build().await {
        Ok(client) => client,
        Err(error) => panic!("building the client failed: {error:?}"),
    };
    let session = MatrixSession {
        meta: SessionMeta {
            user_id: owned_user_id!("@me:localhost"),
            device_id: device_id.into(),
        },
        tokens: SessionTokens {
            access_token: "token".to_owned(),
            refresh_token: refresh_token.map(str::to_owned),
        },
    };
    if let Err(error) = client.restore_session(session).await {
        panic!("restoring the session failed: {error:?}");
    }
    if let Err(error) = client.event_cache().subscribe() {
        panic!("subscribing the event cache failed: {error:?}");
    }
    if let Err(error) = client.sync_once(SyncSettings::new()).await {
        panic!("syncing failed: {error:?}");
    }
    client
}

fn sync_response(
    room_id: &str,
    extra_state: Vec<Value>,
    timeline: Vec<Value>,
    ephemeral: Vec<Value>,
) -> Value {
    let mut state = vec![
        json!({
            "type": "m.room.create",
            "state_key": "",
            "sender": OWN_USER_ID,
            "event_id": "$create",
            "origin_server_ts": 1,
            "content": { "creator": OWN_USER_ID, "room_version": "10" },
        }),
        own_member_event(),
    ];
    // The SDK keeps the first create event it sees, so one in `extra_state`
    // replaces the default.
    if extra_state
        .iter()
        .any(|event| event["type"] == "m.room.create")
    {
        state.remove(0);
    }
    state.extend(extra_state);
    json!({
        "next_batch": "s1",
        "rooms": { "join": { room_id: {
            "state": { "events": state },
            "timeline": { "events": timeline, "limited": true, "prev_batch": "p0" },
            "ephemeral": { "events": ephemeral },
        } } },
    })
}

fn own_member_event() -> Value {
    json!({
        "type": "m.room.member",
        "state_key": OWN_USER_ID,
        "sender": OWN_USER_ID,
        "event_id": "$member",
        "origin_server_ts": 2,
        "content": { "membership": "join" },
    })
}

/// The SDK skips a response whose batch token it already has, so every
/// sync gets a fresh one.
fn next_sync_response(sync: &Value) -> Value {
    static BATCHES: AtomicU64 = AtomicU64::new(1);
    let mut response = sync.clone();
    response["next_batch"] = json!(format!("s{}", BATCHES.fetch_add(1, Ordering::Relaxed)));
    response
}

async fn serve(
    mut stream: TcpStream,
    sync: Arc<Value>,
    messages: Arc<MessagesHandler>,
    requests: Requests,
    state_writes: StateWrites,
    routes: Option<Arc<RouteHandler>>,
) {
    let mut buffer = Vec::new();
    loop {
        let Some(request) = read_request_with_token(&mut stream, &mut buffer).await else {
            return;
        };
        let (request_line, access_token) = (request.line, request.access_token);
        requests.record(&request_line, request.body);
        let routed = routes
            .as_ref()
            .and_then(|routes| routes(&request_line, access_token.as_deref()));
        if let Some(held) = requests.held(&request_line)
            && !held.wait(&stream).await
        {
            return;
        }
        let (status, body) = if let Some(route) = routed {
            tokio::time::sleep(route.delay).await;
            (route.status, route.body)
        } else if request_line.contains("/_matrix/client/versions") {
            ("200 OK", json!({ "versions": ["v1.11"] }).to_string())
        } else if request_line.contains("/sync") {
            ("200 OK", next_sync_response(&sync).to_string())
        } else if request_line.contains("/messages") {
            ("200 OK", messages().to_string())
        } else if request_line.starts_with("PUT") && request_line.contains("/state/") {
            match state_writes {
                StateWrites::Accept => ("200 OK", json!({ "event_id": "$sent" }).to_string()),
                StateWrites::Forbid => (
                    "403 Forbidden",
                    json!({ "errcode": "M_FORBIDDEN", "error": "power level too low" }).to_string(),
                ),
            }
        } else if request_line.contains("/media/config") {
            ("200 OK", json!({ "m.upload.size": 1_000_000 }).to_string())
        } else if request_line.starts_with("POST") && request_line.contains("/media/v3/upload") {
            (
                "200 OK",
                json!({ "content_uri": "mxc://localhost/uploaded" }).to_string(),
            )
        } else {
            (
                "404 Not Found",
                json!({ "errcode": "M_NOT_FOUND", "error": "not here" }).to_string(),
            )
        };
        let response = format!(
            "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{body}",
            body.len()
        );
        if stream.write_all(response.as_bytes()).await.is_err() {
            return;
        }
    }
}

/// A server for tests of the session itself, which no client is logged in to
/// yet: `answer` gets each request's line and access token, and the server
/// records them all. Returns its URL.
pub(in crate::client) async fn scripted_server(
    answer: impl Fn(&str, Option<&str>) -> Route + Send + Sync + 'static,
) -> (String, Requests) {
    let (_, never_waited_on) = watch::channel(true);
    scripted_server_holding("", never_waited_on, answer).await
}

/// Like [`scripted_server`], keeping the answers to requests whose line
/// contains `held` back until `released` turns true.
pub(in crate::client) async fn scripted_server_holding(
    held: &'static str,
    released: watch::Receiver<bool>,
    answer: impl Fn(&str, Option<&str>) -> Route + Send + Sync + 'static,
) -> (String, Requests) {
    let listener = match TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("binding the test server failed: {error}"),
    };
    let url = match listener.local_addr() {
        Ok(address) => format!("http://{address}"),
        Err(error) => panic!("the test server has no address: {error}"),
    };
    let requests = Requests::default();
    let recorded = requests.clone();
    let answer = Arc::new(answer);
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let recorded = recorded.clone();
            let answer = answer.clone();
            let mut released = released.clone();
            tokio::spawn(async move {
                let mut buffer = Vec::new();
                while let Some(request) = read_request_with_token(&mut stream, &mut buffer).await {
                    let is_held = request.line.contains(held);
                    let route = answer(&request.line, request.access_token.as_deref());
                    recorded.record(&request.line, request.body);
                    if is_held && released.wait_for(|released| *released).await.is_err() {
                        return;
                    }
                    let response = format!(
                        "HTTP/1.1 {}\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{}",
                        route.status,
                        route.body.len(),
                        route.body
                    );
                    if stream.write_all(response.as_bytes()).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    (url, requests)
}

/// Reads one request and returns its request line and body.
pub(in crate::client) async fn read_request(
    stream: &mut TcpStream,
    buffer: &mut Vec<u8>,
) -> Option<(String, Vec<u8>)> {
    let request = read_request_with_token(stream, buffer).await?;
    Some((request.line, request.body))
}

struct Request {
    line: String,
    access_token: Option<String>,
    body: Vec<u8>,
}

async fn read_request_with_token(stream: &mut TcpStream, buffer: &mut Vec<u8>) -> Option<Request> {
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        if let Some(position) = buffer.windows(4).position(|window| window == b"\r\n\r\n") {
            break position + 4;
        }
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            return None;
        }
        buffer.extend_from_slice(&chunk[..read]);
    };
    let headers = String::from_utf8_lossy(&buffer[..header_end]).to_string();
    let header = |wanted: &str| {
        headers.lines().find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case(wanted)
                .then(|| value.trim().to_owned())
        })
    };
    let content_length = header("content-length")
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(0);
    let access_token =
        header("authorization").and_then(|value| value.strip_prefix("Bearer ").map(str::to_owned));
    let line = headers.lines().next()?.to_owned();
    if line.contains("/media/v3/upload")
        && let Some(sink) = current_upload_sink()
    {
        buffer.drain(..header_end);
        sink.drain(stream, buffer, content_length).await?;
        return Some(Request {
            line,
            access_token,
            body: Vec::new(),
        });
    }
    while buffer.len() < header_end + content_length {
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            return None;
        }
        buffer.extend_from_slice(&chunk[..read]);
    }
    let body = buffer[header_end..header_end + content_length].to_vec();
    buffer.drain(..header_end + content_length);
    Some(Request {
        line,
        access_token,
        body,
    })
}

/// Takes the bodies of media uploads as they arrive instead of buffering
/// them, for tests of files too large to keep or of uploads held halfway.
/// Process-wide, which nextest makes per test.
#[derive(Default)]
pub(in crate::client) struct UploadSink {
    received: AtomicU64,
    hash: Mutex<Sha256>,
    /// Stops reading once this many bytes arrived, until [`Self::resume`].
    hold_at: AtomicU64,
    resume: tokio::sync::Notify,
    copy: Mutex<Option<std::fs::File>>,
}

static UPLOAD_SINK: Mutex<Option<Arc<UploadSink>>> = Mutex::new(None);

fn current_upload_sink() -> Option<Arc<UploadSink>> {
    UPLOAD_SINK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone()
}

impl UploadSink {
    pub(in crate::client) fn install() -> Arc<Self> {
        let sink = Arc::new(Self {
            hold_at: AtomicU64::new(u64::MAX),
            ..Self::default()
        });
        *UPLOAD_SINK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(sink.clone());
        sink
    }

    pub(in crate::client) fn hold_at(&self, bytes: u64) {
        self.hold_at.store(bytes, Ordering::SeqCst);
    }

    pub(in crate::client) fn resume(&self) {
        self.hold_at.store(u64::MAX, Ordering::SeqCst);
        self.resume.notify_waiters();
    }

    pub(in crate::client) fn copy_to(&self, file: std::fs::File) {
        *self
            .copy
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(file);
    }

    pub(in crate::client) fn received(&self) -> u64 {
        self.received.load(Ordering::SeqCst)
    }

    pub(in crate::client) fn sha256(&self) -> Vec<u8> {
        self.hash
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone()
            .finalize()
            .to_vec()
    }

    fn take(&self, bytes: &[u8]) {
        self.received
            .fetch_add(bytes.len() as u64, Ordering::SeqCst);
        self.hash
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .update(bytes);
        if let Some(copy) = self
            .copy
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .as_mut()
            && let Err(error) = std::io::Write::write_all(copy, bytes)
        {
            panic!("copying the upload failed: {error:?}");
        }
    }

    async fn drain(
        &self,
        stream: &mut TcpStream,
        buffer: &mut Vec<u8>,
        length: usize,
    ) -> Option<()> {
        let mut left = length;
        let buffered = left.min(buffer.len());
        self.take(&buffer[..buffered]);
        buffer.drain(..buffered);
        left -= buffered;
        let mut chunk = vec![0u8; 64 * 1024];
        while left > 0 {
            while self.received() >= self.hold_at.load(Ordering::SeqCst) {
                let resumed = self.resume.notified();
                if self.hold_at.load(Ordering::SeqCst) == u64::MAX {
                    break;
                }
                resumed.await;
            }
            let wanted = left.min(chunk.len());
            let read = stream.read(&mut chunk[..wanted]).await.ok()?;
            if read == 0 {
                return None;
            }
            self.take(&chunk[..read]);
            left -= read;
        }
        Some(())
    }
}
