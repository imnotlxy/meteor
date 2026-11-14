use super::*;
use crate::rtc::testing::{Fixture, unrecognized};
use meteor_net::testing::Route;
use ruma::owned_room_id;
use serde_json::{Value, json};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const UNSTABLE_SCHEDULE: &str =
    "PUT /_matrix/client/unstable/org.matrix.msc4140/rooms/!room:localhost/delayed_event/";
const STABLE_SCHEDULE: &str = "PUT /_matrix/client/v3/rooms/!room:localhost/delayed_event/";
const UNSTABLE_UPDATE: &str = "POST /_matrix/client/unstable/org.matrix.msc4140/delayed_events/";
const STABLE_UPDATE: &str = "POST /_matrix/client/v1/delayed_events/";
const LEGACY_DELAY: &str = "org.matrix.msc4140.delay=20000";
const CALL_MEMBER: &str = "org.matrix.msc3401.call.member";
const MEMBER_KEY: &str = "_@alice:localhost_ALICE";

fn versions(features: Value) -> Route {
    Route::ok(json!({ "versions": ["v1.11"], "unstable_features": features }))
}

fn leave() -> DelayedEvent {
    DelayedEvent {
        room_id: owned_room_id!("!room:localhost"),
        event_type: "org.matrix.msc4143.rtc.member".to_owned(),
        content: match serde_json::value::to_raw_value(&json!({})) {
            Ok(json) => Raw::from_json(json),
            Err(error) => panic!("{error}"),
        },
        delay: Duration::from_secs(20),
        sticky_duration: Some(Duration::from_secs(3600)),
    }
}

fn call_member_leave() -> DelayedStateEvent {
    DelayedStateEvent {
        room_id: owned_room_id!("!room:localhost"),
        event_type: CALL_MEMBER.to_owned(),
        state_key: MEMBER_KEY.to_owned(),
        content: match serde_json::value::to_raw_value(&json!({})) {
            Ok(json) => Raw::from_json(json),
            Err(error) => panic!("{error}"),
        },
        delay: Duration::from_secs(20),
    }
}

/// A server that advertises `features` and takes delayed events only as the
/// query parameter of the ordinary endpoints, as Synapse did before it had
/// the dedicated paths.
fn legacy_server(fixture: &Fixture, features: Value) {
    fixture.script(move |line, _| {
        if line.contains("/versions") {
            Some(versions(features.clone()))
        } else if line.contains("/capabilities") {
            Some(Route::ok(json!({ "capabilities": {} })))
        } else if line.contains(LEGACY_DELAY) {
            Some(Route::ok(json!({ "delay_id": "legacy" })))
        } else if line.starts_with(UNSTABLE_UPDATE) && line.contains("/legacy ") {
            Some(Route::ok(json!({})))
        } else if line.contains("delayed_event") {
            Some(unrecognized())
        } else if line.starts_with("PUT ") && (line.contains("/state/") || line.contains("/send/"))
        {
            Some(Route::ok(json!({ "event_id": "$sent_right_away" })))
        } else {
            None
        }
    });
}

/// A server with delayed events at the unstable paths only, as Synapse.
fn unstable_server(fixture: &Fixture) {
    fixture.script(|line, _| {
        if line.contains("/versions") {
            Some(versions(json!({ "org.matrix.msc4140": true })))
        } else if line.contains("/capabilities") {
            Some(Route::ok(json!({ "capabilities": {
                "org.matrix.msc4140.delayed_events": { "max_delay_ms": 86_400_000, "max_scheduled": 100 },
            } })))
        } else if line.starts_with(UNSTABLE_SCHEDULE) {
            Some(Route::ok(json!({ "delay_id": "syd_abc" })))
        } else if line.starts_with(UNSTABLE_UPDATE) {
            match line.contains("/syd_abc/") {
                true => Some(Route::ok(json!({}))),
                false => Some(Route::with_status(
                    "404 Not Found",
                    json!({ "errcode": "M_NOT_FOUND", "error": "Delayed event not found" }),
                )),
            }
        } else if line.contains("/delayed_event") {
            Some(unrecognized())
        } else {
            None
        }
    });
}

