//! An app against the test server, for what only shows with everything
//! running: real logins, real tasks and real connections.

use super::MatrixRuntime;
use crate::accounts::events::RoomListNews;
use crate::accounts::{
    Account, AccountEvent, AccountManager, AccountRuntime, AppEvent, EventSink, Issued,
    PasswordLogin, SyncPolicy,
};
use crate::crypto::test_server::{ALICE, TestServer};
use crate::error::OpResult;
use crate::rooms::RoomListRow;
use crate::testing::{ScratchDir, scratch_dir};
use meteor_dto::AccountId;
use meteor_net::testing::Route;
use ruma::OwnedRoomId;
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap};
use std::sync::{
    Arc, Mutex, OnceLock, PoisonError, Weak,
    atomic::{AtomicU64, Ordering},
};
use tokio::sync::watch;

/// An event as the user interface hears it.
#[derive(Clone, Debug)]
pub(crate) struct Heard {
    pub(crate) name: &'static str,
    pub(crate) data: Value,
    /// `None` for an event of the app as a whole.
    pub(crate) account: Option<AccountId>,
}

/// What the app told so far, to wait for a condition on.
///
/// A room list change is heard as the app reads it: a `room_list` with every
/// row when a room is new or gone or the event says to take the whole list,
/// otherwise a `room_summary` for each row of a revision not heard before.
pub(crate) struct Heards(
    watch::Sender<Vec<Heard>>,
    Mutex<HashMap<AccountId, RowRevisions>>,
    /// Whether there is room for more events, as there is unless a test
    /// plays a user interface that fell behind.
    watch::Sender<bool>,
);

type RowRevisions = BTreeMap<OwnedRoomId, u64>;

impl Default for Heards {
    fn default() -> Self {
        Self(
            watch::Sender::new(Vec::new()),
            Mutex::default(),
            watch::Sender::new(true),
        )
    }
}

impl Heards {
    fn add(&self, name: &'static str, json: &str, account: Option<AccountId>) {
        let data = serde_json::from_str(json).unwrap_or(Value::Null);
        self.0.send_modify(|heard| {
            heard.push(Heard {
                name,
                data,
                account,
            });
        });
    }

    fn add_value(&self, name: &'static str, data: Value, account: &AccountId) {
        self.0.send_modify(|heard| {
            heard.push(Heard {
                name,
                data,
                account: Some(account.clone()),
            });
        });
    }

    fn hear_rows(&self, account: &AccountId, news: &RoomListNews) {
        let rows = &news.snapshot.rows;
        let now: RowRevisions = rows
            .iter()
            .map(|row| (row.room_id.clone(), row.revision))
            .collect();
        let before = {
            let mut announced = self.1.lock().unwrap_or_else(PoisonError::into_inner);
            announced
                .insert(account.clone(), now.clone())
                .unwrap_or_default()
        };
        let decoded =
            |row: &RoomListRow| serde_json::from_slice(&row.encoded).unwrap_or(Value::Null);
        let whole_list = news.data.whole_list
            || now.len() != before.len()
            || now.keys().any(|room| !before.contains_key(room));
        if whole_list {
            let all = rows.iter().map(|row| decoded(row)).collect();
            self.add_value("room_list", Value::Array(all), account);
            return;
        }
        for row in rows.iter() {
            if before.get(&row.room_id) != Some(&row.revision) {
                self.add_value("room_summary", decoded(row), account);
            }
        }
    }

    /// Has everything that waits for room before telling more wait on.
    pub(crate) fn fall_behind(&self) {
        self.2.send_replace(false);
    }

    pub(crate) fn all(&self) -> Vec<Heard> {
        self.0.borrow().clone()
    }

    pub(crate) fn named(&self, name: &str) -> Vec<Value> {
        let heard = self.0.borrow();
        let named = heard.iter().filter(|heard| heard.name == name);
        named.map(|heard| heard.data.clone()).collect()
    }

