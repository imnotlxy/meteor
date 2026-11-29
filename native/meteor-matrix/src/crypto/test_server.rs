//! A homeserver with just enough of the key and to-device endpoints for real
//! Olm traffic between devices, in what it does for the failures that matter:
//! to-device events stay until a later `since` acknowledges them, whatever the
//! position (or, like Continuwuity, a later position, whatever the `since`),
//! and a one-time key can't change once uploaded.

use super::{CryptoDriver, CryptoError, E2eeSync, Holder, OutgoingHost, OutgoingRequests};
use crate::testing::scratch_dir;
use futures_util::future::BoxFuture;
use matrix_sdk_crypto::{
    EncryptionSettings, store::CryptoStore, types::requests::RoomMessageRequest,
};
use meteor_crypto_store::OlmStore;
use meteor_net::{
    FileRefreshLock, Net, SessionMeta, SessionStore, SessionTokens, StoredAuthSession, UserSession,
    testing::{Asked, HeldAnswers, Requests, Route, headed_server},
};
use meteor_store::Store;
use meteor_sync::{
    ALL_ROOMS_LIST, Generation, PUSH_KEY_NEWS_CONNECTION, PUSH_ROOM_CONNECTION,
    RING_WATCH_CONNECTION, ROOMS_CONNECTION, SHARE_ROOMS_CONNECTION,
};
use ruma::{
    OwnedDeviceId, OwnedUserId, RoomId, UserId,
    api::client::{message::send_message_event, to_device::send_event_to_device},
};
use serde_json::{Map, Value, json};
use std::{
    any::Any,
    collections::{BTreeMap, HashMap, HashSet, VecDeque},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
    time::Duration,
};

pub(crate) const ALICE: &str = "@alice:localhost";
pub(crate) const BOB: &str = "@bob:localhost";
const QUIET_SYNC_WAIT: Duration = Duration::from_millis(20);

#[derive(Clone, Default)]
struct Device {
    keys: Option<Value>,
    one_time_keys: BTreeMap<String, Value>,
    fallback_keys: BTreeMap<String, Value>,
    /// In order, each with the number that acknowledges it.
    inbox: Vec<(u64, Value)>,
    last_event: u64,
    /// Users whose keys changed, each with the number of the change. A
    /// position covers those up to the number it was given out at, so a
    /// response that was never built on is told again.
    device_changes: Vec<(u64, String)>,
    /// The fallback key was handed out since it was uploaded.
    fallback_used: bool,
}

/// An event the server took into a room.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct RoomEvent {
    pub(crate) room_id: String,
    pub(crate) event_id: String,
    pub(crate) event_type: String,
    pub(crate) sender: String,
    pub(crate) txn_id: String,
    pub(crate) content: Value,
}

impl RoomEvent {
    /// As a sync brings it.
    pub(crate) fn as_synced(&self) -> Value {
        json!({
            "type": self.event_type,
            "sender": self.sender,
            "event_id": self.event_id,
            "origin_server_ts": 1,
            "content": self.content,
            "unsigned": { "transaction_id": self.txn_id },
        })
    }
}

/// What a sync request carried.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct SyncSeen {
    pub(crate) connection: String,
    pub(crate) pos: Option<String>,
    pub(crate) since: Option<String>,
}

/// The rooms of the account as the server lists them to the connection a
/// share has of its own: a window at a time, and to each position only what
/// it has not had.
#[derive(Clone, Default)]
pub(crate) struct ShareList {
    /// Latest first: the id, a number that goes up with every change, and
    /// what a response carries of the room.
    pub(crate) rooms: Vec<(String, u64, Value)>,
    /// What each position has had, by room.
    had: HashMap<String, BTreeMap<String, u64>>,
    /// Every room as it went out, with the number it had then.
    pub(crate) deliveries: Vec<(String, u64)>,
    /// The index each request asked up to.
    pub(crate) range_ends: Vec<u64>,
}

impl ShareList {
    pub(crate) fn of(rooms: impl IntoIterator<Item = (String, Value)>) -> Self {
        Self {
            rooms: rooms.into_iter().map(|(id, room)| (id, 1, room)).collect(),
            ..Self::default()
        }
    }

    fn answer(&mut self, asked_from: Option<&str>, pos: String, body: &Value) -> Route {
        let end = body["lists"][ALL_ROOMS_LIST]["ranges"][0][1]
            .as_u64()
            .unwrap_or_default();
        self.range_ends.push(end);
        let mut had = asked_from
            .and_then(|asked_from| self.had.get(asked_from).cloned())
            .unwrap_or_default();
        let mut rooms = Map::new();
        let in_range = usize::try_from(end).map_or(usize::MAX, |end| end.saturating_add(1));
        for (id, revision, room) in self.rooms.iter().take(in_range) {
            if had.get(id) != Some(revision) {
                had.insert(id.clone(), *revision);
                self.deliveries.push((id.clone(), *revision));
                rooms.insert(id.clone(), room.clone());
            }
        }
        self.had.insert(pos.clone(), had);
        Route::ok(json!({
            "pos": pos,
            "lists": { ALL_ROOMS_LIST: { "count": self.rooms.len() } },
            "rooms": rooms,
        }))
    }
}

pub(crate) type RoomsApi = Box<dyn FnMut(&str, &Value) -> Option<Route> + Send>;

