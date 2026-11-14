use super::super::account_testing::{BOB, CAROL, answer, requests, session, signed_in};
use super::*;
use crate::runtime::testing::App;
use meteor_net::testing::Route;
use ruma::user_id;
use serde_json::json;
use std::sync::atomic::{AtomicUsize, Ordering};

fn presence(user_id: &str, state: PresenceStateData) -> UserPresenceData {
    UserPresenceData {
        presence: state,
        ..unknown_presence(user_id)
    }
}

#[test]
fn presence_data_trims_the_status_message() {
    let alice = user_id!("@alice:example.org");
    let status = |message: &str| {
        presence_data(
            alice,
            &PresenceState::Online,
            None,
            None,
            Some(message.to_owned()),
            0,
        )
        .status_msg
    };

    assert_eq!(status("  at lunch\n"), Some("at lunch".to_owned()));
    assert_eq!(status(" \t "), None);
}

#[test]
fn presence_data_maps_states_and_last_active() {
    let alice = user_id!("@alice:localhost");
    let online = presence_data(
        alice,
        &PresenceState::Online,
        Some(5_000),
        Some(true),
        Some("Working".to_owned()),
        100_000,
    );
    assert_eq!(online.presence, PresenceStateData::Online);
    assert_eq!(online.last_active_millis, Some(95_000));
    assert!(online.currently_active);
    assert_eq!(online.status_msg.as_deref(), Some("Working"));

    let idle = presence_data(alice, &PresenceState::Unavailable, None, None, None, 0);
    assert_eq!(idle.presence, PresenceStateData::Unavailable);
    assert_eq!(idle.last_active_millis, None);
    assert!(!idle.currently_active);

    let custom = presence_data(alice, &PresenceState::from("busy"), None, None, None, 0);
    assert_eq!(custom.presence, PresenceStateData::Unknown);
}

#[test]
fn last_active_jitter_is_not_a_change() {
    let previous = UserPresenceData {
        last_active_millis: Some(1_000_000),
        ..presence(BOB, PresenceStateData::Offline)
    };
    let jittered = UserPresenceData {
        last_active_millis: Some(1_000_000 + LAST_ACTIVE_TOLERANCE_MILLIS),
        ..previous.clone()
    };
    let moved = UserPresenceData {
        last_active_millis: Some(1_000_001 + LAST_ACTIVE_TOLERANCE_MILLIS),
        ..previous.clone()
    };
    assert!(!is_meaningful_change(Some(&previous), &jittered));
    assert!(is_meaningful_change(Some(&previous), &moved));
    assert!(is_meaningful_change(None, &previous));
}

#[test]
fn state_and_status_changes_are_changes() {
    let previous = presence(BOB, PresenceStateData::Online);
    let idle = presence(BOB, PresenceStateData::Unavailable);
    let with_status = UserPresenceData {
        status_msg: Some("Lunch".to_owned()),
        ..previous.clone()
    };
    let active = UserPresenceData {
        currently_active: true,
        ..previous.clone()
    };
    assert!(is_meaningful_change(Some(&previous), &idle));
    assert!(is_meaningful_change(Some(&previous), &with_status));
    assert!(is_meaningful_change(Some(&previous), &active));
    assert!(!is_meaningful_change(Some(&previous), &previous.clone()));
}

#[test]
fn batch_keeps_latest_presence_per_user() {
    let mut batch = PresenceBatch::default();
    batch.push(presence(CAROL, PresenceStateData::Online));
    batch.push(presence(BOB, PresenceStateData::Online));
    batch.push(presence(CAROL, PresenceStateData::Unavailable));

    assert_eq!(
        batch.take(),
        vec![
            presence(BOB, PresenceStateData::Online),
            presence(CAROL, PresenceStateData::Unavailable),
        ]
    );
    assert!(batch.take().is_empty());
}