    /// Returns what made `condition` true. Only nextest's limit on a test ends
    /// a wait for what never happens.
    pub(crate) async fn until(&self, condition: impl Fn(&[Heard]) -> bool) {
        let mut heard = self.0.subscribe();
        loop {
            // Outside of the lock of the list: a timeline publishing holds
            // its snapshots while telling this, and conditions read those.
            let so_far = heard.borrow_and_update().clone();
            if condition(&so_far) {
                return;
            }
            let changed = heard.changed().await;
            assert!(changed.is_ok(), "the sender is `self`");
        }
    }

    /// Waits for the latest sync state to be one `condition` accepts.
    pub(crate) async fn until_sync_state(&self, condition: impl Fn(&Value) -> bool) {
        self.until(|heard| {
            let mut states = heard.iter().filter(|heard| heard.name == "sync_state");
            states
                .next_back()
                .is_some_and(|heard| condition(&heard.data))
        })
        .await;
    }

    pub(crate) async fn until_idle(&self) {
        self.until_sync_state(|state| state["state"] == "idle")
            .await;
    }

    /// Waits for the room to show in a list or as a summary.
    pub(crate) async fn until_listed(&self, room: &str) {
        self.until(|heard| {
            heard.iter().any(|heard| match heard.name {
                "room_list" => heard
                    .data
                    .as_array()
                    .is_some_and(|rooms| rooms.iter().any(|summary| summary["id"] == room)),
                "room_summary" => heard.data["id"] == room,
                _ => false,
            })
        })
        .await;
    }
}

impl EventSink for Heards {
    fn emit(&self, account: &AccountId, event: AccountEvent) {
        let json = event.to_json().unwrap_or_default();
        self.add(event.name(), &json, Some(account.clone()));
        if let AccountEvent::RoomListChanged(news) = &event {
            self.hear_rows(account, news);
        }
    }

    fn emit_app(&self, event: AppEvent) {
        self.add(event.name(), &event.to_json().unwrap_or_default(), None);
    }

    fn room_for_events(&self) -> futures_util::future::BoxFuture<'static, ()> {
        let mut has_room = self.2.subscribe();
        Box::pin(async move {
            // Ends with the app, whose tasks end before that.
            let _ = has_room.wait_for(|has_room| *has_room).await;
        })
    }
}

/// What a server-ended session does in the app, which needs the manager the
/// runtime is a part of.
#[derive(Clone, Default)]
pub(crate) struct SessionEnder(Arc<OnceLock<Weak<AccountManager>>>);

impl SessionEnder {
    pub(crate) fn callback(&self) -> super::OnSessionOver {
        let manager = self.0.clone();
        Arc::new(move |account| {
            let manager = manager.get().and_then(Weak::upgrade);
            tokio::spawn(async move {
                if let Some(manager) = manager {
                    manager.session_over(&account).await;
                }
            });
        })
    }
}

/// The app, with its data in a directory of its own.
pub(crate) struct App {
    pub(crate) server: TestServer,
    pub(crate) heard: Arc<Heards>,
    pub(crate) manager: Arc<AccountManager>,
    pub(crate) dir: ScratchDir,
}

impl App {
    pub(crate) async fn start(name: &str) -> Self {
        Self::start_under(name, SyncPolicy::ForegroundOnly).await
    }

    pub(crate) async fn start_under(name: &str, policy: SyncPolicy) -> Self {
        let ender = SessionEnder::default();
        let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
        let server = TestServer::start().await;
        server.state().sync_waits = true;
        Self::under(policy, server, scratch_dir(name), runtime, ender).await
    }

    pub(crate) async fn with_runtime(
        name: &str,
        runtime: Arc<dyn AccountRuntime>,
        ender: SessionEnder,
    ) -> Self {
        let server = TestServer::start().await;
        server.state().sync_waits = true;
        Self::on(server, scratch_dir(name), runtime, ender).await
    }

