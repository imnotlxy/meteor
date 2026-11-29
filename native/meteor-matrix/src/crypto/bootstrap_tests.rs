use super::{
    CryptoError, OwnVerification,
    test_server::{ALICE, TestDevice, TestServer},
};
use meteor_net::{NetError, testing::Route};
use ruma::{api::client::uiaa::AuthData, user_id};
use serde_json::json;

async fn bootstrapped(device: &TestDevice, auth: Option<AuthData>) -> Result<(), CryptoError> {
    device
        .driver
        .bootstrap_cross_signing_if_needed(&device.net, &device.outgoing, auth)
        .await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_without_an_identity_gets_one_and_its_device_is_signed() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let uploaded = alice.driver.upload_device_keys(&alice.net).await;
    assert!(uploaded.is_ok(), "{uploaded:?}");

    let result = bootstrapped(&alice, None).await;

    assert!(result.is_ok(), "{result:?}");
    assert!(server.state().has_signing_keys(ALICE));
    assert!(
        alice
            .driver
            .machine()
            .cross_signing_status()
            .await
            .is_complete()
    );
    assert_eq!(
        *alice.driver.own_verification().borrow(),
        OwnVerification::Verified
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_existing_identity_is_left_alone() {
    let server = TestServer::start().await;
    let first = TestDevice::new(&server, ALICE, "FIRST").await;
    let uploaded = first.driver.upload_device_keys(&first.net).await;
    assert!(uploaded.is_ok(), "{uploaded:?}");
    let created = bootstrapped(&first, None).await;
    assert!(created.is_ok(), "{created:?}");
    assert_eq!(server.requests.count("/keys/device_signing/upload"), 1);

    let second = TestDevice::new(&server, ALICE, "SECOND").await;
    let uploaded = second.driver.upload_device_keys(&second.net).await;
    assert!(uploaded.is_ok(), "{uploaded:?}");
    let result = bootstrapped(&second, None).await;

    assert!(result.is_ok(), "{result:?}");
    assert_eq!(server.requests.count("/keys/device_signing/upload"), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_asking_for_auth_is_told_apart_and_the_keys_survive_for_the_retry() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    server.state().requires_auth_for_signing_keys = true;
    let uploaded = alice.driver.upload_device_keys(&alice.net).await;
    assert!(uploaded.is_ok(), "{uploaded:?}");

    let refused = bootstrapped(&alice, None).await;
    assert!(
        matches!(refused, Err(CryptoError::Net(NetError::Uiaa(_)))),
        "{refused:?}"
    );
    let first_key = server
        .requests
        .json_body("/keys/device_signing/upload")
        .map(|upload| upload["master_key"].clone());

    let password = ruma::api::client::uiaa::Password::new(
        ruma::api::client::uiaa::UserIdentifier::Matrix(
            ruma::api::client::uiaa::MatrixUserIdentifier::new("alice".to_owned()),
        ),
        "secret".to_owned(),
    );
    let accepted = bootstrapped(&alice, Some(AuthData::Password(password))).await;

    assert!(accepted.is_ok(), "{accepted:?}");
    assert!(server.state().has_signing_keys(ALICE));
    assert_eq!(
        first_key,
        server
            .requests
            .json_body("/keys/device_signing/upload")
            .map(|upload| upload["master_key"].clone())
    );
}

const SIGNING_KEYS: &str = "/keys/device_signing/upload";
const SIGNATURES: &str = "/keys/signatures/upload";

async fn with_keys_up(server: &TestServer, device: &str) -> TestDevice {
    let device = TestDevice::new(server, ALICE, device).await;
    let uploaded = device.driver.upload_device_keys(&device.net).await;
    assert!(uploaded.is_ok(), "{uploaded:?}");
    device
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_signature_upload_is_finished_by_the_next_try() {
    let server = TestServer::start().await;
    let alice = with_keys_up(&server, "ALICE").await;
    server.state().failures = vec![(
        SIGNATURES,
        Route::with_status(
            "400 Bad Request",
            json!({ "errcode": "M_INVALID_SIGNATURE", "error": "no" }),
        ),
    )];

    let refused = bootstrapped(&alice, None).await;

    assert!(
        matches!(refused, Err(CryptoError::Net(NetError::Api(_)))),
        "{refused:?}"
    );
    assert!(server.state().has_signing_keys(ALICE));
    assert!(!server.state().is_cross_signed(ALICE, "ALICE"));

    let finished = bootstrapped(&alice, None).await;

    assert!(finished.is_ok(), "{finished:?}");
    assert!(server.state().is_cross_signed(ALICE, "ALICE"));
    assert_eq!(server.requests.count(SIGNING_KEYS), 1);
    assert_eq!(
        *alice.driver.own_verification().borrow(),
        OwnVerification::Verified
    );
}

/// Asking for the own keys afterwards only learns earlier what sync tells
/// anyway, so its failure leaves a bootstrap whose uploads went through a
/// success, and the device to sync.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_look_at_the_own_signature_leaves_the_bootstrap_done() {
    let server = TestServer::start().await;
    let alice = with_keys_up(&server, "ALICE").await;
    let mut signed = false;
    server.state().rooms_api = Some(Box::new(move |line, _| {
        if line.contains(SIGNATURES) {
            signed = true;
        }
        (signed && line.contains("/keys/query")).then(|| {
            Route::with_status(
                "400 Bad Request",
                json!({ "errcode": "M_UNKNOWN", "error": "no" }),
            )
        })
    }));

    let result = bootstrapped(&alice, None).await;

    assert!(result.is_ok(), "{result:?}");
    assert!(server.state().is_cross_signed(ALICE, "ALICE"));
    assert_eq!(
        *alice.driver.own_verification().borrow(),
        OwnVerification::Unverified
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn failures_in_a_successful_answer_count_as_not_signed() {
    let server = TestServer::start().await;
    let alice = with_keys_up(&server, "ALICE").await;
    server.state().failures = vec![(
        SIGNATURES,
        Route::ok(json!({ "failures": { ALICE: { "ALICE": {
            "errcode": "M_INVALID_SIGNATURE",
            "error": "no",
        }}}})),
    )];

    let refused = bootstrapped(&alice, None).await;

    assert!(
        matches!(refused, Err(CryptoError::SignaturesRefused(_))),
        "{refused:?}"
    );

    let finished = bootstrapped(&alice, None).await;

    assert!(finished.is_ok(), "{finished:?}");
    assert!(server.state().is_cross_signed(ALICE, "ALICE"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_signed_device_has_nothing_left_to_finish() {
    let server = TestServer::start().await;
    let alice = with_keys_up(&server, "ALICE").await;
    let first = bootstrapped(&alice, None).await;
    assert!(first.is_ok(), "{first:?}");
    let own_keys_known = alice.outgoing.send_pending().await;
    assert!(own_keys_known.is_ok(), "{own_keys_known:?}");
    let announced = alice.driver.upload_device_keys(&alice.net).await;
    assert!(announced.is_ok(), "{announced:?}");
    let (id, request) = alice
        .driver
        .machine()
        .query_keys_for_users([user_id!("@alice:localhost")]);
    let queried =
        super::outgoing::query_keys(&alice.driver, &alice.net, &id, request.device_keys, None)
            .await;
    assert!(queried.is_ok(), "{queried:?}");

    let again = bootstrapped(&alice, None).await;

    assert!(again.is_ok(), "{again:?}");
    assert_eq!(server.requests.count(SIGNATURES), 1);
}

/// This device has no private keys of the identity on the server. Signing it
/// is for verification to do.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_of_another_device_is_neither_replaced_nor_signed_with() {
    let server = TestServer::start().await;
    let first = with_keys_up(&server, "FIRST").await;
    let done = bootstrapped(&first, None).await;
    assert!(done.is_ok(), "{done:?}");
    let second = with_keys_up(&server, "SECOND").await;

    let result = bootstrapped(&second, None).await;

    assert!(result.is_ok(), "{result:?}");
    assert_eq!(server.requests.count(SIGNING_KEYS), 1);
    assert_eq!(server.requests.count(SIGNATURES), 1);
    assert!(!server.state().is_cross_signed(ALICE, "SECOND"));
    assert!(
        !second
            .driver
            .machine()
            .cross_signing_status()
            .await
            .has_master
    );
}

/// Both made an identity and the other device got there first. The machine
/// drops the private keys of the one that lost once it sees the winner.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_that_lost_the_race_stays_off_the_server() {
    let server = TestServer::start().await;
    let loser = with_keys_up(&server, "LOSER").await;
    server.state().failures = vec![(
        SIGNING_KEYS,
        Route::with_status(
            "400 Bad Request",
            json!({ "errcode": "M_UNKNOWN", "error": "no" }),
        ),
    )];
    let failed = bootstrapped(&loser, None).await;
    assert!(failed.is_err(), "{failed:?}");
    let winner = with_keys_up(&server, "WINNER").await;
    let won = bootstrapped(&winner, None).await;
    assert!(won.is_ok(), "{won:?}");
    let keys_up = server.requests.count(SIGNING_KEYS);

    let result = bootstrapped(&loser, None).await;

    assert!(result.is_ok(), "{result:?}");
    assert_eq!(server.requests.count(SIGNING_KEYS), keys_up);
    assert_eq!(server.requests.count(SIGNATURES), 1);
    assert!(!server.state().is_cross_signed(ALICE, "LOSER"));
}

/// With a self-signing key it can't accept, the machine keeps its own private
/// keys, so nothing but comparing the master keys stops it from signing for an
/// identity it isn't part of.
#[tokio::test(crate = "crate::testing::scoped")]
async fn private_keys_that_do_not_match_the_server_sign_nothing() {
    let server = TestServer::start().await;
    let loser = with_keys_up(&server, "LOSER").await;
    server.state().failures = vec![(
        SIGNING_KEYS,
        Route::with_status(
            "400 Bad Request",
            json!({ "errcode": "M_UNKNOWN", "error": "no" }),
        ),
    )];
    let failed = bootstrapped(&loser, None).await;
    assert!(failed.is_err(), "{failed:?}");
    let winner = with_keys_up(&server, "WINNER").await;
    let won = bootstrapped(&winner, None).await;
    assert!(won.is_ok(), "{won:?}");
    server.state().break_self_signing_key(ALICE);
    let keys_up = server.requests.count(SIGNING_KEYS);

    let result = bootstrapped(&loser, None).await;

    assert!(result.is_ok(), "{result:?}");
    assert!(
        loser
            .driver
            .machine()
            .cross_signing_status()
            .await
            .has_master
    );
    assert_eq!(server.requests.count(SIGNING_KEYS), keys_up);
    assert_eq!(server.requests.count(SIGNATURES), 1);
}
