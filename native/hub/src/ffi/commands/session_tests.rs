//! The session commands through the dispatcher, on the app's event path.

use super::super::{Call, CommandResult, dispatch};
use crate::ffi::runtime::posted_events_for_tests;
use crate::ffi::test_fixture::{Fixture, two_accounts};
use meteor_dto::{AccountId, ErrorCode, HubError};
use meteor_matrix::accounts::{AccountManager, SyncPolicy};
use meteor_net::{
    RetryWatch,
    testing::{Route, scripted_server},
};
use serde_json::{Value, json};
use std::{
    path::Path,
    sync::{Arc, OnceLock},
};

async fn run(
    manager: &AccountManager,
    account: Option<&str>,
    name: &str,
    args: Value,
) -> CommandResult {
    let account = account.map(AccountId::new);
    let args = args.to_string();
    let call = Call {
        name,
        args: &args,
        payload: Vec::new(),
        manager,
        issued: manager.issue(account.as_ref()),
        retries: RetryWatch::default(),
        push_rule_turn: None,
    };
    dispatch(call).await
}

fn json_of(result: CommandResult) -> Option<Value> {
    serde_json::from_str(&result.ok()?.json?).ok()
}

fn code(result: CommandResult) -> Option<ErrorCode> {
    result.err().map(|error: HubError| error.code)
}

async fn configure(fixture: &Fixture) {
    let args = json!({"dataDir": fixture.app_dir.to_str()});
    let configured = run(&fixture.manager, None, "configure_storage", args).await;
    assert!(configured.is_ok());
}

