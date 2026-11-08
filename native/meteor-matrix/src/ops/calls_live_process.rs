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
use serde_json::json;
use std::{
    io::{BufRead, BufReader, Read},
    process::{Child, Command, Stdio},
    sync::Arc,
};

const HOMESERVER: &str = "METEOR_TEST_CALL_HOMESERVER";
const USER: &str = "METEOR_TEST_CALL_USER";
const PASSWORD: &str = "METEOR_TEST_CALL_PASSWORD";
const ROOM: &str = "METEOR_TEST_CALL_ROOM";
const IN_THE_CALL: &str = "in the call";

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

/// The other process, from when its device is in the call.
pub(super) struct MeteorInACall(Child);

impl MeteorInACall {
    pub(super) fn start(homeserver: &str, name: &str, password: &str, room_id: &RoomId) -> Self {
        let Ok(this_test_binary) = std::env::current_exe() else {
            panic!("the test binary has no path");
        };
        let mut child = must(
            Command::new(this_test_binary)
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
                .stdout(Stdio::piped())
                .spawn(),
        );
        let Some(stdout) = child.stdout.take() else {
            panic!("the other process has no stdout");
        };
        let in_the_call = BufReader::new(stdout)
            .lines()
            .map_while(Result::ok)
            .any(|line| line == IN_THE_CALL);
        assert!(in_the_call, "the other process failed to join the call");
        Self(child)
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
#[tokio::test(flavor = "multi_thread")]
#[ignore = "only runs as the other process of a test"]
async fn meteor_in_a_call() {
    let var = |name| match std::env::var(name) {
        Ok(value) => value,
        Err(_) => panic!("{name} is not set"),
    };
    let room = var(ROOM);
    let dir = scratch_dir("calls-live-process");
    let (_manager, heard, account) =
        sign_in(&dir, &var(HOMESERVER), &var(USER), &var(PASSWORD)).await;
    heard.until_listed(&room).await;
    must(join_call(&account, &room, CallIntentData::Audio).await);
    println!("{IN_THE_CALL}");
    let waiting = tokio::task::spawn_blocking(|| std::io::stdin().read_to_end(&mut Vec::new()));
    let _ = waiting.await;
}
