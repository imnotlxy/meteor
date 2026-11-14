//! A Meteor in a call in another process, which a test kills: only a process
//! that dies shows that the delayed leave ends its membership. Used by
//! `calls_live_tests`; outside of its module so that their filter leaves the
//! body of the other process out.

use super::join_call;
use crate::accounts::{Account, AccountManager, PasswordLogin, SyncPolicy};
use crate::runtime::{
    MatrixRuntime,
    testing::{Heards, SessionEnder},
};
use crate::testing::{ScratchDir, scratch_dir};
use meteor_dto::CallIntentData;
use ruma::RoomId;
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Read},
    path::Path,
    process::{Child, Command, Stdio},
    sync::Arc,
};

const HOMESERVER: &str = "METEOR_TEST_CALL_HOMESERVER";
const USER: &str = "METEOR_TEST_CALL_USER";
const PASSWORD: &str = "METEOR_TEST_CALL_PASSWORD";
const ROOM: &str = "METEOR_TEST_CALL_ROOM";
/// Where the other process keeps its account, so that a later process
/// restores the same device.
const DIR: &str = "METEOR_TEST_CALL_DIR";
/// Set for a process that only signs in its device, and leaves.
const SIGN_IN_ONLY: &str = "METEOR_TEST_CALL_SIGN_IN_ONLY";
const IN_THE_CALL: &str = "in the call";
/// Starts the line with the media key the device encrypts with, as Dart is
/// told of it.
const OWN_KEY: &str = "own key ";

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

/// A new user of `homeserver`, as its name and password.
pub(super) async fn registered_user(homeserver: &str, prefix: &str) -> (String, String) {
    let name = format!("{prefix}{}", ruma::TransactionId::new()).to_lowercase();
    let password = format!("{name}-password");
    let body =
        json!({ "username": name, "password": password, "auth": { "type": "m.login.dummy" } });
    let response = must(
        reqwest::Client::new()
            .post(format!("{homeserver}/_matrix/client/v3/register"))
            .header("content-type", "application/json")
            .body(body.to_string())
            .send()
            .await,
    );
    assert!(
        response.status().is_success(),
        "{:?}",
        response.text().await
    );
    (name, password)
}

/// A new device of `name`, signed in as the app signs in.
pub(super) async fn sign_in(
    dir: &ScratchDir,
    homeserver: &str,
    name: &str,
    password: &str,
) -> (Arc<AccountManager>, Arc<Heards>, Arc<Account>) {
    let ender = SessionEnder::default();
    let heard = Arc::new(Heards::default());
    let manager = AccountManager::new(
        heard.clone(),
        Arc::new(MatrixRuntime::new(ender.callback())),
        SyncPolicy::ForegroundOnly,
    );
    manager.configure(dir.to_path_buf()).await;
    let login = PasswordLogin {
        homeserver_url: homeserver.to_owned(),
        username: name.to_owned(),
        password: password.to_owned(),
        device_id: None,
        expected_user_id: None,
    };
    must(manager.password_login(&manager.issue(None), login).await);
    let Some(account) = manager.foreground() else {
        panic!("no account is running");
    };
    (manager, heard, account)
}

/// The first event `name` that `wanted` takes, once there is one.
async fn until_heard(heard: &Heards, name: &str, wanted: impl Fn(&Value) -> bool) -> Value {
    heard
        .until(|heard| {
            heard
                .iter()
                .any(|heard| heard.name == name && wanted(&heard.data))
        })
        .await;
    match heard.named(name).into_iter().find(|data| wanted(data)) {
        Some(data) => data,
        None => panic!("what was heard is gone"),
    }
}

/// The LiveKit identity of this device's membership in the call of `room`,
/// once the call session shows it.
async fn own_identity(heard: &Heards, room: &str) -> Value {
    let of_own_member = |call: &Value| {
        let member_id = &call["own"]["memberId"];
        let participants = call["participants"].as_array().into_iter().flatten();
        participants
            .filter(|participant| participant["isOwnDevice"] == true)
            .find(|participant| !member_id.is_null() && participant["memberId"] == *member_id)
            .map(|participant| participant["livekitIdentities"][0].clone())
    };
    heard
        .until(|heard| {
            heard
                .iter()
                .rfind(|heard| heard.name == "call_session" && heard.data["roomId"] == room)
                .is_some_and(|call| of_own_member(&call.data).is_some())
        })
        .await;
    let sessions = heard.named("call_session");
    let latest = sessions.into_iter().rfind(|call| call["roomId"] == room);
    match latest.as_ref().and_then(of_own_member) {
        Some(identity) => identity,
        None => panic!("the call session is gone"),
    }
}

/// The account kept in `dir`, or a new device of `name` there if there is
/// none, signed in as the app signs in.
async fn restored_or_signed_in(
    dir: &Path,
    homeserver: &str,
    name: &str,
    password: &str,
) -> (Arc<AccountManager>, Arc<Heards>, Arc<Account>) {
    let heard = Arc::new(Heards::default());
    let manager = AccountManager::new(
        heard.clone(),
        Arc::new(MatrixRuntime::new(SessionEnder::default().callback())),
        SyncPolicy::ForegroundOnly,
    );
    manager.configure(dir.to_path_buf()).await;
    if manager.foreground().is_none() {
        let login = PasswordLogin {
            homeserver_url: homeserver.to_owned(),
            username: name.to_owned(),
            password: password.to_owned(),
            device_id: None,
            expected_user_id: None,
        };
        must(manager.password_login(&manager.issue(None), login).await);
    }
    let Some(account) = manager.foreground() else {
        panic!("no account is running");
    };
    (manager, heard, account)
}

