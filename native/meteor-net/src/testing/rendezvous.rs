//! The rendezvous sessions of a homeserver, in both shapes Meteor speaks:
//! the 2024 MSC4108 one keyed by ETags and the MSC4388 one keyed by sequence
//! tokens. A test mounts it into its own server and can end or disturb a
//! session at a chosen moment, which no real server does on demand.

use super::server::{Asked, Route};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, SystemTime},
};
use tokio::sync::watch;

const ETAG_PATH: &str = "/_matrix/client/unstable/org.matrix.msc4108/rendezvous";
const SEQUENCED_PATH: &str = "/_matrix/client/unstable/io.element.msc4388/rendezvous";

#[derive(Clone)]
pub struct FakeRendezvous {
    state: Arc<Mutex<State>>,
    open: watch::Sender<usize>,
    answered: watch::Sender<u64>,
}

struct State {
    sessions: BTreeMap<String, Session>,
    created: u64,
    time_to_live: Duration,
    sequenced_available: bool,
    creating_needs_token: bool,
}

struct Session {
    data: String,
    version: u64,
    /// The transaction that wrote each version, so that a payload sent twice
    /// is taken once.
    written_by: Option<(String, u64)>,
    /// Whether what was written last was fetched, and whether whoever
    /// fetched it came back for more.
    fetched: bool,
    taken: bool,
}

impl Default for FakeRendezvous {
    fn default() -> Self {
        Self {
            state: Arc::new(Mutex::new(State {
                sessions: BTreeMap::new(),
                created: 0,
                time_to_live: Duration::from_secs(120),
                sequenced_available: true,
                creating_needs_token: false,
            })),
            open: watch::Sender::new(0),
            answered: watch::Sender::new(0),
        }
    }
}

impl FakeRendezvous {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// How long a session lives from each answer on.
    pub fn living_for(self, time_to_live: Duration) -> Self {
        self.state().time_to_live = time_to_live;
        self
    }

    /// Without the MSC4388 endpoints, like a server that only has the older
    /// ones.
    pub fn without_sequenced(self) -> Self {
        self.state().sequenced_available = false;
        self
    }

    /// Lets only signed-in users create MSC4388 sessions.
    pub fn creating_with_token_only(self) -> Self {
        self.state().creating_needs_token = true;
        self
    }

    /// Drops every session before its time is up, as when a device ends it.
    pub fn end_all(&self) {
        self.state().sessions.clear();
        self.open.send_replace(0);
    }

    /// The payloads of the sessions that exist.
    pub fn payloads(&self) -> Vec<String> {
        self.state()
            .sessions
            .values()
            .map(|session| session.data.clone())
            .collect()
    }

    /// How many sessions exist.
    pub fn open(&self) -> usize {
        self.state().sessions.len()
    }

    /// Waits until `count` sessions exist, as a device closes its session
    /// after it said how the attempt ended.
    pub async fn until_open(&self, count: usize) {
        let mut open = self.open.subscribe();
        let reached = open.wait_for(|open| *open == count).await;
        assert!(reached.is_ok(), "the sessions are gone");
    }

    /// Waits until the other side has what was written last into every
    /// session: a client asks again only once it is done with an answer.
    pub async fn until_taken(&self) {
        let mut answered = self.answered.subscribe();
        loop {
            if self.state().sessions.values().all(|session| session.taken) {
                return;
            }
            assert!(answered.changed().await.is_ok(), "the sessions are gone");
        }
    }

    /// Writes into every session as someone who is neither side would.
    pub fn intrude(&self, data: &str) {
        for session in self.state().sessions.values_mut() {
            session.data = data.to_owned();
            session.version += 1;
            session.written_by = None;
            session.wrote();
        }
    }

    /// The answer to `asked` if it is for a rendezvous endpoint.
    pub fn answer(&self, asked: &Asked) -> Option<Route> {
        let (method, path) = asked.target();
        let route = if let Some(rest) = path.strip_prefix(ETAG_PATH) {
            self.answer_etag(asked, method, rest.trim_start_matches('/'))
        } else {
            let rest = path.strip_prefix(SEQUENCED_PATH)?;
            self.answer_sequenced(asked, method, rest.trim_start_matches('/'))
        };
        self.open.send_replace(self.open());
        self.answered.send_modify(|answered| *answered += 1);
        Some(route)
    }

