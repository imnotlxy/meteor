//! Tokens LiveKit takes, from the throwaway call environment of `tool/rtc`
//! (see `docs/calls.md`), in each of its setups:
//!
//! ```text
//! just rtc up && eval "$(just rtc env)"
//! cargo nextest run -p meteor-matrix --run-ignored only -E 'test(/rtc::livekit_live_tests/)'
//! ```
//!
//! `matrix_2_0` and `compatibility` share the homeserver with MatrixRTC and
//! tell apart only by their memberships, so both are the `rtc` homeserver
//! here, with the slot of each. `legacy` is the homeserver without it, whose
//! `.well-known` names the JWT service. LiveKit checks each token at the
//! endpoint its SDKs ask when a connection is refused.

use super::testing::rtc_of;
use super::{
    DelayedEvent, DelayedEventError, DelayedLeave, DelayedStateEvent, LEGACY_SLOT_ID,
    LiveKitAccess, LiveKitClaims, LiveKitToken, SfuRole, TokenRequest, legacy_livekit_identity,
    livekit_identity, livekit_room_name,
};
use crate::crypto::{
    Holder,
    test_server::{TestDevice, restored_net},
};
use crate::testing::scratch_dir;
use meteor_net::{AuthFlow, SessionStore};
use ruma::{OwnedRoomId, RoomId, api::client::room::create_room, serde::Raw};
use serde_json::json;
use std::{env, path::Path, time::Duration};

const MEMBER: &str = "org.matrix.msc4143.rtc.member";
const CALL_MEMBER: &str = "org.matrix.msc3401.call.member";
/// The slot of `matrix_2_0` as Element Call names it.
const SLOT: &str = "m.call#ROOM";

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

/// A new user of `homeserver`, signed in as Meteor signs in.
async fn registered(homeserver: &str, dir: &Path) -> TestDevice {
    let name = format!("meteor{}", ruma::TransactionId::new()).to_lowercase();
    let password = format!("{name}-password");
    let response = must(
        reqwest::Client::new()
            .post(format!("{homeserver}/_matrix/client/v3/register"))
            .header("content-type", "application/json")
            .body(
                json!({ "username": name, "password": password, "auth": { "type": "m.login.dummy" } })
                    .to_string(),
            )
            .send()
            .await,
    );
    assert!(
        response.status().is_success(),
        "{:?}",
        response.text().await
    );
    let flow = must(AuthFlow::discover(homeserver).await);
    let login = must(flow.password_login(&name, &password, None).await);
    let store = SessionStore::at(dir.to_path_buf());
    must(store.save(&format!("{homeserver}/"), login.session.clone()));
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

async fn room_of(device: &TestDevice) -> OwnedRoomId {
    must(device.net.send(create_room::v3::Request::new()).await).room_id
}

/// Whether the SFU takes `token`, as LiveKit's SDKs ask it after a refusal.
async fn livekit_takes(token: &LiveKitToken) -> bool {
    let http = token
        .url
        .replacen("ws://", "http://", 1)
        .replacen("wss://", "https://", 1);
    let response = must(
        reqwest::Client::new()
            // A JWT is all URL-safe characters and dots.
            .get(format!(
                "{}/rtc/validate?access_token={}",
                http.trim_end_matches('/'),
                token.jwt
            ))
            .send()
            .await,
    );
    response.status().is_success()
}

fn user_of(device: &TestDevice) -> (String, String) {
    let machine = device.driver.machine();
    (
        machine.user_id().to_string(),
        machine.device_id().to_string(),
    )
}

fn content<T>(value: serde_json::Value) -> Raw<T> {
    Raw::from_json(must(serde_json::value::to_raw_value(&value)))
}

/// `matrix_2_0` and `compatibility`: tokens from the homeserver, and the
/// delayed leave of each kind of membership handed to it.
#[tokio::test(crate = "crate::testing::scoped")]
#[ignore = "needs the call environment of tool/rtc"]
async fn tokens_and_delegation_from_the_homeserver_with_matrix_rtc() {
    let dir = scratch_dir("livekit-live");
    let device = registered(&var("RTC_HOMESERVER"), &dir).await;
    let (rtc, _tasks) = rtc_of(&device);
    let room_id = room_of(&device).await;
    let (user_id, device_id) = user_of(&device);

    let transport = match must(rtc.livekit.discover().await) {
        Some(transport) => transport,
        None => panic!("no transport"),
    };
    assert_eq!(
        transport.access,
        LiveKitAccess::Homeserver {
            url: var("LIVEKIT_URL")
        }
    );
    assert_eq!(transport.json["type"], json!("livekit"));

    for (slot_id, member_id) in [
        (SLOT, "matrix-2-0-member"),
        (LEGACY_SLOT_ID, device_id.as_str()),
    ] {
        for role in [SfuRole::Publisher, SfuRole::Subscriber] {
            let token = must(
                rtc.livekit
                    .token(TokenRequest {
                        transport: &transport,
                        room_id: &room_id,
                        slot_id,
                        member_id,
                        server_name: None,
                        role,
                    })
                    .await,
            );
            assert_eq!(
                token.claims,
                LiveKitClaims {
                    identity: livekit_identity(&user_id, member_id),
                    room: livekit_room_name(room_id.as_str(), slot_id),
                }
            );
            assert!(livekit_takes(&token).await, "{slot_id} {role:?}");
        }
    }

    let delay = Duration::from_secs(3600);
    let sticky_leave = DelayedEvent {
        room_id: room_id.clone(),
        event_type: MEMBER.to_owned(),
        content: content(json!({ "msc4354_sticky_key": "matrix-2-0-member", "slot_id": SLOT })),
        delay,
        sticky_duration: Some(delay),
    };
    let delay_id = must(rtc.delayed.schedule(sticky_leave).await);
    must(
        rtc.livekit
            .delegate_delayed_leave(leave(
                &transport,
                &room_id,
                SLOT,
                "matrix-2-0-member",
                &delay_id,
                delay,
            ))
            .await,
    );

    let state_leave = DelayedStateEvent {
        room_id: room_id.clone(),
        event_type: CALL_MEMBER.to_owned(),
        state_key: format!("_{user_id}_{device_id}"),
        content: content(json!({})),
        delay,
    };
    let delay_id = must(rtc.delayed.schedule_state(state_leave).await);
    must(
        rtc.livekit
            .delegate_delayed_leave(leave(
                &transport,
                &room_id,
                LEGACY_SLOT_ID,
                &device_id,
                &delay_id,
                delay,
            ))
            .await,
    );
}

fn leave<'a>(
    transport: &'a super::LiveKitTransport,
    room_id: &'a RoomId,
    slot_id: &'a str,
    member_id: &'a str,
    delay_id: &'a str,
    delay: Duration,
) -> DelayedLeave<'a> {
    DelayedLeave {
        transport,
        room_id,
        slot_id,
        member_id,
        delay_id,
        delay,
    }
}