/// The other process, from when its device is in the call.
pub(super) struct MeteorInACall(Child);

impl MeteorInACall {
    pub(super) fn start(homeserver: &str, name: &str, password: &str, room_id: &RoomId) -> Self {
        Self::spawn(homeserver, name, password, room_id, None).0
    }

    /// The other process with its account in `dir`, where a process started
    /// earlier with the same `dir` left it, from when its device is in the
    /// encrypted call of `room_id` and has a media key, which it returns.
    pub(super) fn start_in(
        dir: &Path,
        homeserver: &str,
        name: &str,
        password: &str,
        room_id: &RoomId,
    ) -> (Self, Value) {
        let (this, own_key) = Self::spawn(homeserver, name, password, room_id, Some(dir));
        match own_key {
            Some(own_key) => (this, own_key),
            None => panic!("the other process told of no key of its own"),
        }
    }

    /// Signs in a device of `name` in `dir` in another process, which a later
    /// [`MeteorInACall::start_in`] in `dir` restores: a device that already
    /// was in `room_id` when others joined its call, as they encrypt their
    /// memberships only for the devices there then.
    pub(super) fn sign_in_in(
        dir: &Path,
        homeserver: &str,
        name: &str,
        password: &str,
        room_id: &RoomId,
    ) {
        let Ok(this_test_binary) = std::env::current_exe() else {
            panic!("the test binary has no path");
        };
        let status = must(
            Command::new(this_test_binary)
                .args([
                    "--exact",
                    "ops::calls_live_process::meteor_in_a_call",
                    "--ignored",
                ])
                .env(HOMESERVER, homeserver)
                .env(USER, name)
                .env(PASSWORD, password)
                .env(ROOM, room_id.as_str())
                .env(DIR, dir)
                .env(SIGN_IN_ONLY, "1")
                .stdout(Stdio::null())
                .status(),
        );
        assert!(status.success(), "the other process failed to sign in");
    }

    fn spawn(
        homeserver: &str,
        name: &str,
        password: &str,
        room_id: &RoomId,
        dir: Option<&Path>,
    ) -> (Self, Option<Value>) {
        let Ok(this_test_binary) = std::env::current_exe() else {
            panic!("the test binary has no path");
        };
        let mut command = Command::new(this_test_binary);
        command
            .args([
                "--exact",
                "ops::calls_live_process::meteor_in_a_call",
                "--ignored",
                "--nocapture",
            ])
            .env(HOMESERVER, homeserver)
            .env(USER, name)
            .env(PASSWORD, password)
            .env(ROOM, room_id.as_str())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped());
        if let Some(dir) = dir {
            command.env(DIR, dir);
        }
        let mut child = must(command.spawn());
        let Some(stdout) = child.stdout.take() else {
            panic!("the other process has no stdout");
        };
        let mut own_key = None;
        let mut in_the_call = false;
        let mut lines = BufReader::new(stdout).lines();
        for line in lines.by_ref().map_while(Result::ok) {
            if let Some(key) = line.strip_prefix(OWN_KEY) {
                own_key = Some(must(serde_json::from_str(key)));
            }
            if line == IN_THE_CALL {
                in_the_call = true;
                break;
            }
        }
        assert!(in_the_call, "the other process failed to join the call");
        // What it prints later must not find its stdout closed.
        std::thread::spawn(move || lines.for_each(drop));
        (Self(child), own_key)
    }

    /// Ends the process without letting it leave.
    pub(super) fn kill(mut self) {
        must(self.0.kill());
        let _ = self.0.wait();
    }
}

impl Drop for MeteorInACall {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// The body of [`MeteorInACall`]: joins the call and stays in it until its
/// stdin closes or it is killed.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "only runs as the other process of a test"]
async fn meteor_in_a_call() {
    let var = |name| match std::env::var(name) {
        Ok(value) => value,
        Err(_) => panic!("{name} is not set"),
    };
    let room = var(ROOM);
    let kept = std::env::var(DIR).ok();
    let (_manager, heard, account, _dir) = match &kept {
        None => {
            let dir = scratch_dir("calls-live-process");
            let (manager, heard, account) =
                sign_in(&dir, &var(HOMESERVER), &var(USER), &var(PASSWORD)).await;
            (manager, heard, account, Some(dir))
        }
        Some(kept) => {
            let (manager, heard, account) = restored_or_signed_in(
                Path::new(kept),
                &var(HOMESERVER),
                &var(USER),
                &var(PASSWORD),
            )
            .await;
            (manager, heard, account, None)
        }
    };
    heard.until_listed(&room).await;
    if std::env::var_os(SIGN_IN_ONLY).is_some() {
        return;
    }
    must(join_call(&account, &room, CallIntentData::Audio).await);
    if kept.is_some() {
        let key = until_heard(&heard, "call_media_key", |key| {
            key["roomId"] == room.as_str() && key["participantIdentity"].is_null()
        })
        .await;
        let identity = own_identity(&heard, &room).await;
        let own = json!({ "index": key["index"], "key": key["key"], "identity": identity });
        println!("{OWN_KEY}{own}");
    }
    println!("{IN_THE_CALL}");
    let waiting = tokio::task::spawn_blocking(|| std::io::stdin().read_to_end(&mut Vec::new()));
    let _ = waiting.await;
}
