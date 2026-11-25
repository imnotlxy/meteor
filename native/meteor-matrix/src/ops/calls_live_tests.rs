//! Meteor in calls with Element Call, in each setup of the throwaway call
//! environment of `tool/rtc` (see `docs/calls.md`):
//!
//! ```text
//! just rtc up && eval "$(just rtc env)"
//! cargo nextest run -p meteor-matrix --run-ignored only -E 'test(/ops::calls_live_tests::/)'
//! ```
//!
//! Element Call runs in headless Chromium through `tool/rtc/members.mjs`,
//! which tells what its tiles show whenever that changes, and the media keys
//! it hands LiveKit. Meteor joins without media: a member shows as a tile
//! before its media arrives.

use super::calls_live_process::{MeteorInACall, registered_user, sign_in};
use super::*;
use crate::accounts::{Account, AccountManager};
use crate::crypto::{KeyTrust, OwnVerification};
use crate::runtime::{Session, testing::Heards};
use crate::testing::ScratchDir;
use matrix_sdk_common::deserialized_responses::{
    AlgorithmInfo, EncryptionInfo, VerificationLevel, VerificationState,
};
use meteor_dto::{CallIntentData, JoinRuleData, NewRoomAccessData, RoomNotificationModeData};
use ruma::{
    OwnedRoomId, RoomId,
    api::client::room::create_room::v3::{Request as CreateRoomRequest, RoomPreset},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    env,
    io::{BufRead, BufReader, Write},
    path::PathBuf,
    process::{Child, ChildStdin, Command, Stdio},
    sync::Arc,
};
use tokio::sync::mpsc;

pub(super) fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn var(name: &str) -> String {
    match env::var(name) {
        Ok(value) => value,
        Err(_) => panic!("set {name}, as `just rtc env` prints it"),
    }
}

/// The homeserver of `setup`, as `tool/rtc/matrix.mjs` lists them.
pub(super) fn homeserver_of(setup: &str) -> String {
    match setup {
        "matrix_2_0" | "compatibility" => var("RTC_HOMESERVER"),
        "legacy" => var("LEGACY_HOMESERVER"),
        _ => panic!("unknown setup {setup}"),
    }
}

/// A user signed in as the app signs in, in this process.
pub(super) struct Meteor {
    heard: Arc<Heards>,
    pub(super) account: Arc<Account>,
    session: Arc<Session>,
    pub(super) name: String,
    password: String,
    _manager: Arc<AccountManager>,
    _dir: ScratchDir,
}

pub(super) async fn meteor(test: &str, homeserver: &str) -> Meteor {
    let (name, password) = registered_user(homeserver, "meteor").await;
    let dir = crate::testing::scratch_dir(test);
    let (manager, heard, account) = sign_in(&dir, homeserver, &name, &password).await;
    let Some(session) = account.session() else {
        panic!("the account has ended");
    };
    Meteor {
        heard,
        account,
        session,
        name,
        password,
        _manager: manager,
        _dir: dir,
    }
}

impl Meteor {
    /// A new private room with its slot open, as Meteor makes them, that
    /// `invitee` joined.
    async fn call_room_with(&self, invitee: &ElementCallUser, encrypted: bool) -> OwnedRoomId {
        let new = NewRoom {
            name: "Call".to_owned(),
            topic: None,
            alias: None,
            invitees: vec![invitee.user_id.clone()],
            access: NewRoomAccessData {
                join_rule: JoinRuleData::Invite,
                publish_in_directory: false,
            },
            is_encrypted: encrypted,
            parent_space: None,
        };
        let created = must(create_room(&self.account, new).await);
        let room_id = must(OwnedRoomId::try_from(created.room_id));
        invitee.joins(&room_id).await;
        room_id
    }

    async fn notified_of_every_message(&self, room_id: &RoomId) {
        must(
            set_room_notification_mode(
                &self.account,
                room_id.as_str(),
                RoomNotificationModeData::AllMessages,
            )
            .await,
        );
    }

    /// A direct chat as Meteor creates it, which Element Call takes for one.
    pub(super) async fn direct_chat_with(&self, invitee: &ElementCallUser) -> OwnedRoomId {
        let created = must(create_direct_chat(&self.account, &invitee.user_id).await);
        let room_id = must(OwnedRoomId::try_from(created));
        invitee.joins(&room_id).await;
        room_id
    }

    /// Waits for the call of `room_id` to have `user_id` in it, or not.
    pub(super) async fn until_in_call(&self, room_id: &RoomId, user_id: &str, present: bool) {
        self.until_call(room_id, |call| {
            let participants = call["participants"].as_array();
            let shown = participants
                .into_iter()
                .flatten()
                .any(|participant| participant["userId"] == user_id);
            shown == present
        })
        .await;
    }

    /// Waits for the call of `room_id` to read as `wanted` would have it,
    /// as it does now or as a later `call_session` tells.
    async fn until_call(&self, room_id: &RoomId, wanted: impl Fn(&Value) -> bool) {
        let now = must(call_session(&self.account, room_id.as_str()).await);
        if wanted(&must(serde_json::to_value(now))) {
            return;
        }
        let room = room_id.as_str();
        self.heard
            .until(|heard| {
                heard
                    .iter()
                    .rfind(|heard| heard.name == "call_session" && heard.data["roomId"] == room)
                    .is_some_and(|told| wanted(&told.data))
            })
            .await;
    }
}

impl Meteor {
    /// Waits until this device signed itself with the identity it set up.
    async fn until_cross_signed(&self) {
        let mut verification = self.session.crypto.own_verification();
        must(
            verification
                .wait_for(|own| *own == OwnVerification::Verified)
                .await,
        );
    }