    /// Another run of the app on what is in `dir`.
    pub(crate) async fn on(
        server: TestServer,
        dir: ScratchDir,
        runtime: Arc<dyn AccountRuntime>,
        ender: SessionEnder,
    ) -> Self {
        Self::under(SyncPolicy::ForegroundOnly, server, dir, runtime, ender).await
    }

    pub(crate) async fn under(
        policy: SyncPolicy,
        server: TestServer,
        dir: ScratchDir,
        runtime: Arc<dyn AccountRuntime>,
        ender: SessionEnder,
    ) -> Self {
        let heard = Arc::new(Heards::default());
        let manager = AccountManager::new(heard.clone(), runtime, policy);
        let set = ender.0.set(Arc::downgrade(&manager));
        assert!(set.is_ok(), "a manager already took this one");
        manager.configure(dir.to_path_buf()).await;
        Self {
            server,
            heard,
            manager,
            dir,
        }
    }

    pub(crate) fn password_login(&self, user: &str) -> PasswordLogin {
        PasswordLogin {
            homeserver_url: self.server.url.clone(),
            username: user.to_owned(),
            password: format!("{user}-pass"),
            device_id: None,
            expected_user_id: None,
        }
    }

    pub(crate) fn issued(&self) -> Issued {
        self.manager.issue(None)
    }

    pub(crate) async fn try_login(&self, user: &str) -> OpResult<()> {
        let login = self.password_login(user);
        self.manager.password_login(&self.issued(), login).await
    }

    /// Signs in and returns the account, on its way to connecting.
    pub(crate) async fn login(&self, user: &str) -> Arc<Account> {
        let login = self.try_login(user).await;
        assert!(login.is_ok(), "{login:?}");
        self.foreground()
    }

    pub(crate) fn foreground(&self) -> Arc<Account> {
        match self.manager.foreground() {
            Some(account) => account,
            None => panic!("no account is running"),
        }
    }

    /// Stops everything, leaving the data for [`Self::on`].
    pub(crate) async fn stop(self) -> (TestServer, ScratchDir) {
        self.manager.shutdown().await;
        (self.server, self.dir)
    }
}

static NEXT_EVENT: AtomicU64 = AtomicU64::new(0);

/// A state event as a server sends it, without any `prev_content`.
pub(crate) fn state_event(event_type: &str, state_key: &str, content: Value) -> Value {
    json!({
        "type": event_type,
        "state_key": state_key,
        "sender": "@alice:localhost",
        "event_id": format!("$state{}", NEXT_EVENT.fetch_add(1, Ordering::Relaxed)),
        "origin_server_ts": 1,
        "content": content,
    })
}

pub(crate) fn member(user: &str, membership: &str, name: Option<&str>) -> Value {
    let content = match name {
        Some(name) => json!({ "membership": membership, "displayname": name }),
        None => json!({ "membership": membership }),
    };
    state_event("m.room.member", user, content)
}

/// A joined room, seen for the first time.
pub(crate) fn new_room(members: Vec<Value>, encrypted: bool) -> Value {
    let mut required_state = members;
    if encrypted {
        let content = json!({ "algorithm": "m.megolm.v1.aes-sha2" });
        required_state.push(state_event("m.room.encryption", "", content));
    }
    json!({ "initial": true, "required_state": required_state, "timeline": [] })
}

impl App {
    /// Has the rooms connection take in `rooms`, and returns with them
    /// committed: the room that comes along shows only after that.
    pub(crate) async fn sync_rooms(&self, rooms: Value) {
        self.sync_response(rooms, json!({})).await;
    }

    /// As [`Self::sync_rooms`], with `extensions` in the same response.
    pub(crate) async fn sync_response(&self, rooms: Value, extensions: Value) {
        let marker = {
            let mut state = self.server.state();
            let marker = format!(
                "!marker{}:localhost",
                state.room_responses.len() + state.logouts.len() + self.heard.all().len()
            );
            let mut rooms = rooms;
            rooms[&marker] = new_room(vec![member(ALICE, "join", None)], false);
            state
                .room_responses
                .push_back(json!({ "rooms": rooms, "extensions": extensions }));
            marker
        };
        self.heard.until_listed(&marker).await;
    }
}