#[derive(Default)]
pub(crate) struct ServerState {
    devices: BTreeMap<(String, String), Device>,
    signing_keys: BTreeMap<String, Map<String, Value>>,
    seen_transactions: HashSet<String>,
    /// Each position given out, with the last device change it covers.
    positions: HashMap<String, u64>,
    /// Positions every request at which fails with a 500, as Continuwuity's
    /// does at a position between a room's create event and the next one.
    pub(crate) failing_positions: HashSet<String>,
    last_pos: u64,
    last_device_change: u64,
    pub(crate) syncs: Vec<SyncSeen>,
    /// One-time keys that came back with other contents: Olm state was lost.
    pub(crate) key_conflicts: Vec<String>,
    /// The current version of the key backup, as the server tells of it.
    pub(crate) backup: Option<Value>,
    /// The most events one response carries.
    pub(crate) to_device_limit: Option<usize>,
    /// As Continuwuity's sliding sync does, which ignores `since`: a request
    /// acknowledges the to-device events its position was given out with,
    /// and gets those after them.
    pub(crate) acknowledges_by_position: bool,
    /// Each position given out, with the number of the last to-device event
    /// it was given out with, for [`Self::acknowledges_by_position`].
    to_device_positions: HashMap<String, u64>,
    pub(crate) requires_auth_for_signing_keys: bool,
    /// Tells the devices of a user whose keys took signatures, as servers
    /// do, which only the tests that wait for it ask for.
    pub(crate) announces_signatures: bool,
    /// As a homeserver that keeps profiles from strangers does.
    pub(crate) requires_auth_for_profiles: bool,
    /// Answers for requests containing a text, taken one at a time.
    pub(crate) failures: Vec<(&'static str, Route)>,
    /// Answers what the room endpoints get, by the request line and its body.
    pub(crate) rooms_api: Option<RoomsApi>,
    /// Answers for requests containing a text in their line or body, for as
    /// long as they stay here.
    pub(crate) outages: Vec<(String, Route)>,
    /// The bodies the media repository took in, in order.
    pub(crate) uploads: Vec<Vec<u8>>,
    /// Makes sync wait a moment when it has nothing, as a real server waits
    /// for news: a running account would ask without end otherwise.
    pub(crate) sync_waits: bool,
    /// Makes sync wait as long as it asked to when it has nothing, as a real
    /// server does. An idle account then asks as often on a busy machine as
    /// on a free one, which a test counting what the account passes needs.
    pub(crate) sync_waits_as_asked: bool,
    /// Keeps the answers to long polls of the e2ee connection back, however
    /// much is waiting for them.
    pub(crate) e2ee_long_polls: Option<HeldAnswers>,
    /// What the rooms connection gets next, each entry a whole response.
    pub(crate) room_responses: VecDeque<Value>,
    /// The positions of those of [`Self::room_responses`] that said nothing:
    /// all the account has to keep of such an answer is its position.
    pub(crate) quiet_room_responses: Vec<String>,
    /// What the next request for one room of a push gets, a whole response.
    pub(crate) push_room_responses: VecDeque<Value>,
    /// What the ring watch of a push process gets, in turn.
    pub(crate) ring_watch_responses: VecDeque<Value>,
    pub(crate) listed_rooms: u32,
    /// Answers the connection of a share's room list, and tells which rooms
    /// are joined, once a test sets it.
    pub(crate) share_list: Option<ShareList>,
    /// The end of the range of each answered request for the room list.
    pub(crate) listed_up_to: Vec<u64>,
    /// What the connection of the room packs gets next, and what it asked.
    pub(crate) pack_responses: VecDeque<Route>,
    pub(crate) pack_requests: Vec<Value>,
    /// The response last given, until a request carries on from its `pos`: a
    /// client that dropped the request asks from the old one again.
    room_response_unconfirmed: Option<(String, Value)>,
    /// All members of a room, for those who ask.
    pub(crate) members: BTreeMap<String, Vec<Value>>,
    /// Each event once, however often its transaction came in.
    pub(crate) room_events: Vec<RoomEvent>,
    /// The state of rooms by room, type and state key, for those who ask.
    pub(crate) room_state: BTreeMap<(String, String, String), Value>,
    /// How many of the next events go in with their answer lost on the way.
    pub(crate) answers_lost: usize,
    /// As many room events are taken in with the connection closed on them
    /// instead of an answer.
    pub(crate) answers_cut: usize,
    /// The bodies of the reports that came in, with the path they came to.
    pub(crate) reports: Vec<(String, Value)>,
    /// The devices that logged in and out, in that order.
    pub(crate) logins: u32,
    pub(crate) logouts: Vec<String>,
    /// The sync connections requests came in on, in order.
    pub(crate) connections: Vec<String>,
    /// Every request but syncs: its request line and body.
    pub(crate) requests: Vec<(String, Value)>,
    pub(crate) rooms_created: u32,
    /// The id the next created room gets instead of a counted one.
    pub(crate) next_room_id: Option<String>,
    /// The account's global account data, by type.
    pub(crate) account_data: BTreeMap<String, Value>,
    /// The tags the server holds, by room and name.
    pub(crate) tags: BTreeMap<String, Map<String, Value>>,
}

impl ServerState {
    /// A copy to go back to, see [`TestServer::restore`]. A server answering
    /// through [`Self::rooms_api`] has nothing it could copy that from.
    fn duplicate(&self) -> Self {
        assert!(
            self.rooms_api.is_none(),
            "a server scripted through rooms_api can't be copied"
        );
        Self {
            devices: self.devices.clone(),
            signing_keys: self.signing_keys.clone(),
            seen_transactions: self.seen_transactions.clone(),
            positions: self.positions.clone(),
            failing_positions: self.failing_positions.clone(),
            last_pos: self.last_pos,
            last_device_change: self.last_device_change,
            syncs: self.syncs.clone(),
            key_conflicts: self.key_conflicts.clone(),
            backup: self.backup.clone(),
            to_device_limit: self.to_device_limit,
            acknowledges_by_position: self.acknowledges_by_position,
            to_device_positions: self.to_device_positions.clone(),
            requires_auth_for_signing_keys: self.requires_auth_for_signing_keys,
            announces_signatures: self.announces_signatures,
            requires_auth_for_profiles: self.requires_auth_for_profiles,
            failures: self.failures.clone(),
            rooms_api: None,
            outages: self.outages.clone(),
            uploads: self.uploads.clone(),
            sync_waits: self.sync_waits,
            sync_waits_as_asked: self.sync_waits_as_asked,
            e2ee_long_polls: self.e2ee_long_polls.clone(),
            room_responses: self.room_responses.clone(),
            quiet_room_responses: self.quiet_room_responses.clone(),
            push_room_responses: self.push_room_responses.clone(),
            ring_watch_responses: self.ring_watch_responses.clone(),
            listed_rooms: self.listed_rooms,
            share_list: self.share_list.clone(),
            listed_up_to: self.listed_up_to.clone(),
            pack_responses: self.pack_responses.clone(),
            pack_requests: self.pack_requests.clone(),
            room_response_unconfirmed: self.room_response_unconfirmed.clone(),
            members: self.members.clone(),
            room_events: self.room_events.clone(),
            room_state: self.room_state.clone(),
            answers_lost: self.answers_lost,
            answers_cut: self.answers_cut,
            reports: self.reports.clone(),
            logins: self.logins,
            logouts: self.logouts.clone(),
            connections: self.connections.clone(),
            requests: self.requests.clone(),
            rooms_created: self.rooms_created,
            next_room_id: self.next_room_id.clone(),
            account_data: self.account_data.clone(),
            tags: self.tags.clone(),
        }
    }
}

/// The room a `POST /rooms/{room}/join` and the like is about.
fn room_of_membership_request(line: &str) -> Option<String> {
    let path = line.strip_prefix("POST ")?.split(['?', ' ']).next()?;
    let (rooms, action) = path.rsplit_once('/')?;
    let actions = [
        "invite", "join", "leave", "forget", "knock", "kick", "ban", "unban", "report",
    ];
    let (_, room) = rooms.rsplit_once('/')?;
    actions
        .contains(&action)
        .then(|| room.replace("%21", "!").replace("%3A", ":"))
}

/// The segments of the path in a request line.
fn path_segments(line: &str) -> Vec<&str> {
    let path = line.split_whitespace().nth(1).unwrap_or_default();
    let path = path.split('?').next().unwrap_or_default();
    path.split('/')
        .filter(|segment| !segment.is_empty())
        .collect()
}

fn decoded(segment: &str) -> String {
    segment
        .replace("%21", "!")
        .replace("%24", "$")
        .replace("%3A", ":")
}

fn identity_of(token: Option<&str>) -> Option<(String, String)> {
    let (user, device) = token?.split_once('/')?;
    Some((user.to_owned(), device.to_owned()))
}

impl ServerState {
    fn device(&mut self, identity: &(String, String)) -> &mut Device {
        self.devices.entry(identity.clone()).or_default()
    }