    /// How far this device trusts `user`'s device with keys, both ways, as
    /// it hears of its keys from the server now.
    async fn key_trust_in(&self, user: &ElementCallUser) -> (bool, Option<KeyTrust>) {
        let user_id = must(ruma::OwnedUserId::try_from(user.user_id.as_str()));
        let device_id = ruma::OwnedDeviceId::from(user.device_id.as_str());
        let security = &self.session.security;
        must(
            security
                .outgoing()
                .query_users(std::iter::once(user_id.as_ref()))
                .await,
        );
        let devices = BTreeSet::from([(user_id.clone(), device_id.clone())]);
        let reached = must(
            security
                .send_encrypted_to_devices("m.dummy", &json!({}), &devices)
                .await,
        );
        let machine = self.session.crypto.machine();
        let device = must(machine.get_device(&user_id, &device_id, None).await);
        let Some(sender_key) = device.and_then(|device| device.curve25519_key()) else {
            panic!("{} has no keys for its device", user.user_id);
        };
        let info = EncryptionInfo {
            sender: user_id,
            sender_device: Some(device_id),
            forwarder: None,
            algorithm_info: AlgorithmInfo::OlmV1Curve25519AesSha2 {
                curve25519_public_key_base64: sender_key.to_base64(),
            },
            verification_state: VerificationState::Unverified(VerificationLevel::UnsignedDevice),
        };
        let trusted = must(security.trusted_sender(&info, None).await);
        (reached == devices, trusted.map(|(_, trust)| trust))
    }

    /// The calls of `room_id` told of so far.
    pub(super) fn call_sessions(&self, room_id: &RoomId) -> Vec<Value> {
        let room = room_id.as_str();
        let sessions = self.heard.named("call_session").into_iter();
        sessions.filter(|call| call["roomId"] == room).collect()
    }

    /// The media keys of `room_id` told of so far.
    fn media_keys(&self, room_id: &RoomId) -> Vec<Value> {
        let room = room_id.as_str();
        let keys = self.heard.named("call_media_key").into_iter();
        keys.filter(|key| key["roomId"] == room).collect()
    }

    /// Waits for a media key of `room_id` that `wanted` takes, and returns it.
    pub(super) async fn until_media_key(
        &self,
        room_id: &RoomId,
        wanted: impl Fn(&Value) -> bool,
    ) -> Value {
        let room = room_id.as_str();
        self.heard
            .until(|heard| {
                heard.iter().any(|heard| {
                    heard.name == "call_media_key"
                        && heard.data["roomId"] == room
                        && wanted(&heard.data)
                })
            })
            .await;
        let found = self
            .media_keys(room_id)
            .into_iter()
            .rfind(|key| wanted(key));
        match found {
            Some(key) => key,
            None => panic!("the key is gone"),
        }
    }
}

const ELEMENT_CALL_PASSWORD: &str = "element-call-password";

/// A user for Element Call, registered over HTTP.
#[derive(Clone)]
pub(super) struct ElementCallUser {
    pub(super) homeserver: String,
    pub(super) user_id: String,
    pub(super) device_id: String,
    pub(super) access_token: String,
}

pub(super) async fn element_call_user(homeserver: &str) -> ElementCallUser {
    let body = json!({
        "username": format!("ec{}", ruma::TransactionId::new()).to_lowercase(),
        "password": ELEMENT_CALL_PASSWORD,
        "auth": { "type": "m.login.dummy" },
    });
    let response = must(
        reqwest::Client::new()
            .post(format!("{homeserver}/_matrix/client/v3/register"))
            .header("content-type", "application/json")
            .body(body.to_string())
            .send()
            .await,
    );
    let answer: Value = must(serde_json::from_str(&must(response.text().await)));
    let field = |name: &str| match answer[name].as_str() {
        Some(value) => value.to_owned(),
        None => panic!("registering answered {answer}"),
    };
    ElementCallUser {
        homeserver: homeserver.to_owned(),
        user_id: field("user_id"),
        device_id: field("device_id"),
        access_token: field("access_token"),
    }
}

impl ElementCallUser {
    /// What the homeserver answers a `GET` of `path` by the user.
    async fn get(&self, path: &str) -> Value {
        let response = must(
            reqwest::Client::new()
                .get(format!("{}{path}", self.homeserver))
                .bearer_auth(&self.access_token)
                .send()
                .await,
        );
        let status = response.status();
        let answer: Value = must(serde_json::from_str(&must(response.text().await)));
        assert!(
            status.is_success(),
            "GET {path} answered {status}: {answer}"
        );
        answer
    }

    /// Whether the notification `event_id` references the state membership
    /// its sender's device is in the call with now.
    async fn references_its_current_membership(&self, room_id: &RoomId, event_id: &str) -> bool {
        let room = urlencoding_of(room_id.as_str());
        let event = |event_id: &str| {
            format!(
                "/_matrix/client/v3/rooms/{room}/event/{}",
                urlencoding_of(event_id)
            )
        };
        let notification = self.get(&event(event_id)).await;
        let Some(membership) = notification["content"]["m.relates_to"]["event_id"].as_str() else {
            panic!("a notification without its membership: {notification}");
        };
        let referenced = self.get(&event(membership)).await;
        let (Some(event_type), Some(state_key)) = (
            referenced["type"].as_str(),
            referenced["state_key"].as_str(),
        ) else {
            panic!("a notification of no state membership: {referenced}");
        };
        let current = self
            .get(&format!(
                "/_matrix/client/v3/rooms/{room}/state/{}/{}?format=event",
                urlencoding_of(event_type),
                urlencoding_of(state_key)
            ))
            .await;
        referenced["event_id"] == current["event_id"]
    }

    async fn device_ids(&self) -> BTreeSet<String> {
        self.get("/_matrix/client/v3/devices").await["devices"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|device| device["device_id"].as_str().map(str::to_owned))
            .collect()
    }

    pub(super) async fn joins(&self, room_id: &RoomId) {
        let response = must(
            reqwest::Client::new()
                .post(format!(
                    "{}/_matrix/client/v3/join/{}",
                    self.homeserver,
                    urlencoding_of(room_id.as_str())
                ))
                .bearer_auth(&self.access_token)
                .header("content-type", "application/json")
                .body("{}")
                .send()
                .await,
        );
        assert!(
            response.status().is_success(),
            "{:?}",
            response.text().await
        );
    }
}

fn urlencoding_of(value: &str) -> String {
    value
        .bytes()
        .map(|byte| match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                char::from(byte).to_string()
            }
            _ => format!("%{byte:02X}"),
        })
        .collect()
}

/// A tool of `tool/rtc` and the browser it launches, which Playwright starts
/// in a session of its own. Dropping kills them all outright rather than
/// waiting for them to end: a browser that hangs on its way out would keep a
/// test that passed from ending.
struct ToolProcess(Child);

impl ToolProcess {
    fn spawn(command: &mut Command) -> Self {
        #[cfg(unix)]
        std::os::unix::process::CommandExt::process_group(command, 0);
        Self(must(command.spawn()))
    }
}