const PROFILE: &str = "/profile/";
pub(crate) const AVATAR_URL: &str = "mxc://localhost/alice-avatar";

/// Has `server` answer for alice's profile with `name` and her avatar.
pub(crate) fn serve_profile(server: &TestServer, name: &str) {
    serve_profile_with_avatar(server, name, "alice-avatar", "avatar");
}

/// Has `server` answer for alice's profile with `name` and the avatar
/// `mxc://localhost/<media_id>`, which it answers with `picture`.
pub(crate) fn serve_profile_with_avatar(
    server: &TestServer,
    name: &str,
    media_id: &str,
    picture: &str,
) {
    let mut state = server.state();
    state.outages.retain(|(needle, _)| needle != PROFILE);
    let avatar_url = format!("mxc://localhost/{media_id}");
    let profile = json!({ "displayname": name, "avatar_url": avatar_url });
    state.outages.push((PROFILE.to_owned(), Route::ok(profile)));
    let avatar = Route::page("200 OK", picture).with_header("content-type", "image/png");
    state.outages.push((format!("/{media_id}"), avatar));
}

/// Has `server` answer every request for alice's profile with `route`.
pub(crate) fn fail_profile(server: &TestServer, route: Route) {
    let mut state = server.state();
    state.outages.retain(|(needle, _)| needle != PROFILE);
    state.outages.push((PROFILE.to_owned(), route));
}

pub(crate) fn profile_requests(server: &TestServer) -> usize {
    let state = server.state();
    let requests = state.requests.iter();
    requests.filter(|(line, _)| line.contains(PROFILE)).count()
}

/// Alice's join as a profile change brings it into a room's timeline.
pub(crate) fn own_join(name: &str, avatar_url: Option<&str>) -> Value {
    let mut content = json!({ "membership": "join", "displayname": name });
    if let Some(avatar_url) = avatar_url {
        content["avatar_url"] = json!(avatar_url);
    }
    state_event("m.room.member", ALICE, content)
}

/// A room the account knows, with `timeline` coming in.
pub(crate) fn room_with_timeline(timeline: Vec<Value>) -> Value {
    json!({ "timeline": timeline })
}

pub(crate) fn oauth_metadata(base: &str) -> Value {
    json!({
        "issuer": format!("{base}/"),
        "authorization_endpoint": format!("{base}/authorize"),
        "token_endpoint": format!("{base}/oauth2/token"),
        "revocation_endpoint": format!("{base}/oauth2/revoke"),
        "registration_endpoint": format!("{base}/oauth2/registration"),
        "response_types_supported": ["code"],
        "response_modes_supported": ["query", "fragment"],
        "grant_types_supported": ["authorization_code", "refresh_token"],
        "code_challenge_methods_supported": ["S256"],
    })
}

/// Turns the stored session into one that refreshes its tokens, and returns
/// the access token it has.
pub(crate) fn sign_in_with_oauth(session_file: &std::path::Path) -> String {
    let read = std::fs::read(session_file).map(|bytes| serde_json::from_slice::<Value>(&bytes));
    let Ok(Ok(mut session)) = read else {
        panic!("no session at {}", session_file.display());
    };
    let mut user_session = session["session"]["Matrix"].take();
    let access_token = user_session["access_token"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    user_session["refresh_token"] = json!("the first one");
    session["session"] = json!({
        "OAuth": { "client_id": "client", "user_session": user_session },
    });
    assert!(std::fs::write(session_file, session.to_string()).is_ok());
    access_token
}

pub(crate) fn expired() -> Route {
    Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "soft_logout": true, "error": "expired" }),
    )
}
