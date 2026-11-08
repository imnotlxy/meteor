//! An account's [`Rtc`] against the test server, with the room endpoints a
//! test scripts.

use super::Rtc;
use crate::crypto::{
    Security,
    test_server::{ALICE, RoomsApi, TestDevice, TestServer},
};
use crate::send::MachineMessages;
use meteor_net::AccountTasks;
use meteor_net::testing::Route;
use serde_json::{Value, json};
use std::sync::Arc;

pub(super) const ROOM: &str = "!room:localhost";

pub(super) struct Fixture {
    pub(super) server: TestServer,
    pub(super) device: TestDevice,
    pub(super) rtc: Rtc,
    _tasks: AccountTasks,
}

impl Fixture {
    pub(super) async fn new() -> Self {
        let server = TestServer::start().await;
        let device = TestDevice::new(&server, ALICE, "ALICE").await;
        let (rtc, tasks) = rtc_of(&device);
        Self {
            server,
            device,
            rtc,
            _tasks: tasks,
        }
    }

    /// Answers what `api` answers before the test server does.
    pub(super) fn script(&self, api: impl FnMut(&str, &Value) -> Option<Route> + Send + 'static) {
        let api: RoomsApi = Box::new(api);
        self.server.state().rooms_api = Some(api);
    }

    pub(super) fn lines(&self, fragment: &str) -> Vec<String> {
        self.server
            .requests
            .lines()
            .into_iter()
            .filter(|line| line.contains(fragment))
            .collect()
    }
}

/// The [`Rtc`] of `device`, whose work runs as the tasks returned.
pub(super) fn rtc_of(device: &TestDevice) -> (Rtc, AccountTasks) {
    let store = Arc::new(device.state.clone());
    let tasks = AccountTasks::new();
    let machine = Arc::new(MachineMessages::new(
        device.net.clone(),
        store.clone(),
        Arc::default(),
    ));
    let security = Security::new(
        device.driver.clone(),
        device.net.clone(),
        store.clone(),
        tasks.clone(),
        machine.clone(),
    );
    let rtc = Rtc::new(
        device.net.clone(),
        store,
        device.driver.clone(),
        security,
        machine,
    );
    (rtc, tasks)
}

pub(super) fn unrecognized() -> Route {
    Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_UNRECOGNIZED", "error": "Unrecognized request" }),
    )
}