    /// How many to-device events the server still holds for a device.
    pub(crate) fn to_device_held(&self, user_id: &str, device_id: &str) -> usize {
        let identity = (user_id.to_owned(), device_id.to_owned());
        self.devices
            .get(&identity)
            .map_or(0, |device| device.inbox.len())
    }

    /// Tells every device of `to` that the keys of `user` changed.
    pub(crate) fn announce_device_change(&mut self, user: &str) {
        self.last_device_change += 1;
        for device in self.devices.values_mut() {
            device
                .device_changes
                .push((self.last_device_change, user.to_owned()));
        }
    }

    /// Whether the fallback key of a device is there and was not handed out.
    pub(crate) fn has_unused_fallback_key(&self, user: &str, device: &str) -> bool {
        self.devices
            .get(&(user.to_owned(), device.to_owned()))
            .is_some_and(|device| !device.fallback_keys.is_empty() && !device.fallback_used)
    }

    pub(crate) fn unacknowledged(&self, user: &str, device: &str) -> usize {
        self.devices
            .get(&(user.to_owned(), device.to_owned()))
            .map_or(0, |device| device.inbox.len())
    }

    pub(crate) fn one_time_key_count(&self, user: &str, device: &str) -> usize {
        self.devices
            .get(&(user.to_owned(), device.to_owned()))
            .map_or(0, |device| device.one_time_keys.len())
    }

    pub(crate) fn take_one_time_keys(&mut self, user: &str, device: &str, left: usize) {
        if let Some(device) = self.devices.get_mut(&(user.to_owned(), device.to_owned())) {
            while device.one_time_keys.len() > left {
                device.one_time_keys.pop_first();
            }
        }
    }

    /// Has the fallback key of a device count as handed out, as once its
    /// one-time keys ran out.
    pub(crate) fn hand_out_fallback_key(&mut self, user: &str, device: &str) {
        if let Some(device) = self.devices.get_mut(&(user.to_owned(), device.to_owned())) {
            device.fallback_used = true;
        }
    }

    /// The keys others start Olm sessions with a device under: its one-time
    /// keys and its fallback key, base64-encoded.
    pub(crate) fn session_keys(&self, user: &str, device: &str) -> Vec<String> {
        let Some(device) = self.devices.get(&(user.to_owned(), device.to_owned())) else {
            return Vec::new();
        };
        device
            .one_time_keys
            .values()
            .chain(device.fallback_keys.values())
            .filter_map(|key| key["key"].as_str().map(str::to_owned))
            .collect()
    }

    pub(crate) fn forget_positions(&mut self) {
        self.positions.clear();
    }

    pub(crate) fn has_signing_keys(&self, user: &str) -> bool {
        self.signing_keys.contains_key(user)
    }

    /// Whether the keys of a device carry more signatures of their owner
    /// than the one the device made itself.
    pub(crate) fn is_cross_signed(&self, user: &str, device: &str) -> bool {
        self.devices
            .get(&(user.to_owned(), device.to_owned()))
            .and_then(|device| device.keys.as_ref())
            .and_then(|keys| keys["signatures"][user].as_object())
            .is_some_and(|signatures| signatures.len() > 1)
    }

    /// Makes the self-signing key of `user` one that no client accepts as
    /// signed by the master key, so that they go by the master key alone.
    pub(crate) fn break_self_signing_key(&mut self, user: &str) {
        let key = self
            .signing_keys
            .get_mut(user)
            .and_then(|keys| keys.get_mut("self_signing_key"));
        if let Some(key) = key {
            key["signatures"] = json!({});
        }
    }

    /// Drops the cross-signing keys of `user`, for them to start over with
    /// another identity.
    /// The public master key `user` has, without what signed it.
    pub(crate) fn master_key_of(&self, user: &str) -> Value {
        self.signing_keys
            .get(user)
            .and_then(|keys| keys.get("master_key"))
            .map_or(Value::Null, |key| key["keys"].clone())
    }

    pub(crate) fn forget_signing_keys(&mut self, user: &str) {
        self.signing_keys.remove(user);
    }

    /// Signs a device out, as far as the keys of its user tell.
    pub(crate) fn forget_device(&mut self, user: &str, device: &str) {
        self.devices.remove(&(user.to_owned(), device.to_owned()));
    }

    pub(crate) fn inbox(&self, user: &str, device: &str) -> Vec<Value> {
        self.devices
            .get(&(user.to_owned(), device.to_owned()))
            .map_or_else(Vec::new, |device| {
                device
                    .inbox
                    .iter()
                    .map(|(_, event)| event.clone())
                    .collect()
            })
    }

    /// Puts an event in the inbox of a device as if `sender` had sent it.
    pub(crate) fn deliver(
        &mut self,
        (user, device): (&str, &str),
        sender: &str,
        event_type: &str,
        content: Value,
    ) {
        let device = self.device(&(user.to_owned(), device.to_owned()));
        device.last_event += 1;
        let event = json!({ "type": event_type, "sender": sender, "content": content });
        let number = device.last_event;
        device.inbox.push((number, event));
    }

