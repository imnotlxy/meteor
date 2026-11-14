//! Sticky and delayed events against a real homeserver:
//!
//! ```text
//! METEOR_TEST_HOMESERVER=http://127.0.0.1:PORT cargo nextest run -p meteor-matrix \
//!     --run-ignored only -E 'test(/rtc::live_tests/)'
//! ```
//!
//! The homeserver needs the account `tpl1`, with `tpl1-pass` as password. On
//! a Synapse with MSC4354 and MSC4140 turned on, everything is checked; on a
//! server without them, that the client tells so. The delayed state events
//! are the leaves of the call member state events of the older call modes.

use super::testing::rtc_of;
use super::{
    DelayedAction, DelayedEvent, DelayedEventError, DelayedEventSupport, DelayedStateEvent,
    StickyError,
};
use crate::crypto::{
    Holder,
    test_server::{TestDevice, restored_net},
};
use crate::testing::scratch_dir;
use meteor_net::{AuthFlow, SessionStore};
use meteor_sync::{
    Connection, Generation, RequestInput,
    sticky::{Arrival, StickyEvent},
};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedRoomId, RoomId, TransactionId,
    api::{
        Direction, FeatureFlag,
        client::{
            message::{get_message_events, send_message_event},
            room::create_room,
            state::{get_state_event_for_key, send_state_event},
        },
    },
    events::{
        AnyMessageLikeEventContent, AnyStateEventContent, room::message::RoomMessageEventContent,
    },
    serde::Raw,
};
use serde_json::json;
use std::{env, path::Path, time::Duration};

const HOMESERVER: &str = "METEOR_TEST_HOMESERVER";
const MEMBER: &str = "org.matrix.msc4143.rtc.member";
const CALL_MEMBER: &str = "org.matrix.msc3401.call.member";

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn homeserver() -> String {
    match env::var(HOMESERVER) {
        Ok(url) => url,
        Err(_) => panic!("set {HOMESERVER} to a private homeserver"),
    }
}

async fn signed_in(name: &str, dir: &Path) -> TestDevice {
    let flow = must(AuthFlow::discover(&homeserver()).await);
    let login = must(
        flow.password_login(name, &format!("{name}-pass"), None)
            .await,
    );
    let store = SessionStore::at(dir.to_path_buf());
    // A server in a container names an address of its own in the login answer.
    must(store.save(&format!("{}/", homeserver()), login.session.clone()));
    let meta = login.session.meta();
    TestDevice::with_net(
        dir,
        restored_net(dir),
        meta.user_id.as_str(),
        meta.device_id.as_str(),
        Holder::MainApp,
    )
    .await
}

fn member(sticky_key: &str) -> Raw<AnyMessageLikeEventContent> {
    let content = json!({ "msc4354_sticky_key": sticky_key, "slot_id": "m.call#ROOM" });
    Raw::from_json(must(serde_json::value::to_raw_value(&content)))
}

async fn says(device: &TestDevice, room_id: &RoomId, body: &str) {
    let request = must(send_message_event::v3::Request::new(
        room_id.to_owned(),
        TransactionId::new(),
        &RoomMessageEventContent::text_plain(body),
    ));
    must(device.net.send(request).await);
}

/// What a new rooms connection gets of `room_id` as sticky events: those of
/// the extension, as the list's timeline has the latest event only.
async fn synced_sticky_events(device: &TestDevice, room_id: &RoomId) -> Vec<StickyEvent> {
    let user_id = device.driver.machine().user_id().to_owned();
    let mut connection = Connection::rooms(&user_id, None, Generation::default());
    let outgoing = must(connection.next_request(RequestInput {
        to_device_since: None,
        quiet_for: Duration::ZERO,
    }));
    let response = must(device.net.send(outgoing.request).await);
    let batch = must(connection.on_response(outgoing.token, response));
    let received_at = MilliSecondsSinceUnixEpoch::now();
    batch
        .rooms
        .get(room_id)
        .map(|room| {
            room.sticky_events
                .iter()
                .filter_map(|event| StickyEvent::parse(event, received_at, Arrival::StickyEvents))
                .collect()
        })
        .unwrap_or_default()
}

async fn newest_event_is_sticky(device: &TestDevice, room_id: &RoomId) -> bool {
    let mut request = get_message_events::v3::Request::new(room_id.to_owned(), Direction::Backward);
    request.limit = 1_u32.into();
    let response = must(device.net.send(request).await);
    let now = MilliSecondsSinceUnixEpoch::now();
    response
        .chunk
        .first()
        .and_then(|event| {
            StickyEvent::parse(&event.clone().cast_unchecked(), now, Arrival::Elsewhere)
        })
        .is_some_and(|event| event.event_type == MEMBER)
}

