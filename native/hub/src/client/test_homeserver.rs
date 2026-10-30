//! A minimal homeserver for tests that need a real SDK client and timeline:
//! it answers `/versions` and `/sync` with one joined room, forwards
//! `/messages` to the test, and rejects everything else with a 404.

use matrix_sdk::{
    Client, SessionMeta, SessionTokens, authentication::matrix::MatrixSession,
    config::SyncSettings, ruma::owned_user_id,
};
use serde_json::{Value, json};
use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

pub(super) const ROOM_ID: &str = "!room:localhost";
/// The room of [`recorded_client`], apart from [`ROOM_ID`] so that its tests
/// share no per-room state (typing, timelines) with the others.
pub(super) const RECORDED_ROOM_ID: &str = "!recorded:localhost";
const OWN_USER_ID: &str = "@me:localhost";

pub(super) fn text_event(event_id: &str, body: &str, timestamp: u64) -> Value {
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
pub(super) struct Route {
    pub status: &'static str,
    pub body: String,
    /// Before the answer; long enough stands in for a request that hangs.
    pub delay: Duration,
}

impl Route {
    pub(super) fn ok(body: Value) -> Self {
        Self {
            status: "200 OK",
            body: body.to_string(),
            delay: Duration::ZERO,
        }
    }
}

/// Answers a request line, or `None` to fall back to the server's own
/// handling.
pub(super) type RouteHandler = dyn Fn(&str) -> Option<Route> + Send + Sync;

/// Starts the server with `timeline` as the room's latest sync batch, logs
/// a client in and syncs once.
pub(super) async fn synced_client(
    timeline: Vec<Value>,
    messages: impl Fn() -> Value + Send + Sync + 'static,
) -> Client {
    synced_client_with_ephemeral(timeline, Vec::new(), messages).await
}

/// Like [`synced_client`], with `ephemeral` events such as `m.typing` in
/// every sync response.
pub(super) async fn synced_client_with_ephemeral(
    timeline: Vec<Value>,
    ephemeral: Vec<Value>,
    messages: impl Fn() -> Value + Send + Sync + 'static,
) -> Client {
    start(
        ROOM_ID,
        timeline,
        ephemeral,
        Arc::new(messages),
        "DEVICE",
        Requests::default(),
        None,
    )
    .await
}

/// The request lines a test homeserver received.
#[derive(Clone, Default)]
pub(super) struct Requests(Arc<Mutex<Vec<String>>>);

impl Requests {
    /// Every request but the ones that set up and sync the session.
    pub(super) fn beyond_sync(&self) -> Vec<String> {
        self.0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .iter()
            .filter(|line| !line.contains("/versions") && !line.contains("/sync"))
            .cloned()
            .collect()
    }

    fn record(&self, request_line: &str) {
        self.0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .push(request_line.to_owned());
    }
}

/// Like [`synced_client`] with an empty [`RECORDED_ROOM_ID`], logged in on
/// `device_id` and recording every request its homeserver receives.
pub(super) async fn recorded_client(device_id: &str) -> (Client, Requests) {
    let requests = Requests::default();
    let client = start(
        RECORDED_ROOM_ID,
        Vec::new(),
        Vec::new(),
        Arc::new(|| json!({})),
        device_id,
        requests.clone(),
        None,
    )
    .await;
    (client, requests)
}

/// A synced client with an empty `room_id` whose homeserver lets `routes`
/// answer what it does not handle itself, and records every request.
pub(super) async fn routed_client(
    room_id: &str,
    routes: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> (Client, Requests) {
    let requests = Requests::default();
    let client = start(
        room_id,
        Vec::new(),
        Vec::new(),
        Arc::new(|| json!({})),
        "DEVICE",
        requests.clone(),
        Some(Arc::new(routes)),
    )
    .await;
    (client, requests)
}

async fn start(
    room_id: &str,
    timeline: Vec<Value>,
    ephemeral: Vec<Value>,
    messages: Arc<MessagesHandler>,
    device_id: &str,
    requests: Requests,
    routes: Option<Arc<RouteHandler>>,
) -> Client {
    let listener = match TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("binding failed: {error:?}"),
    };
    let address = match listener.local_addr() {
        Ok(address) => address,
        Err(error) => panic!("reading the address failed: {error:?}"),
    };
    let sync = Arc::new(sync_response(room_id, timeline, ephemeral));
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(serve(
                stream,
                sync.clone(),
                messages.clone(),
                requests.clone(),
                routes.clone(),
            ));
        }
    });

    let client = match Client::builder()
        .homeserver_url(format!("http://{address}"))
        .build()
        .await
    {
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
            refresh_token: None,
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

fn sync_response(room_id: &str, timeline: Vec<Value>, ephemeral: Vec<Value>) -> Value {
    json!({
        "next_batch": "s1",
        "rooms": { "join": { room_id: {
            "state": { "events": [
                {
                    "type": "m.room.create",
                    "state_key": "",
                    "sender": OWN_USER_ID,
                    "event_id": "$create",
                    "origin_server_ts": 1,
                    "content": { "creator": OWN_USER_ID, "room_version": "10" },
                },
                {
                    "type": "m.room.member",
                    "state_key": OWN_USER_ID,
                    "sender": OWN_USER_ID,
                    "event_id": "$member",
                    "origin_server_ts": 2,
                    "content": { "membership": "join" },
                },
            ] },
            "timeline": { "events": timeline, "limited": true, "prev_batch": "p0" },
            "ephemeral": { "events": ephemeral },
        } } },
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
    routes: Option<Arc<RouteHandler>>,
) {
    let mut buffer = Vec::new();
    loop {
        let Some(request_line) = read_request(&mut stream, &mut buffer).await else {
            return;
        };
        requests.record(&request_line);
        let routed = routes.as_ref().and_then(|routes| routes(&request_line));
        let (status, body) = if let Some(route) = routed {
            tokio::time::sleep(route.delay).await;
            (route.status, route.body)
        } else if request_line.contains("/_matrix/client/versions") {
            ("200 OK", json!({ "versions": ["v1.11"] }).to_string())
        } else if request_line.contains("/sync") {
            ("200 OK", next_sync_response(&sync).to_string())
        } else if request_line.contains("/messages") {
            ("200 OK", messages().to_string())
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

/// Reads one request, returns its request line and drops its body.
async fn read_request(stream: &mut TcpStream, buffer: &mut Vec<u8>) -> Option<String> {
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
    let content_length = headers
        .lines()
        .find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case("content-length")
                .then(|| value.trim().parse::<usize>().ok())
                .flatten()
        })
        .unwrap_or(0);
    while buffer.len() < header_end + content_length {
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            return None;
        }
        buffer.extend_from_slice(&chunk[..read]);
    }
    buffer.drain(..header_end + content_length);
    headers.lines().next().map(ToOwned::to_owned)
}