/// A server with delayed events at the stable paths only.
fn stable_server(fixture: &Fixture) {
    fixture.script(|line, _| {
        if line.contains("/versions") {
            Some(versions(json!({ "org.matrix.msc4140.stable": true })))
        } else if line.contains("/capabilities") {
            Some(Route::ok(json!({ "capabilities": {
                "m.delayed_events": { "max_delay_ms": 60_000 },
            } })))
        } else if line.starts_with(STABLE_SCHEDULE) {
            Some(Route::ok(json!({ "delay_id": "stable" })))
        } else if line.starts_with(STABLE_UPDATE) {
            Some(Route::ok(json!({})))
        } else if line.contains("/delayed_event") {
            Some(unrecognized())
        } else {
            None
        }
    });
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_that_advertises_nothing_has_no_delayed_events() {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| line.contains("/versions").then(|| versions(json!({}))));

    let support = fixture.rtc.delayed.support().await;
    let scheduled = fixture.rtc.delayed.schedule(leave()).await;

    assert_eq!(support.ok(), Some(DelayedEventSupport::Unsupported));
    assert!(
        matches!(scheduled, Err(DelayedEventError::Unsupported)),
        "{scheduled:?}"
    );
    assert!(fixture.lines("delayed_event").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_capability_tells_the_longest_delay() {
    let fixture = Fixture::new().await;
    unstable_server(&fixture);

    let support = fixture.rtc.delayed.support().await;

    assert_eq!(
        support.ok(),
        Some(DelayedEventSupport::Supported {
            max_delay: Some(Duration::from_secs(86_400))
        })
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_delayed_event_goes_to_the_unstable_paths_first() -> TestResult {
    let fixture = Fixture::new().await;
    unstable_server(&fixture);

    let delay_id = fixture.rtc.delayed.schedule(leave()).await?;
    fixture
        .rtc
        .delayed
        .update(&delay_id, DelayedAction::Restart)
        .await?;

    assert_eq!(delay_id, "syd_abc");
    let body = fixture
        .server
        .requests
        .json_body(UNSTABLE_SCHEDULE)
        .ok_or("nothing scheduled")?;
    assert_eq!(
        body,
        json!({
            "delay_ms": 20_000,
            "content": {},
            "org.matrix.msc4354.sticky_duration_ms": 3_600_000,
        })
    );
    assert_eq!(fixture.lines(STABLE_SCHEDULE), Vec::<String>::new());
    assert_eq!(
        fixture.lines(UNSTABLE_UPDATE),
        [format!("{UNSTABLE_UPDATE}syd_abc/restart HTTP/1.1")]
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_without_the_unstable_paths_gets_the_stable_ones_from_then_on() -> TestResult {
    let fixture = Fixture::new().await;
    stable_server(&fixture);

    let delay_id = fixture.rtc.delayed.schedule(leave()).await?;
    fixture
        .rtc
        .delayed
        .update(&delay_id, DelayedAction::Cancel)
        .await?;

    assert_eq!(delay_id, "stable");
    assert_eq!(fixture.lines(UNSTABLE_SCHEDULE).len(), 1);
    assert_eq!(fixture.lines(STABLE_SCHEDULE).len(), 1);
    fixture
        .rtc
        .delayed
        .update(&delay_id, DelayedAction::Restart)
        .await?;

    assert_eq!(fixture.lines(UNSTABLE_UPDATE).len(), 1);
    assert_eq!(
        fixture.lines(STABLE_UPDATE),
        [
            format!("{STABLE_UPDATE}stable/cancel HTTP/1.1"),
            format!("{STABLE_UPDATE}stable/restart HTTP/1.1"),
        ]
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unknown_delayed_event_is_not_looked_for_at_other_paths() {
    let fixture = Fixture::new().await;
    unstable_server(&fixture);

    let updated = fixture
        .rtc
        .delayed
        .update("syd_gone", DelayedAction::Send)
        .await;

    assert!(
        matches!(updated, Err(DelayedEventError::NotFound)),
        "{updated:?}"
    );
    assert!(fixture.lines(STABLE_UPDATE).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_that_knows_neither_paths_has_no_delayed_events() {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        if line.contains("/versions") {
            Some(versions(json!({ "org.matrix.msc4140": true })))
        } else if line.contains("/capabilities") {
            Some(Route::ok(json!({ "capabilities": {} })))
        } else if line.contains("msc4140") || line.contains("delayed_event") {
            Some(Route::with_status("405 Method Not Allowed", json!({})))
        } else {
            None
        }
    });

    let scheduled = fixture.rtc.delayed.schedule(leave()).await;

    assert!(
        matches!(scheduled, Err(DelayedEventError::Unsupported)),
        "{scheduled:?}"
    );
    assert_eq!(fixture.lines("delayed_event/").len(), 2);
    assert_eq!(fixture.lines(LEGACY_DELAY).len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refusal_is_the_servers_answer_not_a_missing_feature() {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        if line.contains("/versions") {
            Some(versions(json!({ "org.matrix.msc4140": true })))
        } else if line.contains("/capabilities") {
            Some(Route::ok(json!({ "capabilities": {} })))
        } else if line.contains("delayed_event") {
            Some(Route::with_status(
                "403 Forbidden",
                json!({ "errcode": "M_FORBIDDEN", "error": "disabled" }),
            ))
        } else {
            None
        }
    });

    let scheduled = fixture.rtc.delayed.schedule(leave()).await;

    let refused = match &scheduled {
        Err(DelayedEventError::Net(error)) => error.api_kind() == Some(&ErrorKind::Forbidden),
        _ => false,
    };
    assert!(refused, "{scheduled:?}");
    assert_eq!(fixture.lines("delayed_event/").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_stable_paths_name_the_sticky_duration_by_its_stable_name() -> TestResult {
    let fixture = Fixture::new().await;
    stable_server(&fixture);

    fixture.rtc.delayed.schedule(leave()).await?;

    let body = fixture
        .server
        .requests
        .json_body(STABLE_SCHEDULE)
        .ok_or("nothing scheduled")?;
    assert_eq!(
        body,
        json!({ "delay_ms": 20_000, "content": {}, "sticky_duration_ms": 3_600_000 })
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_delayed_state_event_carries_its_state_key() -> TestResult {
    let fixture = Fixture::new().await;
    unstable_server(&fixture);

    let delay_id = fixture
        .rtc
        .delayed
        .schedule_state(call_member_leave())
        .await?;

    assert_eq!(delay_id, "syd_abc");
    let line = fixture.lines(UNSTABLE_SCHEDULE);
    assert_eq!(line.len(), 1);
    assert!(
        line[0].contains(&format!("/delayed_event/{CALL_MEMBER}/")),
        "{line:?}"
    );
    let body = fixture
        .server
        .requests
        .json_body(UNSTABLE_SCHEDULE)
        .ok_or("nothing scheduled")?;
    assert_eq!(
        body,
        json!({ "delay_ms": 20_000, "content": {}, "state_key": MEMBER_KEY })
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_delayed_state_event_falls_back_to_the_stable_paths() -> TestResult {
    let fixture = Fixture::new().await;
    stable_server(&fixture);

    let delay_id = fixture
        .rtc
        .delayed
        .schedule_state(call_member_leave())
        .await?;

    assert_eq!(delay_id, "stable");
    let body = fixture
        .server
        .requests
        .json_body(STABLE_SCHEDULE)
        .ok_or("nothing scheduled")?;
    assert_eq!(body["state_key"], json!(MEMBER_KEY));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_server_takes_the_delay_as_a_parameter_of_the_state_endpoint() -> TestResult {
    let fixture = Fixture::new().await;
    legacy_server(&fixture, json!({ "org.matrix.msc4140": true }));

    let delay_id = fixture
        .rtc
        .delayed
        .schedule_state(call_member_leave())
        .await?;
    fixture
        .rtc
        .delayed
        .update(&delay_id, DelayedAction::Send)
        .await?;

    assert_eq!(delay_id, "legacy");
    let line = fixture.lines(LEGACY_DELAY);
    assert_eq!(line.len(), 1);
    assert!(
        line[0].starts_with(&format!(
            "PUT /_matrix/client/v3/rooms/!room:localhost/state/{CALL_MEMBER}/"
        )),
        "{line:?}"
    );
    let update = fixture
        .server
        .requests
        .json_body("delayed_events/legacy ")
        .ok_or("no update")?;
    assert_eq!(update, json!({ "action": "send" }));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_delay_parameter_goes_only_to_a_server_that_advertises_it() {
    let fixture = Fixture::new().await;
    legacy_server(&fixture, json!({ "org.matrix.msc4140.stable": true }));

    let scheduled = fixture
        .rtc
        .delayed
        .schedule_state(call_member_leave())
        .await;

    assert!(
        matches!(scheduled, Err(DelayedEventError::Unsupported)),
        "{scheduled:?}"
    );
    assert!(
        fixture
            .lines("PUT /_matrix/client/v3/rooms/!room:localhost/state/")
            .is_empty()
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_server_takes_a_sticky_delayed_message_as_parameters_of_send() -> TestResult {
    let fixture = Fixture::new().await;
    legacy_server(&fixture, json!({ "org.matrix.msc4140": true }));

    fixture.rtc.delayed.schedule(leave()).await?;

    let line = fixture.lines(LEGACY_DELAY);
    assert_eq!(line.len(), 1);
    assert!(line[0].starts_with("PUT /_matrix/client/v3/rooms/!room:localhost/send/"));
    assert!(
        line[0].contains("org.matrix.msc4354.sticky_duration_ms=3600000"),
        "{line:?}"
    );
    Ok(())
}

/// A server rolled back to the unstable paths is asked there again rather
/// than taken to have no delayed events.
#[tokio::test(crate = "crate::testing::scoped")]
async fn remembered_paths_the_server_no_longer_knows_are_found_again() -> TestResult {
    let fixture = Fixture::new().await;
    stable_server(&fixture);
    let delay_id = fixture.rtc.delayed.schedule(leave()).await?;
    fixture
        .rtc
        .delayed
        .update(&delay_id, DelayedAction::Restart)
        .await?;
    assert_eq!(delay_id, "stable");

    unstable_server(&fixture);
    for _ in 0..2 {
        let delay_id = fixture.rtc.delayed.schedule(leave()).await?;
        fixture
            .rtc
            .delayed
            .update(&delay_id, DelayedAction::Restart)
            .await?;
        assert_eq!(delay_id, "syd_abc");
    }

    assert_eq!(fixture.lines(STABLE_SCHEDULE).len(), 2);
    assert_eq!(fixture.lines(UNSTABLE_SCHEDULE).len(), 3);
    assert_eq!(fixture.lines(STABLE_UPDATE).len(), 2);
    assert_eq!(fixture.lines(UNSTABLE_UPDATE).len(), 3);
    Ok(())
}