/// `legacy`: the JWT service of `.well-known`, for OpenID tokens checked over
/// federation. The homeserver has no delayed events, so there is no leave to
/// hand over.
#[tokio::test(crate = "crate::testing::scoped")]
#[ignore = "needs the call environment of tool/rtc"]
async fn tokens_from_the_jwt_service_of_a_homeserver_without_matrix_rtc() {
    let dir = scratch_dir("livekit-live-legacy");
    let device = registered(&var("LEGACY_HOMESERVER"), &dir).await;
    let (rtc, _tasks) = rtc_of(&device);
    let room_id = room_of(&device).await;
    let (user_id, device_id) = user_of(&device);

    let transport = match must(rtc.livekit.discover().await) {
        Some(transport) => transport,
        None => panic!("no transport"),
    };
    assert_eq!(
        transport.access,
        LiveKitAccess::JwtService {
            service_url: var("LK_JWT_URL")
        }
    );

    let request = |role| TokenRequest {
        transport: &transport,
        room_id: &room_id,
        slot_id: LEGACY_SLOT_ID,
        member_id: "legacy-member",
        server_name: None,
        role,
    };
    let publisher = must(rtc.livekit.token(request(SfuRole::Publisher)).await);
    assert_eq!(publisher.url, var("LIVEKIT_URL"));
    assert_eq!(
        publisher.claims,
        LiveKitClaims {
            identity: legacy_livekit_identity(&user_id, &device_id),
            room: livekit_room_name(room_id.as_str(), LEGACY_SLOT_ID),
        }
    );
    assert!(livekit_takes(&publisher).await);

    // The service hashes an identity of its own for subscribers, which no
    // client maps to a member, as only publishers need to be.
    let subscriber = must(rtc.livekit.token(request(SfuRole::Subscriber)).await);
    assert_eq!(subscriber.claims.room, publisher.claims.room);
    assert_ne!(subscriber.claims.identity, publisher.claims.identity);
    assert!(livekit_takes(&subscriber).await);

    let scheduled = rtc
        .delayed
        .schedule_state(DelayedStateEvent {
            room_id: room_id.clone(),
            event_type: CALL_MEMBER.to_owned(),
            state_key: format!("_{user_id}_{device_id}"),
            content: content(json!({})),
            delay: Duration::from_secs(3600),
        })
        .await;
    assert!(
        matches!(scheduled, Err(DelayedEventError::Unsupported)),
        "{scheduled:?}"
    );
}
