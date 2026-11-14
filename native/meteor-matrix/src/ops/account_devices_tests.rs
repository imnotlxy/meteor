use super::super::account_testing::{answer, requests, server_error, session, signed_in};
use super::*;
use crate::runtime::testing::App;
use meteor_dto::ErrorCode;
use meteor_net::{StoredAuthSession, testing::Route};
use serde_json::{Value, json};

fn challenge(extra: Value) -> Route {
    let mut body = json!({
        "flows": [{ "stages": ["m.login.password"] }],
        "params": {},
        "session": "uiaa-session",
    });
    if let (Some(body), Some(extra)) = (body.as_object_mut(), extra.as_object()) {
        body.extend(extra.clone());
    }
    Route::with_status("401 Unauthorized", body)
}

/// Signs out another device with a password, the homeserver answering the
/// attempt that carries it with `then`.
async fn delete_with_password(
    test: &str,
    then: Route,
) -> (App, Result<DeleteDeviceOutcome, HubError>) {
    let (app, account) = signed_in(test).await;
    answer(&app, "/delete_devices", challenge(json!({})));
    answer(&app, "/delete_devices", then);
    let outcome = delete_device(&account, "OTHER", Some("password".to_owned())).await;
    (app, outcome)
}

fn code(result: Result<DeleteDeviceOutcome, HubError>) -> ErrorCode {
    match result {
        Err(error) => error.code,
        Ok(outcome) => panic!("the device was signed out: {outcome:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_wrong_password_is_reported_as_such() {
    let wrong = challenge(json!({ "errcode": "M_FORBIDDEN", "error": "Invalid password" }));
    let (_app, outcome) = delete_with_password("devices_wrong_password", wrong).await;
    assert_eq!(code(outcome), ErrorCode::IncorrectPassword);
}

/// Used to be reported like any rejected request, which the UI showed as
/// nothing at all.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_stage_after_the_password_is_not_a_wrong_password() {
    let next_stage = challenge(json!({
        "flows": [{ "stages": ["m.login.password", "m.login.email.identity"] }],
        "completed": ["m.login.password"],
    }));
    let (_app, outcome) = delete_with_password("devices_later_stage", next_stage).await;
    assert_eq!(code(outcome), ErrorCode::Unsupported);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_accepted_password_signs_the_device_out() {
    let (app, outcome) = delete_with_password("devices_accepted", Route::ok(json!({}))).await;
    assert!(
        matches!(outcome, Ok(DeleteDeviceOutcome::Deleted)),
        "{outcome:?}"
    );
    let attempts = requests(&app, "/delete_devices");
    assert_eq!(attempts[1]["devices"], json!(["OTHER"]));
    assert_eq!(attempts[1]["auth"]["session"], "uiaa-session");
    assert_eq!(attempts[1]["auth"]["type"], "m.login.password");
    assert_eq!(attempts[1]["auth"]["password"], "password");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn without_a_password_the_ui_is_asked_for_one() {
    let (app, account) = signed_in("devices_asks_password").await;
    answer(&app, "/delete_devices", challenge(json!({})));

    let outcome = delete_device(&account, "OTHER", None).await;

    assert!(
        matches!(outcome, Ok(DeleteDeviceOutcome::PasswordRequired)),
        "{outcome:?}"
    );
    assert_eq!(requests(&app, "/delete_devices").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_without_password_stages_sends_the_user_to_its_page() {
    let (app, account) = signed_in("devices_no_password_stage").await;
    let flows = json!({ "flows": [{ "stages": ["m.login.sso"] }] });
    answer(&app, "/delete_devices", challenge(flows));

    let outcome = delete_device(&account, "OTHER", Some("password".to_owned())).await;

    assert!(
        matches!(
            outcome,
            Ok(DeleteDeviceOutcome::AccountManagementRequired { .. })
        ),
        "{outcome:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_oauth_account_never_asks_the_server_to_delete() {
    let (app, account) = signed_in("devices_oauth").await;
    let store = account.dir().session_store();
    let Some(mut stored) = store.read() else {
        panic!("no session is stored");
    };
    stored.session = StoredAuthSession::OAuth {
        client_id: "client".to_owned(),
        user_session: stored.session.user_session().clone(),
    };
    if let Err(error) = store.write(&stored) {
        panic!("{error}");
    }

    let outcome = delete_device(&account, "OTHER", None).await;

    assert!(
        matches!(
            outcome,
            Ok(DeleteDeviceOutcome::AccountManagementRequired { .. })
        ),
        "{outcome:?}"
    );
    assert!(requests(&app, "/delete_devices").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn devices_list_with_the_own_one_marked() -> Result<(), HubError> {
    let (app, account) = signed_in("devices_list").await;
    let own = session(&account)
        .net
        .meta()
        .map(|meta| meta.device_id.to_string());
    let devices = json!({ "devices": [
        { "device_id": own, "display_name": "Laptop", "last_seen_ip": "1.2.3.4", "last_seen_ts": 5 },
        { "device_id": "OTHER" },
    ]});
    answer(&app, "/devices", Route::ok(devices));

    let listed = list_devices(&account).await?;

    assert_eq!(listed.len(), 2);
    assert!(listed[0].is_current_device);
    assert_eq!(listed[0].display_name.as_deref(), Some("Laptop"));
    assert_eq!(listed[0].last_seen_ip.as_deref(), Some("1.2.3.4"));
    assert_eq!(listed[0].last_seen_ts, Some(5));
    assert!(!listed[1].is_current_device);
    assert!(!listed[1].has_encryption_keys);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_list_that_fails_is_a_failure_not_an_empty_list() {
    let (app, account) = signed_in("devices_list_fails").await;
    answer(&app, "/devices", server_error());

    assert!(list_devices(&account).await.is_err());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_name_goes_out_trimmed() -> Result<(), HubError> {
    let (app, account) = signed_in("devices_rename").await;
    answer(&app, "/devices/OTHER", Route::ok(json!({})));

    rename_device(&account, "OTHER", "  Phone ").await?;

    assert_eq!(
        requests(&app, "/devices/OTHER"),
        [json!({ "display_name": "Phone" })]
    );
    Ok(())
}
