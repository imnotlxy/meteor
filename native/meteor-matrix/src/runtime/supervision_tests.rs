use super::{
    Pair, PairEnd, RoomChanges, Running, keep_pairs_running, until_told_otherwise, wait_past,
};
use crate::accounts::{Account, AccountRuntime};
use crate::crypto::test_server::ALICE;
use crate::runtime::testing::{App, SessionEnder, member, new_room, state_event};
use crate::runtime::{MatrixRuntime, Session};
use futures_util::{FutureExt, future::BoxFuture};
use meteor_dto::HubError;
use meteor_net::testing::Route;
use meteor_sync::Generation;
use serde_json::{Value, json};
use std::{
    collections::VecDeque,
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};
use tokio::sync::{mpsc, watch};

fn session_of(account: &Account) -> Arc<Session> {
    match account.session() {
        Some(session) => session,
        None => panic!("the account has no session"),
    }
}

fn rejected() -> Route {
    Route::with_status(
        "400 Bad Request",
        json!({ "errcode": "M_BAD_JSON", "error": "no" }),
    )
}

fn revoked() -> Route {
    Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "gone" }),
    )
}

fn is_failing(state: &Value) -> bool {
    state["state"] == "connecting"
}

async fn running_app(name: &str) -> (App, Arc<Account>) {
    let app = App::start(name).await;
    let account = app.login("alice").await;
    app.heard.until_idle().await;
    (app, account)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_login_connects_both_connections_and_lists_the_rooms() {
    let (app, _account) = running_app("login-connects").await;
    let entry = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ "!room:localhost": entry })).await;
    app.heard.until_listed("!room:localhost").await;

    let connections = app.server.state().connections.clone();
    assert!(connections.iter().any(|name| name == "room-list"));
    assert!(connections.iter().any(|name| name == "meteor-e2ee"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_rejecting_sync_shows_and_sync_goes_on_when_it_stops() {
    let (app, account) = running_app("rejected").await;
    let recoveries = session_of(&account).sync.subscribe_to_recoveries();
    app.server.state().failures.push(("/sync", rejected()));

    app.heard.until_sync_state(is_failing).await;
    session_of(&account).sync.retry_now();
    app.heard.until_idle().await;
    assert!(recoveries.has_changed().unwrap_or(false));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sync_rejected_over_and_over_says_so_and_never_stops_trying() {
    let (app, account) = running_app("keeps-failing").await;
    let failures = std::iter::repeat_n(("/sync", rejected()), 6);
    app.server.state().failures.extend(failures);

    let mut tries = account.session().map(|session| session.sync.clone());
    let retrying = async {
        loop {
            if let Some(sync) = tries.as_mut() {
                sync.retry_now();
            }
            tokio::task::yield_now().await;
        }
    };
    tokio::select! {
        () = app.heard.until_sync_state(|state| state["errorCode"] == "syncKeepsFailing") => {}
        () = retrying => {}
    }
    session_of(&account).sync.retry_now();
    let done = async {
        loop {
            session_of(&account).sync.retry_now();
            tokio::task::yield_now().await;
        }
    };
    tokio::select! {
        () = app.heard.until_idle() => {}
        () = done => {}
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unreadable_answer_looks_at_the_server_until_it_is_back() {
    let (app, account) = running_app("offline").await;
    {
        let mut state = app.server.state();
        state
            .failures
            .push(("/versions", Route::page("503 Service Unavailable", "down")));
        state
            .failures
            .push(("/sync", Route::page("200 OK", "<html>")));
    }
    app.heard
        .until_sync_state(|state| is_failing(state) && state["retryAtMillis"].is_null())
        .await;
    session_of(&account).sync.retry_now();
    app.heard.until_idle().await;
    assert!(app.server.requests.has("/versions"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unknown_position_starts_over_from_nothing_without_a_failure_showing() {
    let (app, _account) = running_app("unknown-pos").await;
    app.server.state().forget_positions();
    let entry = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ "!after:localhost": entry })).await;
    let states = app.heard.named("sync_state");
    assert!(!states.iter().any(is_failing), "{states:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_server_ending_the_session_signs_out_and_keeps_the_account_for_a_sign_in() {
    let (app, account) = running_app("session-over").await;
    app.server.state().failures.push(("/sync", revoked()));
    app.heard
        .until(|heard| heard.iter().any(|heard| heard.name == "logged_out"))
        .await;
    assert!(app.manager.foreground().is_none());

    assert!(account.dir().card().session_ended);
    assert!(account.dir().native().exists());
    let listed = app.manager.list_accounts().await.accounts;
    assert_eq!(listed.len(), 1);
    assert!(listed[0].needs_sign_in);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_session_the_server_ended_is_not_tried_again_on_the_next_launch() {
    let (app, account) = running_app("session-over-restart").await;
    app.server.state().failures.push(("/sync", revoked()));
    app.heard
        .until(|heard| heard.iter().any(|heard| heard.name == "logged_out"))
        .await;
    // What a restore that succeeds would clear: the next launch must not
    // tell the ended session from one that only failed to start.
    let cleared = account.dir().set_needs_sign_in(false);
    assert!(cleared.is_ok(), "{cleared:?}");
    let (server, dir) = app.stop().await;
    let asked_before = server.requests.lines();

    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;

    assert_eq!(app.heard.named("session_restored"), [json!(false)]);
    assert!(app.manager.foreground().is_none());
    let listed = app.manager.list_accounts().await.accounts;
    assert_eq!(listed.len(), 1);
    assert!(listed[0].needs_sign_in);
    app.manager.shutdown().await;
    assert_eq!(app.server.requests.lines(), asked_before);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_restart_of_the_app_goes_on_from_where_sync_was() {
    let (app, _account) = running_app("restart").await;
    let entry = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ "!room:localhost": entry })).await;
    let (server, dir) = app.stop().await;
    let seen_before = server.state().syncs.len();

    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;
    app.heard.until_listed("!room:localhost").await;
    app.heard.until_idle().await;

    let state = app.server.state();
    let rooms_rounds = state.syncs[seen_before..]
        .iter()
        .zip(&state.connections[seen_before..]);
    let first = rooms_rounds
        .filter(|(_, connection)| *connection == "room-list")
        .map(|(seen, _)| seen.pos.clone())
        .next();
    assert!(first.is_some_and(|pos| pos.is_some()), "it started over");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_hot_restart_hears_the_state_again_without_anything_stopping() {
    let (app, _account) = running_app("hot-restart").await;
    let states_before = app.heard.named("sync_state").len();
    app.manager.configure(app.dir.to_path_buf()).await;

    assert_eq!(app.heard.named("sync_state").len(), states_before + 1);
    assert_eq!(
        app.heard.named("session_restored").last(),
        Some(&json!(true))
    );
    assert!(app.manager.foreground().is_some());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_held_back_publishes_its_device_and_connects_only_when_told() {
    let ender = SessionEnder::default();
    let runtime = MatrixRuntime::new(ender.callback()).with_sync_on_request();
    let app = App::with_runtime("on-request", Arc::new(runtime), ender).await;
    let account = app.login("alice").await;
    let sync = session_of(&account).sync.clone();

    sync.encryption_set_up_tried().await;
    assert!(app.server.requests.has("/keys/upload"));
    assert!(!app.server.requests.has("/sync"));

    sync.start_syncing();
    app.heard.until_idle().await;
    sync.stop_syncing().await;
    let asked = app.server.requests.count("/sync");
    let states = app.heard.named("sync_state");
    assert_eq!(
        states.last().map(|state| &state["state"]),
        Some(&json!("updating"))
    );

    let entry = new_room(vec![member(ALICE, "join", None)], false);
    app.server
        .state()
        .room_responses
        .push_back(json!({ "rooms": { "!later:localhost": entry } }));
    assert_eq!(app.server.requests.count("/sync"), asked);

    sync.start_syncing();
    app.heard.until_listed("!later:localhost").await;
    app.heard.until_idle().await;
}

/// Power levels past what a room version allows reach the runtime as they
/// are, and sync has to go on (CVE-2025-59047).
#[tokio::test(crate = "crate::testing::scoped")]
async fn wild_power_levels_leave_the_account_syncing() {
    let (app, _account) = running_app("wild-power-levels").await;
    let mut entry = new_room(vec![member(ALICE, "join", None)], true);
    let levels = state_event(
        "m.room.power_levels",
        "",
        json!({
            "users_default": 9_007_199_254_740_993_u64,
            "users": { ALICE: "a lot", "@bob:localhost": -9_007_199_254_740_993_i64 },
            "notifications": "none",
        }),
    );
    if let Some(state) = entry["required_state"].as_array_mut() {
        state.push(levels);
    }
    app.sync_rooms(json!({ "!wild:localhost": entry })).await;
    app.heard.until_listed("!wild:localhost").await;
    let states = app.heard.named("sync_state");
    assert!(!states.iter().any(is_failing), "{states:?}");
}

/// An invite that can't be read must neither stop the response it came in
/// nor the ones after it, which would stall the account (CVE-2025-66622).
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_malformed_invite_leaves_the_account_syncing() {
    let (app, _account) = running_app("malformed-invite").await;
    let bad_invite = json!({
        "initial": true,
        "invite_state": [
            { "type": "m.room.member", "state_key": ALICE, "content": "not an object" },
            { "type": "m.room.join_rules", "state_key": "", "sender": 7,
              "content": { "join_rule": { "custom": true } } },
            "not an event",
        ],
    });
    let good = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ "!bad:localhost": bad_invite, "!good:localhost": good }))
        .await;
    app.heard.until_listed("!good:localhost").await;
    app.heard.until_listed("!bad:localhost").await;

    let next = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ "!next:localhost": next })).await;
    let states = app.heard.named("sync_state");
    assert!(!states.iter().any(is_failing), "{states:?}");
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn what_the_server_demands_cannot_be_cut_short() {
    let (retry_now, mut told) = watch::channel(0_u64);
    let mut waiting = Box::pin(wait_past(
        &mut told,
        Duration::from_secs(120),
        Duration::from_secs(120),
    ));
    retry_now.send_replace(1);
    assert!((&mut waiting).now_or_never().is_none());
    let mut waiting = {
        tokio::time::sleep(Duration::from_secs(119)).await;
        assert!((&mut waiting).now_or_never().is_none());
        waiting
    };
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!((&mut waiting).now_or_never().is_some());
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn the_rest_of_a_wait_ends_when_the_user_says_so() {
    let (retry_now, mut told) = watch::channel(0_u64);
    let waiting = wait_past(&mut told, Duration::ZERO, Duration::from_secs(3600));
    tokio::pin!(waiting);
    assert!((&mut waiting).now_or_never().is_none());
    retry_now.send_replace(1);
    let started = tokio::time::Instant::now();
    waiting.await;
    assert_eq!(started.elapsed(), Duration::ZERO);
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn a_wait_ends_by_itself() {
    let (_retry_now, mut told) = watch::channel(0_u64);
    until_told_otherwise(&mut told, Duration::from_secs(1)).await;
}

/// Runs the account without any connection: the tests below bring their own.
struct NoConnections(MatrixRuntime);

impl AccountRuntime for NoConnections {
    fn restore<'a>(&'a self, account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), HubError>> {
        self.0.restore(account)
    }

    fn run<'a>(&'a self, _account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(std::future::ready(Ok(())))
    }

    fn caught_up<'a>(&'a self, _account: &'a Arc<Account>) -> BoxFuture<'a, ()> {
        Box::pin(std::future::pending())
    }

    fn wind_down<'a>(
        &'a self,
        _account: &'a Arc<Account>,
    ) -> BoxFuture<'a, Option<meteor_dto::AccountUnreadData>> {
        Box::pin(std::future::pending())
    }
}

