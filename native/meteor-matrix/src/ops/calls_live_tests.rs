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
use meteor_dto::{CallIntentData, JoinRuleData, NewRoomAccessData, RoomNotificationModeData};
use ruma::{
    OwnedRoomId, RoomId,
    api::client::room::create_room::v3::{Request as CreateRoomRequest, RoomPreset},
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
    /// `invitee` joined.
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
    async fn direct_chat_with(&self, invitee: &ElementCallUser) -> OwnedRoomId {
        let created = must(create_direct_chat(&self.account, &invitee.user_id).await);
        let room_id = must(OwnedRoomId::try_from(created));
        invitee.joins(&room_id).await;
        room_id
    }

    /// Waits for the call of `room_id` to have `user_id` in it, or not.
    async fn until_in_call(&self, room_id: &RoomId, user_id: &str, present: bool) {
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

/// Element Call starting a call that rings the others, through
/// `tool/rtc/ring.mjs`, until dropped.
struct RingingElementCall {
    process: Child,
    stdin: Option<ChildStdin>,
    told: mpsc::UnboundedReceiver<String>,
}

impl RingingElementCall {
    fn starts(setup: &str, kind: &str, user: &ElementCallUser, room_id: &RoomId) -> Self {
        let mut process = must(
            Command::new("node")
                .arg(rtc_tool().join("ring.mjs"))
                .args([
                    setup,
                    kind,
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
            process,
            stdin,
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

impl Drop for RingingElementCall {
    fn drop(&mut self) {
        drop(self.stdin.take());
        let _ = self.process.wait();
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
    let room_id = meteor.call_room_with(&other).await;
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
    let room_id = meteor.call_room_with(&other).await;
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

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_of_an_ordinary_member_tells_meteor_of_a_call_without_ringing() {
    told_of_in_a_room_without_ringing("matrix_2_0").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_on_a_homeserver_without_matrix_rtc_tells_meteor_of_a_call_without_ringing() {
    told_of_in_a_room_without_ringing("legacy").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_matrix_2_0_mode_rings_meteor_in_a_direct_chat() {
    rung_in_a_direct_chat("matrix_2_0").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_rings_meteor_in_a_direct_chat() {
    rung_in_a_direct_chat("compatibility").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_on_a_homeserver_without_matrix_rtc_rings_meteor_in_a_direct_chat() {
    rung_in_a_direct_chat("legacy").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_matrix_2_0_mode_rings_meteor_and_sees_it_decline() {
    rung_and_declined("matrix_2_0").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn element_call_in_compatibility_mode_rings_meteor_and_sees_it_decline() {
    rung_and_declined("compatibility").await;
}

#[tokio::test(flavor = "multi_thread")]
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

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc"]
async fn meteor_starting_a_call_in_a_direct_chat_rings_the_other() {
    let homeserver = homeserver_of("matrix_2_0");
    let meteor = meteor("calls-live-ring", &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.call_room_with(&other).await;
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
#[tokio::test(flavor = "multi_thread")]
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
#[tokio::test(flavor = "multi_thread")]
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
