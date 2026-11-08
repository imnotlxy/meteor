//! Meteor in calls with Element Call, in each setup of the throwaway call
//! environment of `tool/rtc` (see "Call testing" in `README.md`):
//!
//! ```text
//! just rtc up && eval "$(just rtc env)"
//! cargo nextest run -p meteor-matrix --run-ignored only -E 'test(/ops::calls_live_tests::/)'
//! ```
//!
//! Element Call runs in headless Chromium through `tool/rtc/members.mjs`,
//! which tells what its tiles show whenever that changes. Meteor joins
//! without media: a member shows as a tile before its media arrives.

use super::calls_live_process::{MeteorInACall, registered_user, sign_in};
use super::*;
use crate::accounts::{Account, AccountManager};
use crate::runtime::{Session, testing::Heards};
use crate::testing::ScratchDir;
use meteor_dto::{CallIntentData, JoinRuleData, NewRoomAccessData};
use ruma::{
    OwnedRoomId, RoomId,
    api::client::state::{get_state_event_for_key, send_state_event},
    events::{AnyStateEventContent, StateEventType},
    serde::Raw,
};
use serde_json::{Value, json};
use std::{
    env,
    io::{BufRead, BufReader},
    path::PathBuf,
    process::{Child, ChildStdin, Command, Stdio},
    sync::Arc,
};
use tokio::sync::mpsc;

const CALL_MEMBER: &str = "org.matrix.msc3401.call.member";

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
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
fn homeserver_of(setup: &str) -> String {
    match setup {
        "matrix_2_0" | "compatibility" => var("RTC_HOMESERVER"),
        "legacy" => var("LEGACY_HOMESERVER"),
        _ => panic!("unknown setup {setup}"),
    }
}

/// A user signed in as the app signs in, in this process.
struct Meteor {
    heard: Arc<Heards>,
    account: Arc<Account>,
    session: Arc<Session>,
    name: String,
    password: String,
    _manager: Arc<AccountManager>,
    _dir: ScratchDir,
}

async fn meteor(test: &str, homeserver: &str) -> Meteor {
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
    /// `invitee` joined. It lets every member send call membership state
    /// events, as rooms Element Call makes do.
    async fn call_room_with(&self, invitee: &ElementCallUser) -> OwnedRoomId {
        let new = NewRoom {
            name: "Call".to_owned(),
            topic: None,
            alias: None,
            invitees: vec![invitee.user_id.clone()],
            access: NewRoomAccessData {
                join_rule: JoinRuleData::Invite,
                publish_in_directory: false,
            },
            is_encrypted: false,
            parent_space: None,
        };
        let created = must(create_room(&self.account, new).await);
        let room_id = must(OwnedRoomId::try_from(created.room_id));
        self.let_members_send_call_state(&room_id).await;
        invitee.joins(&room_id).await;
        room_id
    }

    async fn let_members_send_call_state(&self, room_id: &RoomId) {
        let current = must(
            self.session
                .net
                .send(get_state_event_for_key::v3::Request::new(
                    room_id.to_owned(),
                    StateEventType::RoomPowerLevels,
                    String::new(),
                ))
                .await,
        );
        let mut levels: Value = must(serde_json::from_str(current.event_or_content.get()));
        levels["events"][CALL_MEMBER] = json!(0);
        let content =
            Raw::<AnyStateEventContent>::from_json(must(serde_json::value::to_raw_value(&levels)));
        must(
            self.session
                .net
                .send(send_state_event::v3::Request::new_raw(
                    room_id.to_owned(),
                    StateEventType::RoomPowerLevels,
                    String::new(),
                    content,
                ))
                .await,
        );
    }

    /// Waits for the call of `room_id` to have `user_id` in it, or not.
    async fn until_in_call(&self, room_id: &RoomId, user_id: &str, present: bool) {
        must(call_session(&self.account, room_id.as_str()).await);
        let room = room_id.as_str();
        self.heard
            .until(|heard| {
                let mut sessions = heard
                    .iter()
                    .filter(|heard| heard.name == "call_session" && heard.data["roomId"] == room);
                sessions.next_back().is_some_and(|told| {
                    let participants = told.data["participants"].as_array();
                    let shown = participants
                        .into_iter()
                        .flatten()
                        .any(|participant| participant["userId"] == user_id);
                    shown == present
                })
            })
            .await;
    }
}

