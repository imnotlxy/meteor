//! The device authorization grant against a server whose answer to the code
//! a test decides.

use super::{DeviceGrant, is_supported};
use crate::{
    error::{NetError, OAuthError},
    session::StoredAuthSession,
    testing::{FakeDeviceGrant, USER_CODE, headed_server},
    transport::Net,
};
use meteor_dto::ErrorCode;
use serde_json::json;
use std::time::Duration;
use tokio::time::Instant;
use url::Url;

async fn net_of(server: &FakeDeviceGrant) -> Net {
    let server = server.clone();
    let (homeserver, _) = headed_server(move |asked| {
        server
            .answer(asked)
            .unwrap_or_else(|| crate::testing::Route::ok(json!({ "versions": ["v1.15"] })))
    })
    .await;
    let url = Url::parse(&homeserver).unwrap_or_else(|error| panic!("{error}"));
    Net::anonymous(url).unwrap_or_else(|error| panic!("{error}"))
}

async fn requested(net: &Net) -> DeviceGrant {
    match DeviceGrant::request(net).await {
        Ok(grant) => grant,
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test]
async fn an_approved_code_signs_the_device_in() {
    let server = FakeDeviceGrant::of("@me:localhost");
    let net = net_of(&server).await;
    let grant = requested(&net).await;
    let device_id = grant.device_id().to_owned();
    assert_eq!(grant.user_code(), USER_CODE);
    assert!(grant.verification_uri().ends_with("/link"));
    assert_eq!(grant.verification_uri_complete(), None);
    assert_eq!(server.device_id().as_deref(), Some(device_id.as_str()));

    let waiting = tokio::spawn({
        let net = net.clone();
        async move { grant.wait(&net).await }
    });
    server.until_asked().await;
    server.approve();

    let login = match waiting.await {
        Ok(Ok(login)) => login,
        other => panic!("{:?}", other.map(|login| login.map(|_| ()))),
    };
    let StoredAuthSession::OAuth { user_session, .. } = &login.login().session else {
        panic!("not an OAuth session");
    };
    assert_eq!(user_session.meta.user_id, "@me:localhost");
    assert_eq!(user_session.meta.device_id, device_id);
    assert_eq!(
        user_session.tokens.refresh_token.as_deref(),
        Some("device-grant-refresh")
    );
    login.taken_up();
    assert!(!server.revoked());
}

#[tokio::test]
async fn the_client_registers_for_device_codes_without_a_redirect() {
    let server = FakeDeviceGrant::of("@me:localhost").completing_uri();
    let net = net_of(&server).await;

    let grant = requested(&net).await;

    let registrations = server.registrations();
    assert_eq!(registrations.len(), 1);
    assert_eq!(
        registrations[0]["grant_types"],
        json!([
            "urn:ietf:params:oauth:grant-type:device_code",
            "refresh_token"
        ])
    );
    assert_eq!(registrations[0].get("redirect_uris"), None);
    assert!(
        grant
            .verification_uri_complete()
            .is_some_and(|uri| uri.ends_with(&format!("/link?code={USER_CODE}")))
    );
}

async fn ended_by(decide: impl FnOnce(&FakeDeviceGrant)) -> NetError {
    let server = FakeDeviceGrant::of("@me:localhost");
    let net = net_of(&server).await;
    let grant = requested(&net).await;
    let waiting = tokio::spawn({
        let net = net.clone();
        async move { grant.wait(&net).await }
    });
    server.until_asked().await;
    decide(&server);
    match waiting.await {
        Ok(Err(error)) => error,
        _ => panic!("the device was signed in"),
    }
}

#[tokio::test]
async fn a_refused_code_is_a_cancelled_login() {
    let error = ended_by(FakeDeviceGrant::deny).await;

    assert!(
        matches!(error, NetError::OAuth(OAuthError::Cancelled)),
        "{error:?}"
    );
}

#[tokio::test]
async fn a_code_nobody_answered_in_time_has_expired() {
    let error = ended_by(FakeDeviceGrant::expire).await;

    assert!(
        matches!(error, NetError::OAuth(OAuthError::DeviceCodeExpired)),
        "{error:?}"
    );
    assert_eq!(error.code(), ErrorCode::Timeout);
}

#[tokio::test]
async fn a_code_lasts_from_when_the_server_handed_it_out() {
    let server = FakeDeviceGrant::of("@me:localhost").with_codes_lasting(90);
    let net = net_of(&server).await;
    let before = Instant::now();

    let grant = requested(&net).await;

    let lasts = Duration::from_secs(90);
    assert!(grant.expires() >= before + lasts);
    assert!(grant.expires() <= Instant::now() + lasts);
}

#[tokio::test]
async fn a_code_whose_time_went_by_before_anyone_asked_for_the_tokens_has_expired() {
    let server = FakeDeviceGrant::of("@me:localhost").with_codes_lasting(1);
    let net = net_of(&server).await;
    let grant = requested(&net).await;
    tokio::time::sleep_until(grant.expires()).await;

    let ended = grant.wait(&net).await;

    assert!(
        matches!(ended, Err(NetError::OAuth(OAuthError::DeviceCodeExpired))),
        "{:?}",
        ended.map(|_| ())
    );
    assert_eq!(server.asked_for_tokens(), 0);
}

#[tokio::test]
async fn a_code_has_expired_in_time_when_the_server_stopped_answering() {
    let server = FakeDeviceGrant::of("@me:localhost").with_codes_lasting(1);
    let net = net_of(&server).await;
    let grant = requested(&net).await;
    let expires = grant.expires();

    let ended = grant.wait(&net).await;

    assert!(
        matches!(ended, Err(NetError::OAuth(OAuthError::DeviceCodeExpired))),
        "{:?}",
        ended.map(|_| ())
    );
    assert_eq!(server.asked_for_tokens(), 1);
    assert!(Instant::now() >= expires);
}

#[tokio::test]
async fn a_server_without_device_codes_is_told_apart_before_asking() {
    let with = FakeDeviceGrant::of("@me:localhost");
    let without = FakeDeviceGrant::of("@me:localhost").without_device_codes();

    assert!(matches!(is_supported(&net_of(&with).await).await, Ok(true)));
    let net = net_of(&without).await;
    assert!(matches!(is_supported(&net).await, Ok(false)));
    let refused = DeviceGrant::request(&net).await;
    assert!(
        matches!(refused, Err(NetError::OAuth(OAuthError::NotSupported))),
        "{refused:?}"
    );
    assert!(without.registrations().is_empty());
}