    fn answer(&mut self, line: &str, token: Option<&str>, body: &[u8]) -> Route {
        if !line.contains("/sync") {
            let body = serde_json::from_slice(body).unwrap_or_default();
            self.requests.push((line.to_owned(), body));
        }
        if let Some(index) = self
            .failures
            .iter()
            .position(|(text, _)| line.contains(text))
        {
            return self.failures.remove(index).1;
        }
        let text = String::from_utf8_lossy(body);
        let outage = self
            .outages
            .iter()
            .find(|(needle, _)| line.contains(needle.as_str()) || text.contains(needle.as_str()));
        if let Some((_, route)) = outage {
            return route.clone();
        }
        if line.contains("/media/") && line.contains("/upload") {
            self.uploads.push(body.to_vec());
            let uri = format!("mxc://localhost/upload{}", self.uploads.len());
            return Route::ok(json!({ "content_uri": uri }));
        }
        let body: Value = serde_json::from_slice(body).unwrap_or_default();
        if self.requires_auth_for_profiles && line.contains("/profile/") && token.is_none() {
            return Route::with_status(
                "401 Unauthorized",
                json!({ "errcode": "M_MISSING_TOKEN", "error": "no token" }),
            );
        }
        if let Some(rooms_api) = &mut self.rooms_api
            && let Some(route) = rooms_api(line, &body)
        {
            return route;
        }
        if line.contains("/versions") {
            return Route::ok(json!({
                "versions": ["v1.11"],
                "unstable_features": { "org.matrix.simplified_msc3575": true },
            }));
        }
        if line.contains("/login") {
            return self.login(line, &body);
        }
        let Some(identity) = identity_of(token) else {
            return Route::with_status(
                "401 Unauthorized",
                json!({ "errcode": "M_MISSING_TOKEN", "error": "no token" }),
            );
        };
        if line.contains("/keys/upload") {
            self.upload_keys(&identity, &body)
        } else if line.contains("/keys/query") {
            self.query_keys(&body)
        } else if line.contains("/keys/claim") {
            self.claim_keys(&body)
        } else if line.contains("/keys/device_signing/upload") {
            self.upload_signing_keys(&identity, &body)
        } else if line.contains("/keys/signatures/upload") {
            self.upload_signatures(&body)
        } else if line.contains("/sendToDevice/") {
            self.send_to_device(&identity, line, &body)
        } else if line.contains("/sync") {
            self.sync(&identity, line, &body)
        } else if line.contains("/logout") {
            self.logouts.push(identity.1);
            Route::ok(json!({}))
        } else if line.contains("/joined_rooms")
            && let Some(list) = &self.share_list
        {
            let joined: Vec<_> = list.rooms.iter().map(|(id, ..)| id).collect();
            Route::ok(json!({ "joined_rooms": joined }))
        } else if line.contains("/members") {
            self.members_of(line)
        } else if line.contains("/createRoom") {
            self.create_room(&body)
        } else if line.contains("/room_keys/version") {
            self.backup_version(line, body)
        } else if line.contains("/account_data/") {
            self.global_account_data(line, body)
        } else if line.contains("/tags") {
            self.room_tags(line, body)
        } else if line.contains("/receipt/") {
            Route::ok(json!({}))
        } else if let Some(room_id) = room_of_membership_request(line) {
            Route::ok(json!({ "room_id": room_id }))
        } else if line.starts_with("PUT") && line.contains("/state/") {
            Route::ok(json!({ "event_id": "$state" }))
        } else if line.contains("/send/") || line.contains("/redact/") {
            self.take_room_event(&identity.0, line, &body)
        } else if line.contains("/report/") {
            self.reports.push((line.to_owned(), body));
            Route::ok(json!({}))
        } else if line.contains("/read_markers") {
            Route::ok(json!({}))
        } else if line.contains("/event/") {
            self.room_event(line)
        } else if line.contains("/state/") {
            self.state_of(line)
        } else {
            Route::with_status("404 Not Found", json!({ "errcode": "M_UNRECOGNIZED" }))
        }
    }

    fn backup_version(&mut self, line: &str, mut body: Value) -> Route {
        if line.starts_with("POST") {
            body["version"] = json!("1");
            body["count"] = json!(0);
            body["etag"] = json!("0");
            self.backup = Some(body);
            return Route::ok(json!({ "version": "1" }));
        }
        if line.starts_with("DELETE") {
            self.backup = None;
            return Route::ok(json!({}));
        }
        match &self.backup {
            Some(backup) => Route::ok(backup.clone()),
            None => Route::with_status(
                "404 Not Found",
                json!({ "errcode": "M_NOT_FOUND", "error": "No current backup version" }),
            ),
        }
    }

    fn login(&mut self, line: &str, body: &Value) -> Route {
        if line.starts_with("GET") {
            return Route::ok(json!({ "flows": [{ "type": "m.login.password" }] }));
        }
        if body["password"]
            != format!(
                "{}-pass",
                body["identifier"]["user"].as_str().unwrap_or_default()
            )
        {
            return Route::with_status(
                "403 Forbidden",
                json!({ "errcode": "M_FORBIDDEN", "error": "wrong password" }),
            );
        }
        self.logins += 1;
        let user = format!(
            "@{}:localhost",
            body["identifier"]["user"].as_str().unwrap_or_default()
        );
        let device = format!("DEVICE{}", self.logins);
        Route::ok(json!({
            "user_id": user,
            "device_id": device,
            "access_token": access_token(&user, &device),
        }))
    }

    fn room_tags(&mut self, line: &str, body: Value) -> Route {
        let path = line.split_whitespace().nth(1).unwrap_or_default();
        let (room_path, tag) = match path.split_once("/tags/") {
            Some((room_path, tag)) => (room_path, Some(tag)),
            None => (path.trim_end_matches("/tags"), None),
        };
        let room = room_path.rsplit('/').next().unwrap_or_default();
        let tags = self.tags.entry(room.to_owned()).or_default();
        match (line.split(' ').next(), tag) {
            (Some("PUT"), Some(tag)) => {
                tags.insert(tag.to_owned(), body);
            }
            (Some("DELETE"), Some(tag)) => {
                tags.remove(tag);
            }
            _ => return Route::ok(json!({ "tags": tags })),
        }
        Route::ok(json!({}))
    }

    fn global_account_data(&mut self, line: &str, body: Value) -> Route {
        let path = line.split_whitespace().nth(1).unwrap_or_default();
        let event_type = path.rsplit('/').next().unwrap_or_default().to_owned();
        if line.starts_with("PUT") {
            self.account_data.insert(event_type, body);
            return Route::ok(json!({}));
        }
        match self.account_data.get(&event_type) {
            Some(content) => Route::ok(content.clone()),
            None => Route::with_status(
                "404 Not Found",
                json!({ "errcode": "M_NOT_FOUND", "error": "No current backup version" }),
            ),
        }
    }

    fn members_of(&self, line: &str) -> Route {
        let chunk = self
            .members
            .iter()
            .find(|(room, _)| {
                line.contains(room.as_str())
                    || line.contains(&room.replace('!', "%21").replace(':', "%3A"))
            })
            .map(|(_, members)| members.clone())
            .unwrap_or_default();
        Route::ok(json!({ "chunk": chunk }))
    }