impl Drop for ToolProcess {
    fn drop(&mut self) {
        let group = self.0.id();
        // Stopped, the tool launches nothing between finding its browser and
        // its browser being killed.
        signal_group("STOP", group);
        for browser in groups_below(group) {
            signal_group("KILL", browser);
        }
        signal_group("KILL", group);
        let _ = self.0.wait();
    }
}

fn signal_group(signal: &str, group: u32) {
    let _ = Command::new("kill")
        .args(["-s", signal, "--", &format!("-{group}")])
        .status();
}

/// The process groups of the processes below `pid`, as `/proc` tells.
fn groups_below(pid: u32) -> BTreeSet<u32> {
    let processes: Vec<(u32, u32, u32)> = std::fs::read_dir("/proc")
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            let pid = entry.file_name().to_str()?.parse().ok()?;
            let stat = std::fs::read_to_string(entry.path().join("stat")).ok()?;
            // What follows the name in parentheses: state, parent, group.
            let (_, fields) = stat.rsplit_once(')')?;
            let mut fields = fields.split_whitespace().skip(1);
            let parent = fields.next()?.parse().ok()?;
            let group = fields.next()?.parse().ok()?;
            Some((pid, parent, group))
        })
        .collect();
    let mut below = BTreeSet::from([pid]);
    let mut groups = BTreeSet::new();
    let mut grown = true;
    while grown {
        grown = false;
        for (pid, parent, group) in &processes {
            if below.contains(parent) && below.insert(*pid) {
                groups.insert(*group);
                grown = true;
            }
        }
    }
    groups
}

/// Element Call of a setup, in the call of a room until dropped.
pub(super) struct ElementCall {
    /// Held for being killed on drop.
    _process: ToolProcess,
    stdin: Option<ChildStdin>,
    tiles: mpsc::UnboundedReceiver<Vec<String>>,
    keys: mpsc::UnboundedReceiver<Vec<Value>>,
    stats: mpsc::UnboundedReceiver<Value>,
    /// What its tiles show of each participant's media, `{name, video,
    /// muted}`, each time that changes.
    media: mpsc::UnboundedReceiver<Vec<Value>>,
    /// What LiveKit's E2EE worker reported, `{participant, error}`, each time
    /// asked.
    e2ee_errors: mpsc::UnboundedReceiver<Vec<Value>>,
    /// The media keys last told of.
    known_keys: Vec<Value>,
}

fn rtc_tool() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../tool/rtc")
}

impl ElementCall {
    pub(super) fn joins(setup: &str, user: &ElementCallUser, room_id: &RoomId) -> Self {
        let mut process = ToolProcess::spawn(
            Command::new("node")
                .arg(rtc_tool().join("members.mjs"))
                .args([
                    setup,
                    &user.user_id,
                    &user.device_id,
                    &user.access_token,
                    room_id.as_str(),
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::piped()),
        );
        let stdin = process.0.stdin.take();
        let Some(stdout) = process.0.stdout.take() else {
            panic!("Element Call has no stdout");
        };
        let (shown, tiles) = mpsc::unbounded_channel();
        let (set, keys) = mpsc::unbounded_channel();
        let (counted, stats) = mpsc::unbounded_channel();
        let (seen, media) = mpsc::unbounded_channel();
        let (reported, e2ee_errors) = mpsc::unbounded_channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                let told: Value = must(serde_json::from_str(&line));
                let sent = match told["event"].as_str() {
                    Some("keys") => set
                        .send(told["keys"].as_array().cloned().unwrap_or_default())
                        .is_ok(),
                    Some("stats") => counted.send(told).is_ok(),
                    Some("media") => seen
                        .send(told["tiles"].as_array().cloned().unwrap_or_default())
                        .is_ok(),
                    Some("e2eeErrors") => reported
                        .send(told["errors"].as_array().cloned().unwrap_or_default())
                        .is_ok(),
                    _ => {
                        let texts = told["tiles"].as_array().into_iter().flatten();
                        let texts = texts.filter_map(|text| text.as_str().map(str::to_owned));
                        shown.send(texts.collect()).is_ok()
                    }
                };
                if !sent {
                    break;
                }
            }
        });
        Self {
            _process: process,
            stdin,
            tiles,
            keys,
            stats,
            media,
            e2ee_errors,
            known_keys: Vec::new(),
        }
    }

    /// Waits for a tile to show `name`, or for none to.
    pub(super) async fn until_shown(&mut self, name: &str, shown: bool) {
        loop {
            let Some(tiles) = self.tiles.recv().await else {
                panic!("Element Call ended");
            };
            if tiles.iter().any(|tile| tile.contains(name)) == shown {
                return;
            }
        }
    }
}

impl ElementCall {
    /// Waits for Element Call to hand LiveKit a key that `wanted` takes, of
    /// those `{participant, publisher, index, key}` that `members.mjs` tells
    /// of, and returns it.
    async fn until_key(&mut self, wanted: impl Fn(&Value) -> bool) -> Value {
        loop {
            if let Some(key) = self.known_keys.iter().rfind(|key| wanted(key)) {
                return key.clone();
            }
            let Some(keys) = self.keys.recv().await else {
                panic!("Element Call ended");
            };
            self.known_keys = keys;
        }
    }
}

impl ElementCall {
    /// What Element Call's peer connections sent and received so far, as
    /// `element-call.mjs` counts it.
    pub(super) async fn stats(&mut self) -> Value {
        let Some(stdin) = &mut self.stdin else {
            panic!("Element Call is closing");
        };
        must(writeln!(stdin, "stats"));
        match self.stats.recv().await {
            Some(stats) => stats,
            None => panic!("Element Call ended"),
        }
    }
}

impl ElementCall {
    /// Waits for the tiles to show media as `wanted` takes it, and returns
    /// them.
    pub(super) async fn until_media(&mut self, wanted: impl Fn(&[Value]) -> bool) -> Vec<Value> {
        loop {
            let Some(tiles) = self.media.recv().await else {
                panic!("Element Call ended");
            };
            if wanted(&tiles) {
                return tiles;
            }
        }
    }

    /// What LiveKit's E2EE worker in Element Call reported so far, such as
    /// frames it could not decrypt, as `{participant, error}`.
    pub(super) async fn e2ee_errors(&mut self) -> Vec<Value> {
        let Some(stdin) = &mut self.stdin else {
            panic!("Element Call is closing");
        };
        must(writeln!(stdin, "e2ee errors"));
        match self.e2ee_errors.recv().await {
            Some(errors) => errors,
            None => panic!("Element Call ended"),
        }
    }