#[test]
fn recording_survives_a_poisoned_lock() {
    let presence_state = Arc::new(Presence::default());
    let poisoner = {
        let presence_state = presence_state.clone();
        std::thread::spawn(move || {
            let _cache = lock(&presence_state.cache);
            panic!("poisoning the presence cache");
        })
    };
    assert!(poisoner.join().is_err());

    presence_state.record(presence(BOB, PresenceStateData::Online));

    assert!(presence_state.cached(BOB).is_some());
}

fn answered_presence(state: &str) -> Route {
    Route::ok(json!({ "presence": state }))
}

fn presence_of(data: &serde_json::Value) -> Vec<(String, String)> {
    let batch = data.as_array().into_iter().flatten();
    batch
        .map(|presence| {
            let field = |name: &str| presence[name].as_str().unwrap_or_default().to_owned();
            (field("userId"), field("presence"))
        })
        .collect()
}

async fn batches_heard(app: &App, users: usize) -> Vec<Vec<(String, String)>> {
    app.heard
        .until(|heard| {
            let batches = heard
                .iter()
                .filter(|heard| heard.name == "presence_changed");
            let told = batches.map(|heard| heard.data.as_array().map_or(0, Vec::len));
            told.sum::<usize>() >= users
        })
        .await;
    let batches = app.heard.named("presence_changed");
    batches.iter().map(presence_of).collect()
}

/// The acceptance of the batch worker: a room's worth of lookups reaches the
/// member list as one event, and what is known stays known without asking.
#[tokio::test(crate = "crate::testing::scoped")]
async fn lookups_reach_the_ui_in_one_batch() -> Result<(), HubError> {
    let (app, account) = signed_in("presence_batch").await;
    answer(&app, "/presence/@bob", answered_presence("online"));
    answer(&app, "/presence/%40bob", answered_presence("online"));
    answer(&app, "/presence/@carol", answered_presence("unavailable"));
    answer(&app, "/presence/%40carol", answered_presence("unavailable"));

    let users = vec![BOB.to_owned(), CAROL.to_owned()];
    let at_once = user_presences(&account, users.clone())?;

    assert!(
        at_once
            .iter()
            .all(|presence| presence.presence == PresenceStateData::Unknown)
    );
    let batches = batches_heard(&app, 2).await;
    assert_eq!(
        batches,
        [vec![
            (BOB.to_owned(), "online".to_owned()),
            (CAROL.to_owned(), "unavailable".to_owned()),
        ]]
    );
    let looked_up = requests(&app, "/presence/").len();
    let known = user_presences(&account, users)?;
    assert_eq!(known[0].presence, PresenceStateData::Online);
    assert_eq!(requests(&app, "/presence/").len(), looked_up);
    Ok(())
}

/// A lookup outlives the switch to another account: what it finds out is of
/// the account that ended, and the new one neither shows nor keeps it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn presence_of_the_last_account_does_not_reach_the_next() -> Result<(), HubError> {
    let (app, alice) = signed_in("presence_switch").await;
    let ended = session(&alice);
    let bob = app.login("bob").await;

    ended
        .account
        .presence
        .record(presence(CAROL, PresenceStateData::Online));
    answer(&app, "/presence/", answered_presence("unavailable"));
    let seen = user_presences(&bob, vec![BOB.to_owned()])?;

    assert_eq!(seen[0].presence, PresenceStateData::Unknown);
    assert!(session(&bob).account.presence.cached(CAROL).is_none());
    let batches = batches_heard(&app, 1).await;
    assert_eq!(batches, [vec![(BOB.to_owned(), "unavailable".to_owned())]]);
    Ok(())
}

fn put_presence_bodies(app: &App) -> Vec<serde_json::Value> {
    let state = app.server.state();
    let puts = state
        .requests
        .iter()
        .filter(|(line, _)| line.starts_with("PUT") && line.contains("/presence/"));
    puts.map(|(_, body)| body.clone()).collect()
}