    /// A transaction that came in before answers with the first event, and
    /// what it carries this time goes nowhere, as the specification has it.
    fn create_room(&mut self, body: &Value) -> Route {
        self.rooms_created += 1;
        let counted = format!("!created{}:localhost", self.rooms_created);
        let room_id = self.next_room_id.take().unwrap_or(counted);
        let initial_state = body["initial_state"].as_array().into_iter().flatten();
        for event in initial_state {
            let event_type = event["type"].as_str().unwrap_or_default().to_owned();
            let state_key = event["state_key"].as_str().unwrap_or_default().to_owned();
            self.room_state.insert(
                (room_id.clone(), event_type, state_key),
                event["content"].clone(),
            );
        }
        Route::ok(json!({ "room_id": room_id }))
    }

    fn take_room_event(&mut self, sender: &str, line: &str, body: &Value) -> Route {
        let segments = path_segments(line);
        let (room_id, event_type, target, txn_id) = match segments.as_slice() {
            [.., "rooms", room, "send", event_type, txn] => {
                (decoded(room), decoded(event_type), None, decoded(txn))
            }
            [.., "rooms", room, "redact", target, txn] => (
                decoded(room),
                "m.room.redaction".to_owned(),
                Some(decoded(target)),
                decoded(txn),
            ),
            _ => return Route::with_status("400 Bad Request", json!({})),
        };
        let known = self
            .room_events
            .iter()
            .find(|event| event.sender == sender && event.txn_id == txn_id);
        if let Some(known) = known {
            return Route::ok(json!({ "event_id": known.event_id }));
        }
        let mut content = body.clone();
        if let Some(target) = target {
            content["redacts"] = json!(target);
        }
        let event_id = format!("$sent{}", self.room_events.len());
        self.room_events.push(RoomEvent {
            room_id,
            event_id: event_id.clone(),
            event_type,
            sender: sender.to_owned(),
            txn_id,
            content,
        });
        if self.answers_cut > 0 {
            self.answers_cut -= 1;
            return Route::hang_up();
        }
        if self.answers_lost > 0 {
            self.answers_lost -= 1;
            return Route::with_status("502 Bad Gateway", json!({}));
        }
        Route::ok(json!({ "event_id": event_id }))
    }

    fn room_event(&self, line: &str) -> Route {
        let segments = path_segments(line);
        let event = segments.last().map(|event_id| decoded(event_id));
        let found = self
            .room_events
            .iter()
            .find(|known| Some(&known.event_id) == event.as_ref());
        match found {
            Some(event) => Route::ok(event.as_synced()),
            None => Route::with_status(
                "404 Not Found",
                json!({ "errcode": "M_NOT_FOUND", "error": "not here" }),
            ),
        }
    }

    fn state_of(&self, line: &str) -> Route {
        let segments = path_segments(line);
        let key = match segments.as_slice() {
            [.., "rooms", room, "state", event_type] => {
                (decoded(room), decoded(event_type), String::new())
            }
            [.., "rooms", room, "state", event_type, state_key] => {
                (decoded(room), decoded(event_type), decoded(state_key))
            }
            _ => return Route::with_status("400 Bad Request", json!({})),
        };
        let whole_event = line.contains("format=event");
        match self.room_state.get(&key) {
            Some(content) if whole_event => {
                let (room_id, event_type, state_key) = key;
                Route::ok(json!({
                    "room_id": room_id,
                    "type": event_type,
                    "state_key": state_key,
                    "sender": state_key,
                    "event_id": format!("$state-{event_type}-{state_key}"),
                    "origin_server_ts": 1,
                    "content": content,
                }))
            }
            Some(content) => Route::ok(content.clone()),
            None => Route::with_status(
                "404 Not Found",
                json!({ "errcode": "M_NOT_FOUND", "error": "no such state" }),
            ),
        }
    }

    fn upload_keys(&mut self, identity: &(String, String), body: &Value) -> Route {
        let device = self.devices.entry(identity.clone()).or_default();
        if let Some(keys) = body.get("device_keys") {
            device.keys = Some(keys.clone());
        }
        let mut conflicts = Vec::new();
        for (id, key) in body["one_time_keys"].as_object().into_iter().flatten() {
            match device.one_time_keys.get(id) {
                Some(known) if known != key => conflicts.push(id.clone()),
                _ => {
                    device.one_time_keys.insert(id.clone(), key.clone());
                }
            }
        }
        if let Some(fallback_keys) = body["fallback_keys"].as_object()
            && !fallback_keys.is_empty()
        {
            device.fallback_keys = fallback_keys.clone().into_iter().collect();
            device.fallback_used = false;
        }
        let count = device.one_time_keys.len();
        if !conflicts.is_empty() {
            self.key_conflicts.extend(conflicts);
            return Route::with_status(
                "400 Bad Request",
                json!({ "errcode": "M_INVALID_PARAM", "error": "One time key already exists" }),
            );
        }
        Route::ok(json!({ "one_time_key_counts": { "signed_curve25519": count } }))
    }

    pub(crate) fn query_keys(&self, body: &Value) -> Route {
        let mut device_keys = Map::new();
        let mut master_keys = Map::new();
        let mut self_signing_keys = Map::new();
        let mut user_signing_keys = Map::new();
        for user in body["device_keys"]
            .as_object()
            .into_iter()
            .flatten()
            .map(|(user, _)| user)
        {
            let devices: Map<String, Value> = self
                .devices
                .iter()
                .filter(|((owner, _), _)| owner == user)
                .filter_map(|((_, id), device)| Some((id.clone(), device.keys.clone()?)))
                .collect();
            device_keys.insert(user.clone(), Value::Object(devices));
            if let Some(keys) = self.signing_keys.get(user) {
                for (name, target) in [
                    ("master_key", &mut master_keys),
                    ("self_signing_key", &mut self_signing_keys),
                    ("user_signing_key", &mut user_signing_keys),
                ] {
                    if let Some(key) = keys.get(name) {
                        target.insert(user.clone(), key.clone());
                    }
                }
            }
        }
        Route::ok(json!({
            "device_keys": device_keys,
            "master_keys": master_keys,
            "self_signing_keys": self_signing_keys,
            "user_signing_keys": user_signing_keys,
            "failures": {},
        }))
    }