    fn answer_etag(&self, asked: &Asked, method: &str, id: &str) -> Route {
        let mut state = self.state();
        let lives = state.time_to_live;
        let headed = |route: Route, version: u64| {
            let now = SystemTime::now();
            route
                .with_header("etag", &format!("\"{version}\""))
                .with_header("date", &httpdate::fmt_http_date(now))
                .with_header("expires", &httpdate::fmt_http_date(now + lives))
        };
        // Synapse turns these away as well, and an HTTP client leaves the
        // header out of a request without a body unless told otherwise.
        if matches!(method, "POST" | "PUT") && asked.header("content-length").is_none() {
            return Route::with_status(
                "400 Bad Request",
                json!({ "errcode": "M_MISSING_PARAM", "error": "Missing required header: content-length" }),
            );
        }
        if method == "POST" && id.is_empty() {
            let id = state.create();
            let host = asked.header("host").unwrap_or_default();
            let url = format!("http://{host}{ETAG_PATH}/{id}");
            return headed(Route::with_status("201 Created", json!({ "url": url })), 0);
        }
        let Some(session) = state.sessions.get_mut(id) else {
            return not_found();
        };
        let tag = format!("\"{}\"", session.version);
        match method {
            "GET" if asked.header("if-none-match") == Some(&tag) => {
                session.taken = session.fetched;
                headed(Route::page("304 Not Modified", ""), session.version)
            }
            "GET" => {
                session.asked();
                headed(Route::page("200 OK", &session.data), session.version)
            }
            "PUT" if asked.header("if-match") != Some(&tag) => headed(
                Route::with_status(
                    "412 Precondition Failed",
                    json!({ "errcode": "M_UNKNOWN", "error": "the ETag is not the current one" }),
                ),
                session.version,
            ),
            "PUT" => {
                session.data = String::from_utf8_lossy(&asked.body).into_owned();
                session.version += 1;
                session.wrote();
                headed(Route::page("202 Accepted", ""), session.version)
            }
            "DELETE" => {
                state.sessions.remove(id);
                Route::page("204 No Content", "")
            }
            _ => not_found(),
        }
    }

    fn answer_sequenced(&self, asked: &Asked, method: &str, rest: &str) -> Route {
        let mut state = self.state();
        if !state.sequenced_available {
            return Route::with_status(
                "404 Not Found",
                json!({ "errcode": "M_UNRECOGNIZED", "error": "Unrecognized request" }),
            );
        }
        let may_create = !state.creating_needs_token || asked.access_token.is_some();
        let expires_in_ms = u64::try_from(state.time_to_live.as_millis()).unwrap_or(u64::MAX);
        let (id, transaction) = match rest.split_once('/') {
            Some((id, transaction)) => (id, Some(transaction)),
            None => (rest, None),
        };
        if id.is_empty() {
            return match method {
                "GET" => Route::ok(json!({ "create_available": may_create })),
                "POST" if may_create => {
                    let id = state.create();
                    Route::ok(json!({
                        "id": id,
                        "sequence_token": "0",
                        "expires_in_ms": expires_in_ms,
                    }))
                }
                "POST" => Route::with_status(
                    "403 Forbidden",
                    json!({ "errcode": "M_FORBIDDEN", "error": "sign in first" }),
                ),
                _ => not_found(),
            };
        }
        let Some(session) = state.sessions.get_mut(id) else {
            return not_found();
        };
        match (method, transaction) {
            ("GET", None) => {
                session.asked();
                Route::ok(json!({
                    "data": session.data,
                    "sequence_token": session.version.to_string(),
                    "expires_in_ms": expires_in_ms,
                }))
            }
            ("PUT", Some(transaction)) => {
                let body: Value = serde_json::from_slice(&asked.body).unwrap_or_default();
                if let Some((written, version)) = &session.written_by
                    && written == transaction
                {
                    return Route::ok(json!({ "sequence_token": version.to_string() }));
                }
                if body["sequence_token"].as_str() != Some(&session.version.to_string()) {
                    return Route::with_status(
                        "409 Conflict",
                        json!({
                            "errcode": "IO_ELEMENT_MSC4388_CONCURRENT_WRITE",
                            "error": "the sequence token is not the current one",
                        }),
                    );
                }
                session.data = body["data"].as_str().unwrap_or_default().to_owned();
                session.version += 1;
                session.wrote();
                session.written_by = Some((transaction.to_owned(), session.version));
                Route::ok(json!({ "sequence_token": session.version.to_string() }))
            }
            ("DELETE", None) => {
                state.sessions.remove(id);
                Route::ok(json!({}))
            }
            _ => not_found(),
        }
    }
}

impl Session {
    fn wrote(&mut self) {
        self.fetched = false;
        self.taken = false;
    }

    fn asked(&mut self) {
        self.taken = self.fetched;
        self.fetched = true;
    }
}

impl State {
    fn create(&mut self) -> String {
        self.created += 1;
        let id = format!("session{}", self.created);
        self.sessions.insert(
            id.clone(),
            Session {
                data: String::new(),
                version: 0,
                written_by: None,
                fetched: false,
                taken: false,
            },
        );
        id
    }
}

fn not_found() -> Route {
    Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_NOT_FOUND", "error": "no such rendezvous session" }),
    )
}