/// Ends each run as told, and then stays up.
struct ScriptedPair {
    ends: VecDeque<PairEnd>,
    generations: mpsc::UnboundedSender<Generation>,
}

impl Pair for ScriptedPair {
    async fn run(&mut self, generation: Generation) -> PairEnd {
        let _ = self.generations.send(generation);
        match self.ends.pop_front() {
            Some(end) => end,
            None => std::future::pending().await,
        }
    }
}

struct Supervised {
    app: App,
    running: Arc<Running>,
    sessions_over: Arc<Mutex<u32>>,
}

async fn supervised(name: &str) -> Supervised {
    let ender = SessionEnder::default();
    let runtime = NoConnections(MatrixRuntime::new(ender.callback()));
    let app = App::with_runtime(name, Arc::new(runtime), ender).await;
    let account = app.login("alice").await;
    let sessions_over = Arc::new(Mutex::new(0));
    let counted = sessions_over.clone();
    let running = Running::new(
        &account,
        session_of(&account),
        RoomChanges::channel().0,
        Arc::new(move |_| {
            *counted.lock().unwrap_or_else(PoisonError::into_inner) += 1;
        }),
    );
    Supervised {
        app,
        running: Arc::new(running),
        sessions_over,
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn each_new_pair_gets_a_generation_no_pair_had_and_failures_show() {
    let Supervised { app, running, .. } = supervised("generations").await;
    let (generations, mut started) = mpsc::unbounded_channel();
    let pair = ScriptedPair {
        ends: VecDeque::from([
            PairEnd::Failed("first".to_owned()),
            PairEnd::Failed("second".to_owned()),
        ]),
        generations,
    };
    let supervising = running.clone();
    let keeping = tokio::spawn(async move { keep_pairs_running(&supervising, pair).await });

    let first = started.recv().await;
    app.heard
        .until_sync_state(|state| {
            is_failing(state) && state["errorDetails"] == "first" && state["retryAtMillis"].is_u64()
        })
        .await;
    running.control().retry_now();
    let second = started.recv().await;
    running.control().retry_now();
    let third = started.recv().await;
    keeping.abort();

    assert_eq!(first, Some(Generation(1)));
    assert_eq!(second, Some(Generation(2)));
    assert_eq!(third, Some(Generation(3)));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_end_of_the_session_ends_the_pairs_and_tells_so_once() {
    let Supervised {
        running,
        sessions_over,
        ..
    } = supervised("session-end").await;
    let (generations, mut started) = mpsc::unbounded_channel();
    let pair = ScriptedPair {
        ends: VecDeque::from([PairEnd::SessionOver]),
        generations,
    };
    keep_pairs_running(&running, pair).await;

    assert_eq!(started.recv().await, Some(Generation(1)));
    assert_eq!(started.try_recv().ok(), None);
    assert_eq!(
        *sessions_over.lock().unwrap_or_else(PoisonError::into_inner),
        1
    );
}

#[test]
fn waits_between_restarts_stay_short() {
    use super::{RESTART_BASE_DELAY, RESTART_MAX_DELAY, exponential};
    assert_eq!(
        exponential(0, RESTART_BASE_DELAY, RESTART_MAX_DELAY),
        RESTART_BASE_DELAY
    );
    assert_eq!(
        exponential(1, RESTART_BASE_DELAY, RESTART_MAX_DELAY),
        RESTART_BASE_DELAY * 2
    );
    assert_eq!(
        exponential(40, RESTART_BASE_DELAY, RESTART_MAX_DELAY),
        RESTART_MAX_DELAY
    );
    assert!(RESTART_MAX_DELAY <= Duration::from_secs(10));
}