    fn claim_keys(&mut self, body: &Value) -> Route {
        let mut claimed = Map::new();
        for (user, devices) in body["one_time_keys"].as_object().into_iter().flatten() {
            let mut of_user = Map::new();
            for (id, _) in devices.as_object().into_iter().flatten() {
                let device = self.device(&(user.clone(), id.clone()));
                let key = device.one_time_keys.pop_first().or_else(|| {
                    let fallback = device.fallback_keys.iter().next();
                    device.fallback_used |= fallback.is_some();
                    fallback.map(|(id, key)| (id.clone(), key.clone()))
                });
                if let Some((key_id, key)) = key {
                    of_user.insert(id.clone(), json!({ key_id: key }));
                }
            }
            claimed.insert(user.clone(), Value::Object(of_user));
        }
        Route::ok(json!({ "one_time_keys": claimed, "failures": {} }))
    }

    fn upload_signing_keys(&mut self, identity: &(String, String), body: &Value) -> Route {
        if self.requires_auth_for_signing_keys && body.get("auth").is_none() {
            return Route::with_status(
                "401 Unauthorized",
                json!({
                    "flows": [{ "stages": ["m.login.password"] }],
                    "params": {},
                    "session": "uia",
                }),
            );
        }
        let keys = self.signing_keys.entry(identity.0.clone()).or_default();
        for name in ["master_key", "self_signing_key", "user_signing_key"] {
            if let Some(key) = body.get(name) {
                keys.insert(name.to_owned(), key.clone());
            }
        }
        Route::ok(json!({}))
    }

    /// Signatures go onto the device or master keys they are for, which is
    /// what a later query shows.
    fn upload_signatures(&mut self, body: &Value) -> Route {
        for (user, signed) in body.as_object().into_iter().flatten() {
            for (id, object) in signed.as_object().into_iter().flatten() {
                let device = self.devices.get_mut(&(user.clone(), id.clone()));
                let master = self
                    .signing_keys
                    .get_mut(user)
                    .and_then(|keys| keys.get_mut("master_key"))
                    .filter(|key| key["keys"].get(format!("ed25519:{id}")).is_some());
                let Some(keys) = device.and_then(|device| device.keys.as_mut()).or(master) else {
                    continue;
                };
                for (signer, signatures) in object["signatures"].as_object().into_iter().flatten() {
                    for (key, signature) in signatures.as_object().into_iter().flatten() {
                        keys["signatures"][signer][key] = signature.clone();
                    }
                }
            }
        }
        if self.announces_signatures {
            let signed: Vec<_> = body.as_object().into_iter().flatten().collect();
            for (user, _) in signed {
                self.announce_device_change(user);
            }
        }
        Route::ok(json!({ "failures": {} }))
    }

    fn recipients(&self, user: &str, device: &str, sender: &(String, String)) -> Vec<String> {
        if device != "*" {
            return vec![device.to_owned()];
        }
        self.devices
            .keys()
            .filter(|known| known.0 == user && **known != *sender)
            .map(|known| known.1.clone())
            .collect()
    }

    fn send_to_device(&mut self, sender: &(String, String), line: &str, body: &Value) -> Route {
        let path = line.split_whitespace().nth(1).unwrap_or_default();
        let mut segments = path.rsplit('/');
        let transaction = segments.next().unwrap_or_default();
        let event_type = segments.next().unwrap_or_default();
        if !self
            .seen_transactions
            .insert(format!("{}/{transaction}", sender.1))
        {
            return Route::ok(json!({}));
        }
        for (user, devices) in body["messages"].as_object().into_iter().flatten() {
            for (id, content) in devices.as_object().into_iter().flatten() {
                for id in self.recipients(user, id, sender) {
                    let device = self.device(&(user.clone(), id));
                    device.last_event += 1;
                    let event = json!({
                        "type": event_type,
                        "sender": sender.0,
                        "content": content,
                    });
                    let number = device.last_event;
                    device.inbox.push((number, event));
                }
            }
        }
        Route::ok(json!({}))
    }

    fn sync(&mut self, identity: &(String, String), line: &str, body: &Value) -> Route {
        let pos = line
            .split_whitespace()
            .nth(1)
            .and_then(|path| path.split_once("pos="))
            .map(|(_, rest)| rest.split('&').next().unwrap_or_default().to_owned());
        let since = body["extensions"]["to_device"]["since"]
            .as_str()
            .map(str::to_owned);
        let connection = body["conn_id"].as_str().unwrap_or_default().to_owned();
        self.syncs.push(SyncSeen {
            connection: connection.clone(),
            pos: pos.clone(),
            since: since.clone(),
        });
        if connection == "meteor-packs" {
            self.pack_requests.push(body.clone());
            return self
                .pack_responses
                .pop_front()
                .unwrap_or_else(|| Route::ok(json!({ "pos": "1", "rooms": {} })));
        }
        self.connections.push(connection.clone());
        if pos
            .as_ref()
            .is_some_and(|pos| self.failing_positions.contains(pos))
        {
            return Route::with_status(
                "500 Internal Server Error",
                json!({ "errcode": "M_UNKNOWN", "error": "Internal server error occurred" }),
            );
        }
        if pos
            .as_ref()
            .is_some_and(|pos| !self.positions.contains_key(pos))
        {
            return Route::with_status(
                "400 Bad Request",
                json!({ "errcode": "M_UNKNOWN_POS", "error": "unknown position" }),
            );
        }

        self.last_pos += 1;
        let new_pos = format!("pos-{}", self.last_pos);
        // A connection that starts over hears of changes from then on.
        let covered = pos
            .as_ref()
            .and_then(|pos| self.positions.get(pos).copied())
            .unwrap_or(self.last_device_change);
        self.positions
            .insert(new_pos.clone(), self.last_device_change);
        if connection == ROOMS_CONNECTION {
            let range_end = body["lists"][ALL_ROOMS_LIST]["ranges"][0][1].as_u64();
            self.listed_up_to.extend(range_end);
            return self.room_response(pos.as_deref(), new_pos, line);
        }
        if connection == SHARE_ROOMS_CONNECTION
            && let Some(list) = &mut self.share_list
        {
            return list.answer(pos.as_deref(), new_pos, body);
        }
        if connection.starts_with(RING_WATCH_CONNECTION) {
            let mut response = self
                .ring_watch_responses
                .pop_front()
                .unwrap_or_else(|| json!({}));
            response["pos"] = json!(new_pos);
            return Route::ok(response);
        }
        if connection == PUSH_ROOM_CONNECTION {
            let mut response = self
                .push_room_responses
                .pop_front()
                .unwrap_or_else(|| json!({}));
            response["pos"] = json!(new_pos);
            return Route::ok(response);
        }
        let limit = self.to_device_limit.unwrap_or(usize::MAX);

        let acknowledged = match self.acknowledges_by_position {
            true => pos
                .as_ref()
                .and_then(|pos| self.to_device_positions.get(pos).copied()),
            false => since
                .as_deref()
                .and_then(|since| since.strip_prefix("token-"))
                .and_then(|since| since.parse().ok()),
        };
        let acknowledged = acknowledged.unwrap_or(0);
        let device = self.device(identity);
        device.inbox.retain(|(number, _)| *number > acknowledged);
        let events: Vec<_> = device.inbox.iter().take(limit).cloned().collect();
        let next_batch = events.last().map_or(acknowledged, |(number, _)| *number);
        let e2ee = body["extensions"]["e2ee"]["enabled"] == true;
        let changed: Vec<_> = device
            .device_changes
            .iter()
            .filter(|(number, _)| e2ee && *number > covered)
            .map(|(_, user)| user.clone())
            .collect();
        let count = device.one_time_keys.len();
        let unused_fallback_key_types =
            match device.fallback_keys.is_empty() || device.fallback_used {
                true => vec![],
                false => vec!["signed_curve25519"],
            };
        let nothing_new = events.is_empty() && changed.is_empty();
        self.to_device_positions.insert(new_pos.clone(), next_batch);
        let wait = match connection == PUSH_KEY_NEWS_CONNECTION && nothing_new {
            true => QUIET_SYNC_WAIT,
            false => self.quiet_wait(nothing_new, line),
        };

        let mut response = json!({
            "pos": new_pos,
            "extensions": {
                "to_device": {
                    "next_batch": format!("token-{next_batch}"),
                    "events": events.into_iter().map(|(_, event)| event).collect::<Vec<_>>(),
                },
            },
        });
        if e2ee {
            response["extensions"]["e2ee"] = json!({
                "device_lists": { "changed": changed, "left": [] },
                "device_one_time_keys_count": { "signed_curve25519": count },
                "device_unused_fallback_key_types": unused_fallback_key_types,
            });
        }
        let mut route = Route::ok(response);
        route.delay = wait;
        if !line.contains("timeout=0") {
            route.held = self.e2ee_long_polls.clone();
        }
        route
    }