fn chat_backgrounds_of(app_dir: &Path, account: &str) -> Value {
    let path = app_dir
        .join("accounts")
        .join(account)
        .join("chat_backgrounds");
    json!(path.to_str())
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn a_command_runs_on_the_account_it_names_or_else_the_one_in_front() {
    let fixture = two_accounts("route", SyncPolicy::AllOnline);
    configure(&fixture).await;
    fixture.until_both_run().await;
    let manager = &fixture.manager;

    let named = run(manager, Some("b"), "chat_background_dir", json!({})).await;
    let in_front = run(manager, None, "chat_background_dir", json!({})).await;

    assert_eq!(
        json_of(named),
        Some(chat_backgrounds_of(&fixture.app_dir, "b"))
    );
    assert_eq!(
        json_of(in_front),
        Some(chat_backgrounds_of(&fixture.app_dir, "a"))
    );
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn a_command_naming_an_unknown_account_fails_with_not_found() {
    let fixture = two_accounts("route-unknown", SyncPolicy::AllOnline);
    configure(&fixture).await;
    fixture.until_both_run().await;

    let result = run(
        &fixture.manager,
        Some("gone"),
        "chat_background_dir",
        json!({}),
    )
    .await;

    assert_eq!(code(result), Some(ErrorCode::NotFound));
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn an_account_command_without_an_account_fails_with_session_ended() {
    let fixture = two_accounts("no-account", SyncPolicy::ForegroundOnly);
    let result = run(&fixture.manager, None, "chat_background_dir", json!({})).await;
    assert_eq!(code(result), Some(ErrorCode::SessionEnded));
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn a_command_issued_before_a_switch_fails_instead_of_acting_on_the_next_account() {
    let fixture = two_accounts("issued-before-switch", SyncPolicy::ForegroundOnly);
    configure(&fixture).await;
    let manager = &fixture.manager;
    let issued_for_a = Call {
        name: "chat_background_dir",
        args: "",
        payload: Vec::new(),
        manager,
        issued: manager.issue(None),
        retries: RetryWatch::default(),
        push_rule_turn: None,
    };

    let switched = run(manager, None, "switch_account", json!({"accountId": "b"})).await;
    assert!(switched.is_ok());

    assert_eq!(
        code(dispatch(issued_for_a).await),
        Some(ErrorCode::SessionEnded)
    );
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn the_switcher_shows_who_is_in_front_after_a_switch() {
    let fixture = two_accounts("list", SyncPolicy::ForegroundOnly);
    configure(&fixture).await;
    let manager = &fixture.manager;

    let switched = run(manager, None, "switch_account", json!({"accountId": "b"})).await;
    assert!(switched.is_ok());

    let listed = json_of(run(manager, None, "list_accounts", json!({})).await);
    let Some(accounts) = listed.as_ref().and_then(|data| data["accounts"].as_array()) else {
        panic!("{listed:?}");
    };
    let active: Vec<(&Value, &Value)> = accounts
        .iter()
        .map(|account| (&account["id"], &account["isActive"]))
        .collect();
    assert_eq!(
        active,
        [(&json!("a"), &json!(false)), (&json!("b"), &json!(true))]
    );
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn hot_restart_answers_configure_storage_with_the_current_state() {
    let fixture = two_accounts("hot-restart", SyncPolicy::ForegroundOnly);
    configure(&fixture).await;
    let running = fixture.manager.foreground();

    configure(&fixture).await;

    assert_eq!(
        posted_events_for_tests("session_restored"),
        [(None, json!(true)), (None, json!(true))]
    );
    let sync_states: Vec<Option<String>> = posted_events_for_tests("sync_state")
        .into_iter()
        .map(|(account, _)| account)
        .collect();
    assert_eq!(sync_states, [Some("a".to_owned()), Some("a".to_owned())]);
    assert!(running.is_some_and(|account| account.is_running()));
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn settings_arrive_before_anything_is_restored_and_follow_later_changes() {
    let fixture = two_accounts("settings", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    let args = json!({
        "dataDir": fixture.app_dir.to_str(),
        "hideUnknownEvents": true,
        "sendReadReceipts": false,
    });

    let configured = run(manager, None, "configure_storage", args).await;
    assert!(configured.is_ok());
    assert!(manager.settings().hide_unknown_events());
    assert!(!manager.settings().send_read_receipts());

    let hide = json!({"hide": false});
    assert!(
        run(manager, None, "set_hide_unknown_events", hide)
            .await
            .is_ok()
    );
    let send = json!({"send": true});
    assert!(
        run(manager, None, "set_send_read_receipts", send)
            .await
            .is_ok()
    );
    assert!(!manager.settings().hide_unknown_events());
    assert!(manager.settings().send_read_receipts());
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn read_receipts_default_to_on_when_dart_does_not_say() {
    let fixture = two_accounts("settings-default", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.settings().set_send_read_receipts(false);

    configure(&fixture).await;

    assert!(manager.settings().send_read_receipts());
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn removing_a_healthy_account_is_refused() {
    let fixture = two_accounts("remove", SyncPolicy::ForegroundOnly);
    configure(&fixture).await;

    let result = run(
        &fixture.manager,
        None,
        "remove_account",
        json!({"accountId": "b"}),
    )
    .await;

    assert_eq!(code(result), Some(ErrorCode::Invalid));
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn unreadable_arguments_are_invalid() {
    let fixture = two_accounts("bad-args", SyncPolicy::ForegroundOnly);
    let result = run(&fixture.manager, None, "switch_account", json!({})).await;
    assert_eq!(code(result), Some(ErrorCode::Invalid));
}

/// A server with OAuth that says it registers users, as far as starting a
/// browser login goes.
async fn oauth_server_with_registration() -> String {
    let base: Arc<OnceLock<String>> = Arc::default();
    let own_base = base.clone();
    let (url, _) = scripted_server(move |line, _, _| {
        let base = own_base.get().map_or("", String::as_str);
        if line.contains("/_matrix/client/versions") {
            return Route::ok(json!({
                "versions": ["v1.15"],
                "unstable_features": { "org.matrix.simplified_msc3575": true },
            }));
        }
        if line.contains("auth_metadata") {
            return Route::ok(json!({
                "issuer": format!("{base}/"),
                "authorization_endpoint": format!("{base}/authorize"),
                "token_endpoint": format!("{base}/oauth2/token"),
                "revocation_endpoint": format!("{base}/oauth2/revoke"),
                "registration_endpoint": format!("{base}/oauth2/registration"),
                "response_types_supported": ["code"],
                "response_modes_supported": ["query", "fragment"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["S256"],
                "prompt_values_supported": ["create"],
            }));
        }
        if line.contains("/oauth2/registration") {
            return Route::with_status("201 Created", json!({ "client_id": "meteor" }));
        }
        Route::with_status(
            "404 Not Found",
            json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }),
        )
    })
    .await;
    let _ = base.set(url.clone());
    url
}

fn prompts_in(login: Option<Value>) -> Vec<String> {
    let Some(auth_url) = login.as_ref().and_then(|login| login["authUrl"].as_str()) else {
        panic!("no login URL in {login:?}");
    };
    let Ok(auth_url) = url::Url::parse(auth_url) else {
        panic!("{auth_url} is no URL");
    };
    auth_url
        .query_pairs()
        .filter(|(name, _)| name == "prompt")
        .map(|(_, value)| value.into_owned())
        .collect()
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn the_login_page_learns_of_registration_and_starts_it_only_when_asked() {
    let fixture = two_accounts("register", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    let homeserver = oauth_server_with_registration().await;
    let page = json!({
        "finishingTitle": "", "successTitle": "", "successMessage": "",
        "failureTitle": "", "failureMessage": "",
    });
    let server = json!({"serverNameOrUrl": homeserver});
    let sign_in = json!({"serverNameOrUrl": homeserver, "callbackPage": page});
    let create = json!({
        "serverNameOrUrl": homeserver, "callbackPage": page, "createAccount": true,
    });

    let probed = json_of(run(manager, None, "probe_login_types", server).await);
    let signing_in = json_of(run(manager, None, "oauth_login", sign_in).await);
    let creating = json_of(run(manager, None, "oauth_login", create).await);

    assert_eq!(
        probed.map(|probed| probed["supportsRegistration"].clone()),
        Some(json!(true))
    );
    assert_eq!(prompts_in(signing_in), Vec::<String>::new());
    assert_eq!(prompts_in(creating), ["create"]);
}
