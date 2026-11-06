//! What the tests of the account operations share.

use crate::accounts::Account;
use crate::runtime::{Session, testing::App};
use meteor_net::testing::Route;
use serde_json::{Value, json};
use std::sync::Arc;

pub(super) const BOB: &str = "@bob:localhost";
pub(super) const CAROL: &str = "@carol:localhost";

pub(super) async fn signed_in(test: &str) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    (app, account)
}

pub(super) fn session(account: &Account) -> Arc<Session> {
    match account.session() {
        Some(session) => session,
        None => panic!("the account has ended"),
    }
}

/// The bodies of the requests whose line has `text`.
pub(super) fn requests(app: &App, text: &str) -> Vec<Value> {
    let state = app.server.state();
    let matching = state
        .requests
        .iter()
        .filter(|(line, _)| line.contains(text));
    matching.map(|(_, body)| body.clone()).collect()
}

/// The next request whose line has `text` gets `route`.
pub(super) fn answer(app: &App, text: &'static str, route: Route) {
    app.server.state().failures.push((text, route));
}

pub(super) fn server_error() -> Route {
    Route::with_status(
        "500 Internal Server Error",
        json!({ "errcode": "M_UNKNOWN" }),
    )
}

/// Has sync bring `events` of global account data, as if another device made
/// the change, and returns with them committed.
pub(super) async fn account_data_arrives(app: &App, events: Vec<Value>) {
    let extensions = json!({ "account_data": { "global": events } });
    let response = json!({ "extensions": extensions });
    app.server.state().room_responses.push_back(response);
    app.sync_rooms(json!({})).await;
}