    fn room_response(&mut self, asked_from: Option<&str>, pos: String, line: &str) -> Route {
        if let Some((given, response)) = self.room_response_unconfirmed.take()
            && asked_from.is_some_and(|asked_from| asked_from != given)
        {
            self.room_responses.push_front(response);
        }
        let next = self.room_responses.pop_front();
        let wait = self.quiet_wait(next.is_none(), line);
        if let Some(next) = &next {
            self.room_response_unconfirmed = Some((pos.clone(), next.clone()));
            if *next == json!({}) {
                self.quiet_room_responses.push(pos.clone());
            }
        }
        let mut response = next.unwrap_or_else(|| json!({}));
        response["pos"] = json!(pos);
        if response.get("lists").is_none() {
            response["lists"] = json!({ ALL_ROOMS_LIST: { "count": self.listed_rooms } });
        }
        let mut route = Route::ok(response);
        route.delay = wait;
        route
    }

    fn quiet_wait(&self, nothing_new: bool, line: &str) -> Duration {
        match nothing_new {
            true if self.sync_waits_as_asked => asked_to_wait(line),
            true if self.sync_waits => QUIET_SYNC_WAIT,
            _ => Duration::ZERO,
        }
    }
}

/// The `timeout` of a sync request, from its request line.
fn asked_to_wait(line: &str) -> Duration {
    let path = line.split_whitespace().nth(1).unwrap_or_default();
    let timeout = path.split_once("timeout=").map_or("", |(_, rest)| rest);
    let millis = timeout
        .split('&')
        .next()
        .and_then(|millis| millis.parse().ok());
    Duration::from_millis(millis.unwrap_or(0))
}

/// A running test server.
#[derive(Clone)]
pub(crate) struct TestServer {
    pub(crate) url: String,
    pub(crate) requests: Requests,
    state: Arc<Mutex<ServerState>>,
}

impl TestServer {
    pub(crate) async fn start() -> Self {
        Self::start_also_answering(|_| None).await
    }

    /// One that leaves to `also` whatever that has an answer to, like the
    /// endpoints of something this server knows nothing of.
    pub(crate) async fn start_also_answering(
        also: impl Fn(&Asked) -> Option<Route> + Send + Sync + 'static,
    ) -> Self {
        let state = Arc::new(Mutex::new(ServerState::default()));
        let answering = state.clone();
        let (url, requests) = headed_server(move |asked| {
            also(asked).unwrap_or_else(|| {
                answering
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .answer(&asked.line, asked.access_token.as_deref(), &asked.body)
            })
        })
        .await;
        Self {
            url,
            requests,
            state,
        }
    }

    pub(crate) fn state(&self) -> MutexGuard<'_, ServerState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// What the server has taken in by now, for [`Self::restore`]. Nobody
    /// may be talking to it while this is taken.
    pub(crate) fn snapshot(&self) -> ServerSnapshot {
        let state = self.state();
        ServerSnapshot {
            state: state.duplicate(),
            received: self.requests.received(),
            url: self.url.clone(),
        }
    }

    /// Takes the server back to `snapshot`, as if nothing came in since, at a
    /// new [`Self::url`]. Clients of what came after the snapshot get no more
    /// answers: they only know the old one.
    pub(crate) async fn restore(&mut self, snapshot: &ServerSnapshot) {
        self.url = self.requests.start_over(snapshot.received).await;
        *self.state() = snapshot.state.duplicate();
    }
}

/// A moment of a [`TestServer`] to go back to.
pub(crate) struct ServerSnapshot {
    state: ServerState,
    received: usize,
    /// Where the server was, which what its clients stored names.
    pub(crate) url: String,
}

pub(crate) fn access_token(user: &str, device: &str) -> String {
    format!("{user}/{device}")
}

/// The stored session of a device of the test server, in `dir`.
pub(crate) fn net_at(dir: &Path, url: &str, user: &str, device: &str) -> Net {
    let store = SessionStore::at(dir);
    let session = StoredAuthSession::Matrix(UserSession {
        meta: SessionMeta {
            user_id: owned_user(user),
            device_id: owned_device(device),
        },
        tokens: SessionTokens {
            access_token: access_token(user, device),
            refresh_token: None,
            access_token_expiry: None,
        },
    });
    if let Err(error) = store.save(&format!("{url}/"), session) {
        panic!("storing the session failed: {error}");
    }
    restored_net(dir)
}

pub(crate) fn restored_net(dir: &Path) -> Net {
    let store = SessionStore::at(dir);
    let Some(stored) = store.read() else {
        panic!("no stored session");
    };
    let lock = Arc::new(FileRefreshLock::at(dir));
    match Net::restore(stored, store, lock, meteor_net::AccountTasks::new()) {
        Ok(net) => net,
        Err(error) => panic!("{error}"),
    }
}

pub(crate) fn owned_user(user: &str) -> OwnedUserId {
    match user.try_into() {
        Ok(user) => user,
        Err(error) => panic!("{user}: {error}"),
    }
}

pub(crate) fn owned_device(device: &str) -> OwnedDeviceId {
    device.into()
}

/// A process that sends no room messages, like the tests here.
pub(crate) struct NoRooms;

impl OutgoingHost for NoRooms {
    fn send_room_message<'a>(
        &'a self,
        _request: &'a RoomMessageRequest,
        _verifying: Option<&'a UserId>,
    ) -> BoxFuture<'a, Result<send_message_event::v3::Response, CryptoError>> {
        Box::pin(async { Err(CryptoError::NoRoomMessages) })
    }
}