    /// Presses Element Call's own button for its `microphone` or `camera`.
    pub(super) fn toggle(&mut self, device: &str) {
        let Some(stdin) = &mut self.stdin else {
            panic!("Element Call is closing");
        };
        must(writeln!(stdin, "toggle {device}"));
    }
}

/// Element Call is in the call first: Meteor sees it, joins, shows in Element
/// Call, hangs up and is gone from Element Call.
async fn both_ways(setup: &str) {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("calls-live-{setup}"), &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other, false).await;
    let mut element_call = ElementCall::joins(setup, &other, &room_id);

    meteor.until_in_call(&room_id, &other.user_id, true).await;
    must(join_call(&meteor.account, room_id.as_str(), CallIntentData::Audio).await);
    element_call.until_shown(&meteor.name, true).await;

    must(leave_call(&meteor.account, room_id.as_str()).await);
    element_call.until_shown(&meteor.name, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_matrix_2_0_mode_and_meteor_see_each_other_come_and_go() {
    both_ways("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_and_meteor_see_each_other_come_and_go() {
    both_ways("compatibility").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_on_a_homeserver_without_matrix_rtc_and_meteor_see_each_other_come_and_go() {
    both_ways("legacy").await;
}

/// A device that signs in while Element Call is in the call sees it there,
/// though its membership was sent before the device existed.
async fn signed_in_during_the_call(setup: &str) {
    let homeserver = homeserver_of(setup);
    let test = format!("calls-live-signed-in-later-{setup}");
    let first = meteor(&test, &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = first.call_room_with(&other, false).await;
    let mut element_call = ElementCall::joins(setup, &other, &room_id);
    first.until_in_call(&room_id, &other.user_id, true).await;

    let dir = crate::testing::scratch_dir(&format!("{test}-later"));
    let (manager, heard, account) = sign_in(&dir, &homeserver, &first.name, &first.password).await;
    let Some(session) = account.session() else {
        panic!("the account has ended");
    };
    let later = Meteor {
        heard,
        account,
        session,
        name: first.name.clone(),
        password: first.password.clone(),
        _manager: manager,
        _dir: dir,
    };
    later.until_in_call(&room_id, &other.user_id, true).await;
    must(join_call(&later.account, room_id.as_str(), CallIntentData::Audio).await);
    element_call.until_shown(&later.name, true).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn a_meteor_signed_in_during_a_matrix_2_0_call_sees_element_call_in_it() {
    signed_in_during_the_call("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn a_meteor_signed_in_during_a_compatibility_call_sees_element_call_in_it() {
    signed_in_during_the_call("compatibility").await;
}

/// A Meteor that dies in the call leaves it by the delayed leave it kept
/// alive. The homeserver without MatrixRTC has no delayed events, so its
/// members stay until their membership runs out, as Element Call's do.
async fn killed(setup: &str) {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("calls-live-killed-{setup}"), &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other, false).await;
    let mut element_call = ElementCall::joins(setup, &other, &room_id);
    meteor.until_in_call(&room_id, &other.user_id, true).await;

    let in_call = MeteorInACall::start(&homeserver, &meteor.name, &meteor.password, &room_id);
    element_call.until_shown(&meteor.name, true).await;
    in_call.kill();
    element_call.until_shown(&meteor.name, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_matrix_2_0_mode_sees_a_killed_meteor_leave() {
    killed("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_sees_a_killed_meteor_leave() {
    killed("compatibility").await;
}

/// The delayed events `name` has scheduled in `room_id` and not sent, as the
/// homeserver lists them (MSC4140).
async fn delayed_events_in(
    homeserver: &str,
    name: &str,
    password: &str,
    room_id: &RoomId,
) -> Vec<Value> {
    let client = reqwest::Client::new();
    let login = json!({
        "type": "m.login.password",
        "identifier": { "type": "m.id.user", "user": name },
        "password": password,
    });
    let response = must(
        client
            .post(format!("{homeserver}/_matrix/client/v3/login"))
            .header("content-type", "application/json")
            .body(login.to_string())
            .send()
            .await,
    );
    let session: Value = must(serde_json::from_str(&must(response.text().await)));
    let Some(token) = session["access_token"].as_str() else {
        panic!("no access token: {session}");
    };
    let response = must(
        client
            .get(format!(
                "{homeserver}/_matrix/client/unstable/org.matrix.msc4140/delayed_events"
            ))
            .bearer_auth(token)
            .send()
            .await,
    );
    let listed: Value = must(serde_json::from_str(&must(response.text().await)));
    let Some(events) = listed["delayed_events"].as_array() else {
        panic!("no delayed events listed: {listed}");
    };
    events
        .iter()
        .filter(|event| event["room_id"] == room_id.as_str())
        .cloned()
        .collect()
}

/// A Meteor killed in an encrypted call and started again on the same device
/// joins again, and Element Call gets the key it encrypts with now under the
/// identity it publishes with. Element Call takes a key for the oldest
/// membership of the device that sent it, which is the one the killed
/// process left behind until its delayed leave fires: the new process takes
/// that membership over, and calls off the leave that would end it.
async fn rejoined_after_being_killed(setup: &str) {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("calls-live-rejoin-{setup}"), &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other, true).await;
    let kept = crate::testing::scratch_dir(&format!("calls-live-rejoin-kept-{setup}"));
    MeteorInACall::sign_in_in(&kept, &homeserver, &meteor.name, &meteor.password, &room_id);
    let mut element_call = ElementCall::joins(setup, &other, &room_id);
    meteor.until_in_call(&room_id, &other.user_id, true).await;

    let (first, first_key) =
        MeteorInACall::start_in(&kept, &homeserver, &meteor.name, &meteor.password, &room_id);
    element_call
        .until_key(|key| {
            key["participant"] == first_key["identity"] && key["key"] == first_key["key"]
        })
        .await;
    first.kill();

    let (_second, second_key) =
        MeteorInACall::start_in(&kept, &homeserver, &meteor.name, &meteor.password, &room_id);
    let reached = element_call
        .until_key(|key| {
            key["participant"] == second_key["identity"] && key["key"] == second_key["key"]
        })
        .await;
    assert_eq!(reached["index"], second_key["index"]);
    let pending = delayed_events_in(&homeserver, &meteor.name, &meteor.password, &room_id).await;
    assert_eq!(
        pending.len(),
        1,
        "only the leave of the new process: {pending:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_matrix_2_0_mode_gets_the_key_of_a_meteor_that_was_killed_and_joined_again()
{
    rejoined_after_being_killed("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_gets_the_key_of_a_meteor_that_was_killed_and_joined_again()
 {
    rejoined_after_being_killed("compatibility").await;
}

/// Element Call starting a call that rings the others, through
/// `tool/rtc/ring.mjs`, from a device signed in for it, until dropped.
struct RingingElementCall {
    /// Held for being killed on drop.
    _process: ToolProcess,
    /// Held open: the tool ends once it closes, as when the test is killed.
    _stdin: Option<ChildStdin>,
    told: mpsc::UnboundedReceiver<String>,
}

impl RingingElementCall {
    fn starts(setup: &str, kind: &str, user: &ElementCallUser, room_id: &RoomId) -> Self {
        Self::starts_from(setup, kind, user, room_id, None)
    }

    /// Calls from the device `device`, signed in anew, rather than from a
    /// device of the call's own.
    fn starts_from(
        setup: &str,
        kind: &str,
        user: &ElementCallUser,
        room_id: &RoomId,
        device: Option<&str>,
    ) -> Self {
        let mut process = ToolProcess::spawn(
            Command::new("node")
                .arg(rtc_tool().join("ring.mjs"))
                .args([
                    setup,
                    kind,
                    &user.user_id,
                    ELEMENT_CALL_PASSWORD,
                    room_id.as_str(),
                ])
                .args(device)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped()),
        );
        let stdin = process.0.stdin.take();
        let Some(stdout) = process.0.stdout.take() else {
            panic!("Element Call has no stdout");
        };
        let (tell, told) = mpsc::unbounded_channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                let line: Value = must(serde_json::from_str(&line));
                let event = line["event"].as_str().unwrap_or_default().to_owned();
                if tell.send(event).is_err() {
                    break;
                }
            }
        });
        Self {
            _process: process,
            _stdin: stdin,
            told,
        }
    }

    async fn until(&mut self, event: &str) {
        loop {
            match self.told.recv().await {
                Some(told) if told == event => return,
                Some(_) => {}
                None => panic!("Element Call ended before {event}"),
            }
        }
    }
}

impl Meteor {
    /// Waits for a call of `caller` to ring in `room_id`, or for none to,
    /// and returns the incoming call last told of.
    async fn until_rung(&self, room_id: &RoomId, caller: &str, ringing: bool) -> Option<Value> {
        let room = room_id.as_str();
        let rung = |heard: &[crate::runtime::testing::Heard]| {
            heard
                .iter()
                .rfind(|heard| heard.name == "incoming_calls")
                .and_then(|told| {
                    told.data
                        .as_array()?
                        .iter()
                        .find(|call| call["roomId"] == room && call["caller"] == caller)
                        .cloned()
                })
        };
        self.heard
            .until(|heard| rung(heard).is_some() == ringing)
            .await;
        rung(&self.heard.all())
    }
}

/// Declines the incoming call `call` told of.
async fn decline(meteor: &Meteor, room_id: &RoomId, call: Option<Value>) {
    let Some(notification) = call.as_ref().and_then(|call| call["eventId"].as_str()) else {
        panic!("rang without a notification: {call:?}");
    };
    must(decline_call(&meteor.account, room_id.as_str(), notification).await);
}

/// Element Call rings Meteor in a direct chat as Meteor creates it, where
/// its user may mention the room; declining stops the ringing. Element Call
/// on its own page only reads declines it needn't decrypt, so whether it
/// sees this one is for [`rung_and_declined`] to tell.
async fn rung_in_a_direct_chat(setup: &str) {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("calls-live-direct-{setup}"), &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.direct_chat_with(&other).await;
    let mut element_call = RingingElementCall::starts(setup, "ring", &other, &room_id);
    element_call.until("joined").await;

    let call = meteor.until_rung(&room_id, &other.user_id, true).await;
    assert_eq!(
        call.as_ref().map(|call| &call["kind"]),
        Some(&json!("ring"))
    );
    decline(&meteor, &room_id, call).await;
    meteor.until_rung(&room_id, &other.user_id, false).await;
}

/// Element Call rings Meteor in a room its user may not notify, which tells
/// of the call without ringing as Meteor's push rules notify of every
/// message there; Meteor declines, which Element Call takes as the end of
/// the call well before the notification would have run out.
async fn rung_and_declined(setup: &str) {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("calls-live-rung-{setup}"), &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other, false).await;
    meteor.notified_of_every_message(&room_id).await;
    let mut element_call = RingingElementCall::starts(setup, "ring", &other, &room_id);
    element_call.until("joined").await;

    let call = meteor.until_rung(&room_id, &other.user_id, true).await;
    assert_eq!(
        call.as_ref().map(|call| &call["kind"]),
        Some(&json!("notification"))
    );
    let declined = std::time::Instant::now();
    decline(&meteor, &room_id, call).await;

    element_call.until("ended").await;
    assert!(
        declined.elapsed() < crate::rtc::NOTIFICATION_LIFETIME,
        "Element Call only gave up when the notification ran out"
    );
    meteor.until_rung(&room_id, &other.user_id, false).await;
}

/// Element Call mentions the room for a call of any room, which an
/// ordinary member may not notify, so only Meteor's push rules decide.
async fn told_of_in_a_room_without_ringing(setup: &str) {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("calls-live-told-{setup}"), &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other, false).await;
    meteor.notified_of_every_message(&room_id).await;
    let mut element_call = RingingElementCall::starts(setup, "notification", &other, &room_id);
    element_call.until("joined").await;

    let call = meteor.until_rung(&room_id, &other.user_id, true).await;
    assert_eq!(
        call.as_ref().map(|call| &call["kind"]),
        Some(&json!("notification"))
    );
    decline(&meteor, &room_id, call).await;
    meteor.until_rung(&room_id, &other.user_id, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_of_an_ordinary_member_tells_meteor_of_a_call_without_ringing() {
    told_of_in_a_room_without_ringing("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_on_a_homeserver_without_matrix_rtc_tells_meteor_of_a_call_without_ringing() {
    told_of_in_a_room_without_ringing("legacy").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_matrix_2_0_mode_rings_meteor_in_a_direct_chat() {
    rung_in_a_direct_chat("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_rings_meteor_in_a_direct_chat() {
    rung_in_a_direct_chat("compatibility").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_on_a_homeserver_without_matrix_rtc_rings_meteor_in_a_direct_chat() {
    rung_in_a_direct_chat("legacy").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_matrix_2_0_mode_rings_meteor_and_sees_it_decline() {
    rung_and_declined("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_rings_meteor_and_sees_it_decline() {
    rung_and_declined("compatibility").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_on_a_homeserver_without_matrix_rtc_rings_meteor_and_sees_it_decline() {
    rung_and_declined("legacy").await;
}

impl ElementCallUser {
    /// Returns once the homeserver has anything new for the user since
    /// `since`, with where that leaves off.
    async fn synced_after(&self, since: Option<&str>) -> String {
        let url = match since {
            Some(since) => format!(
                "{}/_matrix/client/v3/sync?timeout=30000&since={since}",
                self.homeserver
            ),
            None => format!("{}/_matrix/client/v3/sync", self.homeserver),
        };
        let response = must(
            reqwest::Client::new()
                .get(url)
                .bearer_auth(&self.access_token)
                .send()
                .await,
        );
        let answer: Value = must(serde_json::from_str(&must(response.text().await)));
        match answer["next_batch"].as_str() {
            Some(next_batch) => next_batch.to_owned(),
            None => panic!("syncing answered {answer}"),
        }
    }
}

/// What the homeserver of `user` would push to them of its notifications.
async fn pushed(user: &ElementCallUser) -> Vec<Value> {
    let response = must(
        reqwest::Client::new()
            .get(format!(
                "{}/_matrix/client/v3/notifications",
                user.homeserver
            ))
            .bearer_auth(&user.access_token)
            .send()
            .await,
    );
    let answer: Value = must(serde_json::from_str(&must(response.text().await)));
    answer["notifications"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

/// Meteor and Element Call in the call of a new encrypted room, each with
/// the other's media key, which went over Olm.
pub(super) struct KeyedCall {
    pub(super) meteor: Meteor,
    pub(super) room_id: OwnedRoomId,
    pub(super) element_call: ElementCall,
    pub(super) element_call_user_id: String,
    /// Meteor's own key, as it tells Dart of it.
    pub(super) own_key: Value,
    /// Element Call's key, as Meteor tells Dart of it.
    pub(super) element_call_key: Value,
}

/// Element Call sets up no cross-signing, so Meteor takes its key as from a
/// device nobody can vouch for, and tells Dart so.
pub(super) async fn keyed_call(setup: &str, test: &str, intent: CallIntentData) -> KeyedCall {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("{test}-{setup}"), &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other, true).await;
    let mut element_call = ElementCall::joins(setup, &other, &room_id);
    meteor.until_in_call(&room_id, &other.user_id, true).await;

    must(join_call(&meteor.account, room_id.as_str(), intent).await);

    let own_key = meteor
        .until_media_key(&room_id, |key| key["participantIdentity"].is_null())
        .await;
    let reached = element_call
        .until_key(|key| key["publisher"] == false && key["key"] == own_key["key"])
        .await;
    assert_eq!(reached["index"], own_key["index"]);

    let published = element_call.until_key(|key| key["publisher"] == true).await;
    let element_call_key = meteor
        .until_media_key(&room_id, |key| {
            key["participantIdentity"] == published["participant"]
        })
        .await;
    assert_eq!(element_call_key["key"], published["key"]);
    assert_eq!(element_call_key["index"], published["index"]);
    assert_eq!(element_call_key["unverifiedDevice"], true);
    assert_eq!(own_key["unverifiedDevice"], false);
    KeyedCall {
        meteor,
        room_id,
        element_call,
        element_call_user_id: other.user_id,
        own_key,
        element_call_key,
    }
}

/// Another device of `user`, signed in as the app signs in, which sets up
/// cross-signing for `user` and signs only itself.
async fn signer_of(user: &ElementCallUser, test: &str) -> Meteor {
    let Some(name) = user
        .user_id
        .strip_prefix('@')
        .and_then(|id| id.split(':').next())
    else {
        panic!("not a user ID: {}", user.user_id);
    };
    let dir = crate::testing::scratch_dir(test);
    let (manager, heard, account) =
        sign_in(&dir, &user.homeserver, name, ELEMENT_CALL_PASSWORD).await;
    let Some(session) = account.session() else {
        panic!("the account has ended");
    };
    Meteor {
        heard,
        account,
        session,
        name: name.to_owned(),
        password: ELEMENT_CALL_PASSWORD.to_owned(),
        _manager: manager,
        _dir: dir,
    }
}

/// In an encrypted room, Meteor's media key reaches Element Call and Element
/// Call's reaches Meteor, over Olm.
async fn media_keys(setup: &str) {
    keyed_call(setup, "calls-live-keys", CallIntentData::Audio).await;
}

/// Once the Element Call user has cross-signing, from another login, its
/// device that login never signed gets no keys and its keys count for
/// nothing, while the signed one is trusted.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn a_device_its_owner_could_have_cross_signed_and_did_not_is_not_trusted_with_keys() {
    let homeserver = homeserver_of("matrix_2_0");
    let meteor = meteor("calls-live-unsigned", &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other, true).await;
    let _element_call = ElementCall::joins("matrix_2_0", &other, &room_id);
    meteor.until_in_call(&room_id, &other.user_id, true).await;
    assert_eq!(
        meteor.key_trust_in(&other).await,
        (true, Some(KeyTrust::Unverified))
    );

    let signer = signer_of(&other, "calls-live-unsigned-signer").await;
    signer.until_cross_signed().await;
    let signed = ElementCallUser {
        device_id: signer.session.crypto.machine().device_id().to_string(),
        ..other.clone()
    };

    assert_eq!(meteor.key_trust_in(&other).await, (false, None));
    assert_eq!(
        meteor.key_trust_in(&signed).await,
        (true, Some(KeyTrust::CrossSigned))
    );
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn meteor_starting_a_call_in_a_direct_chat_rings_the_other() {
    let homeserver = homeserver_of("matrix_2_0");
    let meteor = meteor("calls-live-ring", &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other, false).await;
    must(set_room_direct(&meteor.account, room_id.as_str(), true).await);

    must(join_call(&meteor.account, room_id.as_str(), CallIntentData::Audio).await);

    let mut since = None;
    loop {
        let rung = pushed(&other).await.into_iter().find(|pushed| {
            pushed["event"]["type"] == crate::rtc::RTC_NOTIFICATION
                && pushed["room_id"] == room_id.as_str()
        });
        if let Some(rung) = rung {
            assert_eq!(rung["event"]["content"]["notification_type"], "ring");
            assert_eq!(
                rung["actions"],
                json!(["notify", { "set_tweak": "sound", "value": "ring" }])
            );
            break;
        }
        since = Some(other.synced_after(since.as_deref()).await);
    }
    must(leave_call(&meteor.account, room_id.as_str()).await);
}

impl Meteor {
    fn user_id(&self) -> String {
        match self.session.net.meta() {
            Some(meta) => meta.user_id.to_string(),
            None => panic!("not signed in"),
        }
    }

    /// Joins the room this user was invited to, once it is heard of.
    async fn accepts(&self, room_id: &RoomId) {
        self.heard.until_listed(room_id.as_str()).await;
        must(accept_room_invite(&self.account, room_id.as_str()).await);
    }

    /// Waits for the call of `room_id` to tell whether this user may join it.
    async fn until_may_join(&self, room_id: &RoomId, may_join: bool) {
        self.until_call(room_id, |call| call["canJoin"] == may_join)
            .await;
    }
}

/// An ordinary member of a room Meteor created joins its call on a
/// homeserver where call memberships are state events, and the one who
/// created it sees them in it.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn an_ordinary_member_joins_a_call_in_a_room_meteor_created_on_a_homeserver_without_matrix_rtc()
 {
    let homeserver = homeserver_of("legacy");
    let admin = meteor("calls-live-member-admin", &homeserver).await;
    let member = meteor("calls-live-member", &homeserver).await;
    let new = NewRoom {
        name: "Call".to_owned(),
        topic: None,
        alias: None,
        invitees: vec![member.user_id()],
        access: NewRoomAccessData {
            join_rule: JoinRuleData::Invite,
            publish_in_directory: false,
        },
        is_encrypted: false,
        parent_space: None,
    };
    let room_id = must(OwnedRoomId::try_from(
        must(create_room(&admin.account, new).await).room_id,
    ));
    member.accepts(&room_id).await;

    member.until_may_join(&room_id, true).await;
    must(join_call(&member.account, room_id.as_str(), CallIntentData::Audio).await);
    admin.until_in_call(&room_id, &member.user_id(), true).await;
    must(leave_call(&member.account, room_id.as_str()).await);
}

/// In a room made before Meteor let members write call memberships, an
/// ordinary member may only join once an admin opened it for calls.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn an_ordinary_member_joins_a_call_once_an_admin_opened_an_older_room_on_a_homeserver_without_matrix_rtc()
 {
    let homeserver = homeserver_of("legacy");
    let admin = meteor("calls-live-opened-admin", &homeserver).await;
    let member = meteor("calls-live-opened", &homeserver).await;
    let mut request = CreateRoomRequest::new();
    request.preset = Some(RoomPreset::PrivateChat);
    request.invite = vec![must(member.user_id().as_str().try_into())];
    let room_id = must(admin.session.net.send(request).await).room_id;
    member.accepts(&room_id).await;
    member.until_may_join(&room_id, false).await;
    let refused = join_call(&member.account, room_id.as_str(), CallIntentData::Audio).await;
    assert!(refused.is_err(), "joined before calls were opened");

    let opened = must(open_call_slot(&admin.account, room_id.as_str()).await);
    assert!(opened.members_may_publish);

    member.until_may_join(&room_id, true).await;
    must(join_call(&member.account, room_id.as_str(), CallIntentData::Audio).await);
    admin.until_in_call(&room_id, &member.user_id(), true).await;
    must(leave_call(&member.account, room_id.as_str()).await);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_matrix_2_0_mode_and_meteor_get_each_others_media_keys() {
    media_keys("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_and_meteor_get_each_others_media_keys() {
    media_keys("compatibility").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_on_a_homeserver_without_matrix_rtc_and_meteor_get_each_others_media_keys() {
    media_keys("legacy").await;
}

impl Meteor {
    /// The calls the timeline of `room_id` shows, oldest first.
    fn calls_shown(&self, room_id: &RoomId) -> Vec<Value> {
        let target = crate::timelines::TimelineTarget::room(room_id);
        let Some(snapshot) = self.account.timelines().current(&target.key()) else {
            return Vec::new();
        };
        snapshot
            .items
            .iter()
            .filter_map(|item| {
                let message: Value = serde_json::from_slice(&item.encoded).ok()?;
                (message["content"]["kind"] == "call").then(|| message["content"]["call"].clone())
            })
            .collect()
    }

    /// Opens the timeline of `room_id` and waits for it to show one call
    /// that `shows`, which it returns.
    async fn until_call_shown(&self, room_id: &RoomId, shows: impl Fn(&Value) -> bool) -> Value {
        let target = crate::timelines::TimelineTarget::room(room_id);
        must(self.session.timelines.open(&target).await);
        let last_call = || -> Option<Value> {
            match self.calls_shown(room_id).as_slice() {
                [call] if shows(call) => Some(call.clone()),
                _ => None,
            }
        };
        self.heard.until(|_| last_call().is_some()).await;
        match last_call() {
            Some(call) => call,
            None => panic!("the call went away again"),
        }
    }
}

fn user_ids_of(people: &Value) -> Vec<&str> {
    people
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|person| person["userId"].as_str())
        .collect()
}

/// Element Call rings Meteor three times, as another user in a room of its
/// own each, which the timeline shows as one item each: one in an encrypted
/// direct chat that Meteor never answers, one it declines, in a room without
/// encryption as Element Call only reads declines it needn't decrypt and
/// where it only tells of the call, and
/// one in an encrypted direct chat it answers.
async fn call_history(setup: &str) {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("calls-live-history-{setup}"), &homeserver).await;
    let own_user_id = meteor.user_id();

    let other = element_call_user(&homeserver).await;
    let room_id = meteor.direct_chat_with(&other).await;
    let mut element_call = RingingElementCall::starts(setup, "ring", &other, &room_id);
    element_call.until("joined").await;
    meteor.until_rung(&room_id, &other.user_id, true).await;
    drop(element_call);
    let missed = meteor
        .until_call_shown(&room_id, |call| call["outcome"] == "missed")
        .await;
    assert_eq!(
        user_ids_of(&missed["participants"]),
        [other.user_id.as_str()]
    );
    assert_eq!(missed["isOutgoing"], false);

    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other, false).await;
    meteor.notified_of_every_message(&room_id).await;
    let mut element_call = RingingElementCall::starts(setup, "ring", &other, &room_id);
    element_call.until("joined").await;
    let call = meteor.until_rung(&room_id, &other.user_id, true).await;
    decline(&meteor, &room_id, call).await;
    element_call.until("ended").await;
    let declined = meteor
        .until_call_shown(&room_id, |call| {
            call["outcome"] == "declined" && !call["endedAtMillis"].is_null()
        })
        .await;
    assert_eq!(
        user_ids_of(&declined["participants"]),
        [other.user_id.as_str()]
    );

    let other = element_call_user(&homeserver).await;
    let room_id = meteor.direct_chat_with(&other).await;
    let mut element_call = RingingElementCall::starts(setup, "ring", &other, &room_id);
    element_call.until("joined").await;
    meteor.until_rung(&room_id, &other.user_id, true).await;
    must(join_call(&meteor.account, room_id.as_str(), CallIntentData::Video).await);
    meteor.until_in_call(&room_id, &own_user_id, true).await;
    must(leave_call(&meteor.account, room_id.as_str()).await);
    element_call.until("ended").await;
    let answered = meteor
        .until_call_shown(&room_id, |call| {
            call["outcome"] == "ended" && !call["endedAtMillis"].is_null()
        })
        .await;
    assert_eq!(
        user_ids_of(&answered["participants"]),
        [other.user_id.as_str(), own_user_id.as_str()]
    );
    assert!(answered["startedAtMillis"].as_u64() < answered["endedAtMillis"].as_u64());
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_calls_in_matrix_2_0_mode_show_in_the_timeline_as_how_they_went() {
    call_history("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_calls_in_compatibility_mode_show_in_the_timeline_as_how_they_went() {
    call_history("compatibility").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_calls_on_a_homeserver_without_matrix_rtc_show_in_the_timeline_as_how_they_went() {
    call_history("legacy").await;
}

/// Element Call rings Meteor again as soon as the call before ended, three
/// times over: each call rings and Meteor answers it. Element Call is killed
/// in the first, which leaves its membership to end by its delayed leave,
/// and Meteor hangs up the others once Element Call's media key showed that
/// Element Call saw it join. A homeserver without MatrixRTC has no delayed
/// events to end a membership, so there Meteor hangs up the first as well.
async fn rung_again_right_after_hanging_up(setup: &str) {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("calls-live-again-{setup}"), &homeserver).await;
    let own_user_id = meteor.user_id();
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.direct_chat_with(&other).await;
    let mut answered = BTreeSet::new();
    let mut keys_seen = BTreeSet::new();
    for round in 0..3 {
        let devices_before = other.device_ids().await;
        let mut element_call = RingingElementCall::starts(setup, "ring", &other, &room_id);
        element_call.until("joined").await;
        let call = meteor.until_rung(&room_id, &other.user_id, true).await;
        let notification = call.as_ref().and_then(|call| call["eventId"].as_str());
        assert!(
            notification.is_some_and(|notification| answered.insert(notification.to_owned())),
            "rang with a notification that rang before: {call:?}"
        );

        must(join_call(&meteor.account, room_id.as_str(), CallIntentData::Audio).await);
        meteor.until_in_call(&room_id, &own_user_id, true).await;
        let key = meteor
            .until_media_key(&room_id, |key| {
                key["participantIdentity"]
                    .as_str()
                    .is_some_and(|participant| !keys_seen.contains(participant))
            })
            .await;
        if let Some(participant) = key["participantIdentity"].as_str() {
            keys_seen.insert(participant.to_owned());
        }
        if round == 0 && setup != "legacy" {
            drop(element_call);
            meteor.until_in_call(&room_id, &other.user_id, false).await;
            must(leave_call(&meteor.account, room_id.as_str()).await);
        } else {
            must(leave_call(&meteor.account, room_id.as_str()).await);
            element_call.until("ended").await;
            assert_eq!(
                other.device_ids().await,
                devices_before,
                "the device Element Call called from is still signed in"
            );
        }
        meteor.until_in_call(&room_id, &own_user_id, false).await;
    }
}

/// Element Call rings Meteor again from the same device as soon as the call
/// before ended, three times over, and Meteor hangs up each call. Element
/// Call leaves the first call once Meteor hung up, but the second only when
/// its ring runs out, and then references the ended membership in the
/// notification of the third call, which still rings: the test checks it
/// does, as that is what it is for. As in the second, Element Call stays in
/// the third call after Meteor hung up, so that round does not wait for it.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_rings_meteor_again_from_the_same_device() {
    let setup = "compatibility";
    let homeserver = homeserver_of(setup);
    let meteor = meteor("calls-live-same-device", &homeserver).await;
    let own_user_id = meteor.user_id();
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.direct_chat_with(&other).await;
    for round in 0..3 {
        let mut element_call =
            RingingElementCall::starts_from(setup, "ring", &other, &room_id, Some("RINGER"));
        element_call.until("joined").await;
        let call = meteor.until_rung(&room_id, &other.user_id, true).await;
        let Some(notification) = call.as_ref().and_then(|call| call["eventId"].as_str()) else {
            panic!("rang without a notification: {call:?}");
        };
        if round == 2 {
            assert!(
                !other
                    .references_its_current_membership(&room_id, notification)
                    .await,
                "the third call rang referencing the membership its device is in with"
            );
        }

        must(join_call(&meteor.account, room_id.as_str(), CallIntentData::Audio).await);
        meteor.until_in_call(&room_id, &own_user_id, true).await;
        meteor.until_in_call(&room_id, &other.user_id, true).await;
        must(leave_call(&meteor.account, room_id.as_str()).await);
        meteor.until_in_call(&room_id, &own_user_id, false).await;
        if round < 2 {
            element_call.until("ended").await;
        }
    }
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_matrix_2_0_mode_rings_meteor_again_right_after_hanging_up() {
    rung_again_right_after_hanging_up("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_rings_meteor_again_right_after_hanging_up() {
    rung_again_right_after_hanging_up("compatibility").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_on_a_homeserver_without_matrix_rtc_rings_meteor_again_right_after_hanging_up()
{
    rung_again_right_after_hanging_up("legacy").await;
}