/// A user for Element Call, registered over HTTP.
struct ElementCallUser {
    homeserver: String,
    user_id: String,
    device_id: String,
    access_token: String,
}

async fn element_call_user(homeserver: &str) -> ElementCallUser {
    let body = json!({
        "username": format!("ec{}", ruma::TransactionId::new()).to_lowercase(),
        "password": "element-call-password",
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
    async fn joins(&self, room_id: &RoomId) {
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

/// Element Call of a setup, in the call of a room until dropped.
struct ElementCall {
    process: Child,
    stdin: Option<ChildStdin>,
    tiles: mpsc::UnboundedReceiver<Vec<String>>,
}

fn rtc_tool() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../tool/rtc")
}

impl ElementCall {
    fn joins(setup: &str, user: &ElementCallUser, room_id: &RoomId) -> Self {
        let mut process = must(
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
                .stdout(Stdio::piped())
                .spawn(),
        );
        let stdin = process.stdin.take();
        let Some(stdout) = process.stdout.take() else {
            panic!("Element Call has no stdout");
        };
        let (shown, tiles) = mpsc::unbounded_channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                let told: Value = must(serde_json::from_str(&line));
                let texts = told["tiles"].as_array().into_iter().flatten();
                let texts = texts.filter_map(|text| text.as_str().map(str::to_owned));
                if shown.send(texts.collect()).is_err() {
                    break;
                }
            }
        });
        Self {
            process,
            stdin,
            tiles,
        }
    }

    /// Waits for a tile to show `name`, or for none to.
    async fn until_shown(&mut self, name: &str, shown: bool) {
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

impl Drop for ElementCall {
    fn drop(&mut self) {
        drop(self.stdin.take());
        let _ = self.process.wait();
    }
}

/// Element Call is in the call first: Meteor sees it, joins, shows in Element
/// Call, hangs up and is gone from Element Call.
async fn both_ways(setup: &str) {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("calls-live-{setup}"), &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other).await;
    let mut element_call = ElementCall::joins(setup, &other, &room_id);

    meteor.until_in_call(&room_id, &other.user_id, true).await;
    must(join_call(&meteor.account, room_id.as_str(), CallIntentData::Audio).await);
    element_call.until_shown(&meteor.name, true).await;

    must(leave_call(&meteor.account, room_id.as_str()).await);
    element_call.until_shown(&meteor.name, false).await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_matrix_2_0_mode_and_meteor_see_each_other_come_and_go() {
    both_ways("matrix_2_0").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_and_meteor_see_each_other_come_and_go() {
    both_ways("compatibility").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_on_a_homeserver_without_matrix_rtc_and_meteor_see_each_other_come_and_go() {
    both_ways("legacy").await;
}

/// A Meteor that dies in the call leaves it by the delayed leave it kept
/// alive. The homeserver without MatrixRTC has no delayed events, so its
/// members stay until their membership runs out, as Element Call's do.
async fn killed(setup: &str) {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("calls-live-killed-{setup}"), &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other).await;
    let mut element_call = ElementCall::joins(setup, &other, &room_id);
    meteor.until_in_call(&room_id, &other.user_id, true).await;

    let in_call = MeteorInACall::start(&homeserver, &meteor.name, &meteor.password, &room_id);
    element_call.until_shown(&meteor.name, true).await;
    in_call.kill();
    element_call.until_shown(&meteor.name, false).await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_matrix_2_0_mode_sees_a_killed_meteor_leave() {
    killed("matrix_2_0").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_sees_a_killed_meteor_leave() {
    killed("compatibility").await;
}