#[tokio::test(crate = "crate::testing::scoped")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn sticky_and_delayed_events_as_the_server_has_them() {
    let dir = scratch_dir("rtc-live");
    let device = signed_in("tpl1", &dir).await;
    let (rtc, _tasks) = rtc_of(&device);
    let room_id: OwnedRoomId = must(device.net.send(create_room::v3::Request::new()).await).room_id;
    let versions = must(device.net.supported_versions().await);
    let has_sticky_events = versions
        .features
        .contains(&FeatureFlag::from("org.matrix.msc4354"));

    let sent = rtc
        .sticky
        .send(&room_id, MEMBER, member("device"), Duration::from_secs(600))
        .await;
    says(&device, &room_id, "after the sticky event").await;
    let synced = synced_sticky_events(&device, &room_id).await;
    let support = must(rtc.delayed.support().await);

    if !has_sticky_events {
        assert!(matches!(sent, Err(StickyError::NotHonoured(_))), "{sent:?}");
        assert!(synced.is_empty(), "{synced:?}");
        assert_eq!(support, DelayedEventSupport::Unsupported);
        let scheduled = rtc.delayed.schedule(leave(&room_id)).await;
        assert!(
            matches!(scheduled, Err(DelayedEventError::Unsupported)),
            "{scheduled:?}"
        );
        let scheduled = rtc
            .delayed
            .schedule_state(call_leave(&room_id, &device))
            .await;
        assert!(
            matches!(scheduled, Err(DelayedEventError::Unsupported)),
            "{scheduled:?}"
        );
        return;
    }
    let sent = must(sent);
    assert_eq!(
        synced
            .iter()
            .map(|event| &event.event_id)
            .collect::<Vec<_>>(),
        [&sent]
    );
    assert_eq!(synced[0].sticky_key.as_deref(), Some("device"));
    assert!(
        matches!(support, DelayedEventSupport::Supported { .. }),
        "{support:?}"
    );

    let delay_id = must(rtc.delayed.schedule(leave(&room_id)).await);
    must(rtc.delayed.update(&delay_id, DelayedAction::Restart).await);
    must(rtc.delayed.update(&delay_id, DelayedAction::Send).await);
    assert!(newest_event_is_sticky(&device, &room_id).await);
    let again = rtc.delayed.update(&delay_id, DelayedAction::Cancel).await;
    assert!(
        matches!(again, Err(DelayedEventError::NotFound)),
        "{again:?}"
    );

    let joined = json!({ "application": "m.call", "call_id": "", "scope": "m.room" });
    put_call_member(&device, &room_id, joined.clone()).await;
    let delay_id = must(
        rtc.delayed
            .schedule_state(call_leave(&room_id, &device))
            .await,
    );
    must(rtc.delayed.update(&delay_id, DelayedAction::Send).await);
    assert_eq!(call_member(&device, &room_id).await, json!({}));

    put_call_member(&device, &room_id, joined.clone()).await;
    let delay_id = must(
        rtc.delayed
            .schedule_state(call_leave(&room_id, &device))
            .await,
    );
    must(rtc.delayed.update(&delay_id, DelayedAction::Cancel).await);
    assert_eq!(call_member(&device, &room_id).await, joined);
    let again = rtc.delayed.update(&delay_id, DelayedAction::Send).await;
    assert!(
        matches!(again, Err(DelayedEventError::NotFound)),
        "{again:?}"
    );
}

/// The state key of the older call modes: the member and its device.
fn call_member_key(device: &TestDevice) -> String {
    let machine = device.driver.machine();
    format!("_{}_{}", machine.user_id(), machine.device_id())
}

fn call_leave(room_id: &RoomId, device: &TestDevice) -> DelayedStateEvent {
    DelayedStateEvent {
        room_id: room_id.to_owned(),
        event_type: CALL_MEMBER.to_owned(),
        state_key: call_member_key(device),
        content: Raw::from_json(must(serde_json::value::to_raw_value(&json!({})))),
        delay: Duration::from_secs(60),
    }
}

async fn put_call_member(device: &TestDevice, room_id: &RoomId, content: serde_json::Value) {
    let content: Raw<AnyStateEventContent> =
        Raw::from_json(must(serde_json::value::to_raw_value(&content)));
    let request = send_state_event::v3::Request::new_raw(
        room_id.to_owned(),
        CALL_MEMBER.into(),
        call_member_key(device),
        content,
    );
    must(device.net.send(request).await);
}

async fn call_member(device: &TestDevice, room_id: &RoomId) -> serde_json::Value {
    let request = get_state_event_for_key::v3::Request::new(
        room_id.to_owned(),
        CALL_MEMBER.into(),
        call_member_key(device),
    );
    let response = must(device.net.send(request).await);
    must(serde_json::from_str(response.event_or_content.get()))
}

fn leave(room_id: &RoomId) -> DelayedEvent {
    DelayedEvent {
        room_id: room_id.to_owned(),
        event_type: MEMBER.to_owned(),
        content: member("leave"),
        delay: Duration::from_secs(60),
        sticky_duration: Some(Duration::from_secs(600)),
    }
}
