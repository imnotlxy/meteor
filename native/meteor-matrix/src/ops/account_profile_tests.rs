use super::super::account_testing::{answer, requests, server_error, signed_in};
use super::*;
use crate::runtime::testing::App;
use meteor_net::testing::Route;
use serde_json::{Value, json};

fn make_oauth(account: &Account) {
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
}

/// What a homeserver delegating to an authorization server at `base` says,
/// with `account_page` as its account management page, if any.
fn auth_metadata(base: &str, account_page: Option<&str>) -> Route {
    let mut metadata = json!({
        "issuer": format!("{base}/"),
        "authorization_endpoint": format!("{base}/authorize"),
        "token_endpoint": format!("{base}/oauth2/token"),
        "revocation_endpoint": format!("{base}/oauth2/revoke"),
        "registration_endpoint": format!("{base}/oauth2/registration"),
        "response_types_supported": ["code"],
        "response_modes_supported": ["query", "fragment"],
        "grant_types_supported": ["authorization_code", "refresh_token"],
        "code_challenge_methods_supported": ["S256"],
    });
    if let Some(page) = account_page {
        metadata["account_management_uri"] = json!(page);
    }
    Route::ok(metadata)
}

const AUTH: &str = "https://auth.localhost";

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_password_account_manages_itself_in_the_app() -> Result<(), HubError> {
    let (_app, account) = signed_in("profile_password_account").await;

    let expected = AccountManagementData {
        is_external: false,
        url: None,
    };
    assert_eq!(account_management(&account).await?, expected);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_oauth_account_is_managed_on_the_page_its_server_names() -> Result<(), HubError> {
    let (app, account) = signed_in("profile_oauth_page").await;
    make_oauth(&account);
    answer(
        &app,
        "auth_metadata",
        auth_metadata(AUTH, Some("https://auth.localhost/account")),
    );

    let expected = AccountManagementData {
        is_external: true,
        url: Some("https://auth.localhost/account".to_owned()),
    };
    assert_eq!(account_management(&account).await?, expected);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_oauth_account_without_a_page_has_nowhere_to_go() -> Result<(), HubError> {
    let (app, account) = signed_in("profile_oauth_no_page").await;
    make_oauth(&account);
    answer(&app, "auth_metadata", auth_metadata(AUTH, None));

    let expected = AccountManagementData {
        is_external: true,
        url: None,
    };
    assert_eq!(account_management(&account).await?, expected);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_that_is_no_web_page_counts_as_no_page() -> Result<(), HubError> {
    let (app, account) = signed_in("profile_oauth_bad_page").await;
    make_oauth(&account);
    answer(
        &app,
        "auth_metadata",
        auth_metadata(AUTH, Some("javascript:alert(1)")),
    );

    let expected = AccountManagementData {
        is_external: true,
        url: None,
    };
    assert_eq!(account_management(&account).await?, expected);
    Ok(())
}

#[test]
fn only_web_pages_are_offered_to_the_browser() {
    for page in ["https://auth.example.org/account", "http://localhost:8080/"] {
        let url = url::Url::parse(page).ok();
        assert_eq!(url.and_then(browsable_url).as_deref(), Some(page));
    }
    for refused in [
        "javascript:alert(1)",
        "file:///etc/passwd",
        "file://host/etc/passwd",
        "ms-settings:privacy",
        "meteor://account",
        "mailto:someone@example.org",
        "data:text/html,hello",
    ] {
        let url = url::Url::parse(refused).ok();
        assert!(
            url.is_some(),
            "{refused} should parse for this to mean much"
        );
        assert_eq!(url.and_then(browsable_url), None, "{refused}");
    }
}

fn shown(info: Option<AccountInfoData>) -> Option<(String, String, Option<String>)> {
    info.map(|info| (info.matrix_id, info.display_name, info.avatar_url))
}

fn profile_answer(app: &App, profile: Value) {
    answer(app, "GET /_matrix/client/v3/profile/", Route::ok(profile));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_profile_is_read_once_and_kept_for_the_next_start() {
    let (app, account) = signed_in("profile_read").await;
    profile_answer(
        &app,
        json!({ "displayname": "Alice", "avatar_url": "mxc://localhost/a" }),
    );

    let info = account_info(&account).await;

    let expected = Some((
        "@alice:localhost".to_owned(),
        "Alice".to_owned(),
        Some("mxc://localhost/a".to_owned()),
    ));
    assert_eq!(shown(info), expected);
    assert_eq!(shown(cached_account_info(&account).await), expected);
    assert_eq!(requests(&app, "/profile/").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_read_keeps_the_known_profile() {
    let (app, account) = signed_in("profile_offline").await;
    profile_answer(
        &app,
        json!({ "displayname": "Alice", "avatar_url": "mxc://localhost/a" }),
    );
    let known = account_info(&account).await;
    answer(&app, "/profile/", server_error());

    assert_eq!(shown(account_info(&account).await), shown(known));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nothing_is_cached_before_a_read() {
    let (_app, account) = signed_in("profile_not_cached").await;

    assert!(cached_account_info(&account).await.is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_avatar_is_uploaded_and_set() -> Result<(), HubError> {
    let (app, account) = signed_in("profile_avatar").await;
    let uploaded = json!({ "content_uri": "mxc://localhost/new" });
    answer(&app, "/media/v3/upload", Route::ok(uploaded));
    answer(
        &app,
        "PUT /_matrix/client/v3/profile/",
        Route::ok(json!({})),
    );
    profile_answer(
        &app,
        json!({ "displayname": "Alice", "avatar_url": "mxc://localhost/new" }),
    );

    let change = AvatarChange::Replace {
        content_type: Some("image/webp".to_owned()),
        data: vec![1, 2, 3],
    };
    let info = update_account_profile(&account, None, change).await?;

    assert_eq!(info.avatar_url.as_deref(), Some("mxc://localhost/new"));
    let state = app.server.state();
    let upload = state
        .requests
        .iter()
        .find(|(line, _)| line.contains("/media/v3/upload"));
    assert!(upload.is_some());
    let set = state
        .requests
        .iter()
        .find(|(line, _)| line.starts_with("PUT") && line.contains("/profile/"));
    assert_eq!(
        set.map(|(_, body)| body.clone()),
        Some(json!({ "avatar_url": "mxc://localhost/new" }))
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_empty_avatar_is_refused_before_it_is_uploaded() {
    let (app, account) = signed_in("profile_empty_avatar").await;

    let change = AvatarChange::Replace {
        content_type: None,
        data: Vec::new(),
    };
    assert!(
        update_account_profile(&account, None, change)
            .await
            .is_err()
    );

    assert!(requests(&app, "/media/v3/upload").is_empty());
}

/// The test server speaks v1.11, from before the endpoint to delete a field.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_server_is_told_to_remove_the_avatar_with_an_empty_url() -> Result<(), HubError> {
    let (app, account) = signed_in("profile_remove_avatar").await;
    answer(
        &app,
        "PUT /_matrix/client/v3/profile/",
        Route::ok(json!({})),
    );
    profile_answer(&app, json!({ "displayname": "Alice" }));

    let info = update_account_profile(&account, None, AvatarChange::Remove).await?;

    assert_eq!(info.avatar_url, None);
    let state = app.server.state();
    let set = state
        .requests
        .iter()
        .find(|(line, _)| line.starts_with("PUT") && line.contains("/profile/"));
    assert!(set.is_some_and(|(line, _)| line.contains("avatar_url")));
    assert!(
        !state
            .requests
            .iter()
            .any(|(line, _)| line.starts_with("DELETE"))
    );
    Ok(())
}

fn password_challenge() -> Route {
    let body = json!({
        "flows": [{ "stages": ["m.login.password"] }],
        "params": {},
        "session": "uiaa-session",
    });
    Route::with_status("401 Unauthorized", body)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_password_change_answers_the_servers_challenge() -> Result<(), HubError> {
    let (app, account) = signed_in("profile_password").await;
    answer(&app, "/account/password", password_challenge());
    answer(&app, "/account/password", Route::ok(json!({})));

    change_password(&account, "old".to_owned(), "new".to_owned()).await?;

    let attempts = requests(&app, "/account/password");
    assert_eq!(attempts.len(), 2);
    assert_eq!(attempts[1]["new_password"], "new");
    assert_eq!(attempts[1]["auth"]["password"], "old");
    assert_eq!(attempts[1]["auth"]["session"], "uiaa-session");
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_weak_password_is_told_as_invalid() {
    let (app, account) = signed_in("profile_weak_password").await;
    answer(&app, "/account/password", password_challenge());
    let weak = json!({ "errcode": "M_WEAK_PASSWORD", "error": "too short" });
    answer(
        &app,
        "/account/password",
        Route::with_status("400 Bad Request", weak),
    );

    let changed = change_password(&account, "old".to_owned(), "x".to_owned()).await;

    assert_eq!(
        changed.err().map(|error| error.code),
        Some(ErrorCode::Invalid)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_oauth_account_does_not_try_to_change_its_password_here() {
    let (app, account) = signed_in("profile_oauth_password").await;
    make_oauth(&account);

    let changed = change_password(&account, "old".to_owned(), "new".to_owned()).await;

    assert_eq!(
        changed.err().map(|error| error.code),
        Some(ErrorCode::Unsupported)
    );
    assert!(requests(&app, "/account/password").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn deactivating_answers_the_challenge_too() -> Result<(), HubError> {
    let (app, account) = signed_in("profile_deactivate").await;
    answer(&app, "/account/deactivate", password_challenge());
    let done = json!({ "id_server_unbind_result": "no-support" });
    answer(&app, "/account/deactivate", Route::ok(done));

    deactivate_account(&account, "password".to_owned()).await?;

    assert_eq!(requests(&app, "/account/deactivate").len(), 2);
    Ok(())
}