/// One device with everything that runs for it.
pub(crate) struct TestDevice {
    pub(crate) driver: CryptoDriver,
    pub(crate) net: Net,
    pub(crate) outgoing: OutgoingRequests,
    pub(crate) state: Store,
    pub(crate) dir: PathBuf,
    _dir: Option<Box<dyn Any + Send + Sync>>,
}

impl TestDevice {
    pub(crate) async fn new(server: &TestServer, user: &str, device: &str) -> Self {
        let dir = scratch_dir(device);
        let mut opened = Self::at(&dir, &server.url, user, device, Holder::MainApp).await;
        opened._dir = Some(Box::new(dir));
        opened
    }

    pub(crate) async fn at(
        dir: &Path,
        url: &str,
        user: &str,
        device: &str,
        holder: Holder,
    ) -> Self {
        let net = net_at(dir, url, user, device);
        Self::with_net(dir, net, user, device, holder).await
    }

    pub(crate) async fn with_net(
        dir: &Path,
        net: Net,
        user: &str,
        device: &str,
        holder: Holder,
    ) -> Self {
        let opened = CryptoDriver::open(dir, owned_user(user), owned_device(device), holder).await;
        let driver = match opened {
            Ok(driver) => driver,
            Err(error) => panic!("opening the crypto store failed: {error}"),
        };
        let state = match Store::open(&dir.join("state.sqlite3")).await {
            Ok(state) => state,
            Err(error) => panic!("opening the state store failed: {error}"),
        };
        let outgoing = OutgoingRequests::new(driver.clone(), net.clone(), Arc::new(NoRooms));
        Self {
            driver,
            net,
            outgoing,
            state,
            dir: dir.to_owned(),
            _dir: None,
        }
    }

    /// Lets go of the stores, so that their files can be copied.
    pub(crate) async fn close(self) {
        self.driver.close().await;
        if let Err(error) = self.state.close().await {
            panic!("closing the state store failed: {error}");
        }
    }

    pub(crate) async fn e2ee_sync(&self) -> E2eeSync {
        let sync = E2eeSync::resume(
            self.driver.clone(),
            self.net.clone(),
            self.state.clone(),
            Generation::default(),
        )
        .await;
        match sync {
            Ok(sync) => sync,
            Err(error) => panic!("{error}"),
        }
    }
}

impl TestDevice {
    /// Sends `user` a new room key for `room`, the way sending a message does:
    /// one Olm-encrypted to-device event per device.
    pub(crate) async fn send_room_key(&self, user: &str, room: &RoomId) {
        let result = self.try_send_room_key(user, room).await;
        assert!(result.is_ok(), "{result:?}");
    }

    async fn try_send_room_key(&self, user: &str, room: &RoomId) -> Result<(), CryptoError> {
        let user = owned_user(user);
        let guard = self.driver.guard().await?;
        guard.update_tracked_users([user.as_ref()]).await?;
        self.outgoing.send_pending().await?;
        self.outgoing
            .establish_sessions([user.as_ref()].into_iter())
            .await?;
        let requests = self
            .driver
            .guard_between_syncs()
            .await?
            .share_room_key(
                room,
                [user.as_ref()].into_iter(),
                EncryptionSettings::default(),
            )
            .await?;
        for request in requests {
            let response = self
                .net
                .send(send_event_to_device::v3::Request::new_raw(
                    request.event_type.clone(),
                    request.txn_id.clone(),
                    request.messages.clone(),
                ))
                .await?;
            guard
                .mark_request_as_sent(&request.txn_id, &response)
                .await?;
        }
        Ok(())
    }

    pub(crate) async fn room_key_count(&self) -> usize {
        match self
            .driver
            .machine()
            .store()
            .inbound_group_session_counts(None)
            .await
        {
            Ok(counts) => counts.total,
            Err(error) => panic!("{error}"),
        }
    }
}

/// Takes the lease of the crypto store in `dir` as another process would, or
/// shortens it to end at once.
pub(crate) async fn lease_as_another_process(dir: &Path, duration_ms: u32) {
    take_lease_as_another_process(dir, super::driver::LOCK_KEY, duration_ms).await;
}

/// For a device whose own lease lapses by itself, which it does soon after its
/// last guard.
pub(crate) async fn lease_as_another_process_once_free(dir: &Path) {
    let store = OlmStore::open(dir, "another-process").await;
    let store = match store {
        Ok(store) => store,
        Err(error) => panic!("opening the crypto store failed: {error}"),
    };
    loop {
        let taken = store
            .try_take_leased_lock(u32::MAX, super::driver::LOCK_KEY, "another-process")
            .await;
        match taken {
            Ok(Some(_)) => break,
            Ok(None) => tokio::task::yield_now().await,
            Err(error) => panic!("taking the lease failed: {error}"),
        }
    }
    let closed = store.close().await;
    assert!(closed.is_ok(), "{closed:?}");
}

pub(crate) async fn refresh_lease_as_another_process(dir: &Path, duration_ms: u32) {
    take_lease_as_another_process(dir, super::driver::REFRESH_LOCK_KEY, duration_ms).await;
}

async fn take_lease_as_another_process(dir: &Path, key: &str, duration_ms: u32) {
    let store = OlmStore::open(dir, "another-process").await;
    let store = match store {
        Ok(store) => store,
        Err(error) => panic!("opening the crypto store failed: {error}"),
    };
    let taken = store
        .try_take_leased_lock(duration_ms, key, "another-process")
        .await;
    assert!(matches!(taken, Ok(Some(_))), "{taken:?}");
    let closed = store.close().await;
    assert!(closed.is_ok(), "{closed:?}");
}