/// Sharing turned off stays off: until Dart says what to report, a beat must
/// not bring the user online.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_beat_says_nothing_before_the_app_reported_presence() {
    let (app, account) = signed_in("presence_unreported").await;

    repeat_own_presence(&session(&account)).await;

    assert!(put_presence_bodies(&app).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_beat_repeats_what_the_app_reported() -> Result<(), HubError> {
    let (app, account) = signed_in("presence_repeats").await;
    answer(&app, "/presence/", answered_presence("online"));
    answer(&app, "/presence/", Route::ok(json!({})));
    set_own_presence(&account, "unavailable".to_owned()).await?;
    let told = put_presence_bodies(&app).len();
    answer(&app, "/presence/", answered_presence("unavailable"));
    answer(&app, "/presence/", Route::ok(json!({})));

    repeat_own_presence(&session(&account)).await;

    let bodies = put_presence_bodies(&app);
    assert_eq!(bodies.len(), told + 1);
    assert_eq!(
        bodies.last().map(|body| &body["presence"]),
        Some(&json!("unavailable"))
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn offline_is_said_once_and_not_repeated() -> Result<(), HubError> {
    let (app, account) = signed_in("presence_offline").await;
    answer(&app, "/presence/", answered_presence("online"));
    answer(&app, "/presence/", Route::ok(json!({})));
    set_own_presence(&account, "offline".to_owned()).await?;
    assert_eq!(put_presence_bodies(&app).len(), 1);

    repeat_own_presence(&session(&account)).await;

    assert_eq!(put_presence_bodies(&app).len(), 1);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_status_message_survives_setting_presence() -> Result<(), HubError> {
    let (app, account) = signed_in("presence_status").await;
    let status = Route::ok(json!({ "presence": "online", "status_msg": " Lunch " }));
    answer(&app, "/presence/", status);
    answer(&app, "/presence/", Route::ok(json!({})));

    set_own_presence(&account, "online".to_owned()).await?;

    assert_eq!(
        put_presence_bodies(&app),
        [json!({ "presence": "online", "status_msg": "Lunch" })]
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unsupported_presence_is_refused() {
    let (app, account) = signed_in("presence_unsupported").await;

    assert!(set_own_presence(&account, "busy".to_owned()).await.is_err());

    assert!(put_presence_bodies(&app).is_empty());
}

fn counted_heartbeat(
    syncing: watch::Receiver<bool>,
) -> (Arc<AtomicUsize>, tokio::task::JoinHandle<()>) {
    let beats = Arc::new(AtomicUsize::new(0));
    let counted = beats.clone();
    let task = tokio::spawn(async move {
        heartbeat(syncing, || {
            let counted = counted.clone();
            async move {
                counted.fetch_add(1, Ordering::SeqCst);
            }
        })
        .await;
    });
    (beats, task)
}

async fn periods_pass(periods: u32) {
    tokio::time::sleep(OWN_PRESENCE_HEARTBEAT * periods + OWN_PRESENCE_HEARTBEAT / 2).await;
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn the_heartbeat_beats_once_a_period_while_syncing() {
    let (_syncing, wanted) = watch::channel(true);
    let (beats, _task) = counted_heartbeat(wanted);

    tokio::time::sleep(OWN_PRESENCE_HEARTBEAT / 2).await;
    assert_eq!(beats.load(Ordering::SeqCst), 0, "the app said so just now");

    periods_pass(3).await;
    assert_eq!(beats.load(Ordering::SeqCst), 3);
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn the_heartbeat_stops_with_sync_and_comes_back_with_it() {
    let (syncing, wanted) = watch::channel(true);
    let (beats, _task) = counted_heartbeat(wanted);
    periods_pass(1).await;
    assert_eq!(beats.load(Ordering::SeqCst), 1);

    assert!(syncing.send(false).is_ok());
    periods_pass(5).await;
    assert_eq!(beats.load(Ordering::SeqCst), 1);

    assert!(syncing.send(true).is_ok());
    periods_pass(1).await;
    assert_eq!(beats.load(Ordering::SeqCst), 2);
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn the_heartbeat_ends_with_the_sync_control() {
    let (syncing, wanted) = watch::channel(true);
    let (_beats, task) = counted_heartbeat(wanted);

    drop(syncing);

    assert!(task.await.is_ok());
}
