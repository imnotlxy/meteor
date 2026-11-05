//! Account profile reads and updates, password changes and deactivation.

use crate::client::{
    account::uiaa::{challenge_in, password_auth, password_error, supports_password_auth},
    rooms::creation::avatar_mime,
    session::lifecycle::{current_client, discard_invalidated_session, record_account_card},
};
use crate::dto::{AccountInfoData, AccountManagementData};
use crate::error::{ErrorCode, HubError, HubResult};
use matrix_sdk::{
    AuthSession, Client,
    ruma::{
        UserId,
        api::{client::uiaa::AuthData, error::ErrorKind},
        events::ignored_user_list::IgnoredUserListEventContent,
    },
};

pub async fn current_account_info() -> Option<AccountInfoData> {
    let client = current_client().await.ok()?;
    current_account_info_for_client(&client).await
}

pub async fn ignored_users() -> HubResult<Vec<String>> {
    let client = current_client().await?;
    let content = client
        .account()
        .fetch_account_data_static::<IgnoredUserListEventContent>()
        .await
        .map_err(|error| HubError::sdk("Failed to load ignored users", &error))?
        .map(|raw| raw.deserialize())
        .transpose()
        .map_err(|error| HubError::sdk("Failed to read ignored users", &error))?
        .unwrap_or_default();

    Ok(content
        .ignored_users
        .into_keys()
        .map(|user_id| user_id.to_string())
        .collect())
}

pub async fn set_user_ignored(user_id: &str, ignored: bool) -> HubResult<()> {
    let client = current_client().await?;
    let user_id = UserId::parse(user_id)
        .map_err(|error| HubError::invalid(format!("Invalid Matrix user ID: {error}")))?;

    if client
        .user_id()
        .is_some_and(|own_user_id| own_user_id == user_id)
    {
        return Err(HubError::invalid("You cannot ignore your own account"));
    }

    let account = client.account();
    if ignored {
        account
            .ignore_user(&user_id)
            .await
            .map_err(|error| HubError::sdk("Failed to ignore user", &error))
    } else {
        account
            .unignore_user(&user_id)
            .await
            .map_err(|error| HubError::sdk("Failed to unignore user", &error))
    }
}

/// What saving the profile does to the account avatar.
pub enum AvatarChange {
    Keep,
    Replace {
        content_type: Option<String>,
        data: Vec<u8>,
    },
    Remove,
}

pub async fn update_account_profile(
    display_name: Option<String>,
    avatar: AvatarChange,
) -> HubResult<AccountInfoData> {
    async {
        let client = current_client().await?;
        let account = client.account();

        if let Some(display_name) = display_name.as_deref() {
            account
                .set_display_name(Some(display_name))
                .await
                .map_err(|error| HubError::sdk("Failed to update display name", &error))?;
        }

        match avatar {
            AvatarChange::Keep => {}
            AvatarChange::Replace { content_type, data } => {
                if data.is_empty() {
                    return Err(HubError::invalid("Selected avatar is empty"));
                }
                let content_type = avatar_mime(content_type.as_deref())?;
                account
                    .upload_avatar(&content_type, data)
                    .await
                    .map_err(|error| HubError::sdk("Failed to update avatar", &error))?;
            }
            AvatarChange::Remove => {
                account
                    .set_avatar_url(None)
                    .await
                    .map_err(|error| HubError::sdk("Failed to remove avatar", &error))?;
            }
        }

        current_account_info_for_client(&client)
            .await
            .ok_or_else(|| HubError::new(ErrorCode::Unknown, "Profile is unavailable after update"))
    }
    .await
}

pub async fn change_password(current_password: String, new_password: String) -> HubResult<()> {
    let client = current_client().await?;
    let account = client.account();
    run_with_password_auth(&client, current_password, "change your password", |auth| {
        account.change_password(&new_password, auth)
    })
    .await
}

pub async fn account_management() -> HubResult<AccountManagementData> {
    let client = current_client().await?;
    Ok(account_management_of(&client).await)
}

async fn account_management_of(client: &Client) -> AccountManagementData {
    if !matches!(client.session(), Some(AuthSession::OAuth(_))) {
        return AccountManagementData {
            is_external: false,
            url: None,
        };
    }
    let metadata = client.oauth().cached_server_metadata().await.ok();
    AccountManagementData {
        is_external: true,
        url: metadata
            .and_then(|metadata| metadata.account_management_uri)
            .and_then(browsable_url),
    }
}

/// The server chooses this URL, and over plain HTTP nothing has checked it, so
/// only what a browser shows as a web page may reach the desktop's URL opener.
fn browsable_url(url: url::Url) -> Option<String> {
    let is_web_page = matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some_and(|host| !host.is_empty());
    is_web_page.then(|| url.to_string())
}

/// Permanently deactivates the account, then tears the local session down the
/// same way a logout does since the server has revoked every access token.
pub async fn deactivate_account(password: String) -> HubResult<()> {
    let client = current_client().await?;
    let account = client.account();
    run_with_password_auth(&client, password, "deactivate your account", |auth| {
        account.deactivate(None, auth, false)
    })
    .await?;
    discard_invalidated_session(client).await;
    Ok(())
}

/// Sends a UIAA-protected request, answering the server's challenge with the
/// account password. The first unauthenticated attempt is what yields the UIAA
/// session id the password stage must reference.
async fn run_with_password_auth<T, F, Fut>(
    client: &Client,
    password: String,
    action: &str,
    send: F,
) -> HubResult<()>
where
    F: Fn(Option<AuthData>) -> Fut,
    Fut: Future<Output = matrix_sdk::Result<T>>,
{
    if matches!(client.session(), Some(AuthSession::OAuth(_))) {
        return Err(HubError::new(
            ErrorCode::Unsupported,
            format!(
                "Your account is managed by your homeserver's identity provider; \
                 use its account page to {action}"
            ),
        ));
    }

    let uiaa_info = match send(None).await {
        Ok(_) => return Ok(()),
        Err(error) => match challenge_in(&error) {
            Some(info) => info.clone(),
            None => return Err(describe_account_error(action, &error)),
        },
    };
    if !supports_password_auth(&uiaa_info) {
        return Err(HubError::new(
            ErrorCode::Unsupported,
            format!(
                "Your homeserver requires an authentication method Meteor does not support to {action}"
            ),
        ));
    }

    let auth = password_auth(client, &uiaa_info, password)?;
    match send(Some(auth)).await {
        Ok(_) => Ok(()),
        Err(error) if challenge_in(&error).is_some() => {
            Err(password_error(&format!("Failed to {action}"), &error))
        }
        Err(error) => Err(describe_account_error(action, &error)),
    }
}

fn describe_account_error(action: &str, error: &matrix_sdk::Error) -> HubError {
    match error.client_api_error_kind() {
        Some(ErrorKind::WeakPassword) => {
            HubError::invalid(format!("The new password is too weak: {error}"))
        }
        _ => HubError::sdk(&format!("Failed to {action}"), error),
    }
}

/// The SDK caches the own avatar URL in its state store but not the display
/// name, so we keep that next to it to render the profile before the network
/// answers.
const CACHED_DISPLAY_NAME_KEY: &[u8] = b"meteor.own_display_name";

/// Profile from the local store only, so it is available offline and before the
/// homeserver answers. `None` until a fetch has stored a display name.
pub async fn cached_account_info() -> Option<AccountInfoData> {
    let client = current_client().await.ok()?;
    let user_id = client.user_id()?.to_string();
    let display_name = cached_display_name(&client).await?;
    let avatar_url = cached_avatar_url(&client).await;
    record_profile_for_switcher(&display_name, avatar_url.as_deref()).await;
    Some(AccountInfoData {
        matrix_id: user_id,
        display_name,
        avatar_url,
    })
}

/// Falls back to the cached values when the homeserver is unreachable, so an
/// offline fetch does not replace the known profile with the bare user ID.
async fn current_account_info_for_client(client: &Client) -> Option<AccountInfoData> {
    let user_id = client.user_id()?.to_string();
    let account = client.account();
    let display_name = match account.get_display_name().await {
        Ok(display_name) => {
            let display_name = display_name.unwrap_or_else(|| user_id.clone());
            let _ = client
                .state_store()
                .set_custom_value(CACHED_DISPLAY_NAME_KEY, display_name.clone().into_bytes())
                .await;
            display_name
        }
        Err(_) => cached_display_name(client)
            .await
            .unwrap_or_else(|| user_id.clone()),
    };
    let avatar_url = match account.get_avatar_url().await {
        Ok(avatar_url) => avatar_url.map(|url| url.to_string()),
        Err(_) => cached_avatar_url(client).await,
    };
    record_profile_for_switcher(&display_name, avatar_url.as_deref()).await;
    Some(AccountInfoData {
        matrix_id: user_id,
        display_name,
        avatar_url,
    })
}

/// The account switcher shows the profile of accounts that do not run.
async fn record_profile_for_switcher(display_name: &str, avatar_url: Option<&str>) {
    let display_name = display_name.to_owned();
    let avatar_url = avatar_url.map(str::to_owned);
    record_account_card(move |card| {
        card.display_name = Some(display_name);
        card.avatar_url = avatar_url;
    })
    .await;
}

async fn cached_display_name(client: &Client) -> Option<String> {
    let bytes = client
        .state_store()
        .get_custom_value(CACHED_DISPLAY_NAME_KEY)
        .await
        .ok()??;
    String::from_utf8(bytes).ok()
}

async fn cached_avatar_url(client: &Client) -> Option<String> {
    client
        .account()
        .get_cached_avatar_url()
        .await
        .ok()?
        .map(|url| url.to_string())
}

#[cfg(test)]
mod tests {
    use super::{account_management_of, browsable_url};
    use crate::client::testing::homeserver::plain_http_server;
    use crate::dto::AccountManagementData;
    use matrix_sdk::{
        AuthSession, Client, SessionMeta, SessionTokens,
        authentication::{
            matrix::MatrixSession,
            oauth::{ClientId, OAuthSession, UserSession},
        },
        ruma::{owned_device_id, owned_user_id},
    };
    use serde_json::json;

    fn session_meta() -> SessionMeta {
        SessionMeta {
            user_id: owned_user_id!("@me:localhost"),
            device_id: owned_device_id!("DEVICE"),
        }
    }

    fn tokens() -> SessionTokens {
        SessionTokens {
            access_token: "token".to_owned(),
            refresh_token: None,
        }
    }

    async fn signed_in(base: &str, session: AuthSession) -> Client {
        let client = match Client::builder().homeserver_url(base).build().await {
            Ok(client) => client,
            Err(error) => panic!("building the client failed: {error:?}"),
        };
        if let Err(error) = client.restore_session(session).await {
            panic!("restoring the session failed: {error:?}");
        }
        client
    }

    fn oauth_session() -> AuthSession {
        AuthSession::OAuth(Box::new(OAuthSession {
            client_id: ClientId::new("meteor".to_owned()),
            user: UserSession {
                meta: session_meta(),
                tokens: tokens(),
            },
        }))
    }

    /// A homeserver delegating to an authorization server at `base` that
    /// names `account_page`, if any: a path there, or a URL of its own.
    async fn delegating_server(account_page: Option<&'static str>) -> String {
        let base = std::sync::Arc::new(std::sync::OnceLock::<String>::new());
        let server_base = base.clone();
        let address = plain_http_server(move |request| {
            let base = server_base.get().cloned().unwrap_or_default();
            if request.contains("/versions") {
                return ("200 OK", json!({ "versions": ["v1.15"] }).to_string());
            }
            if !request.contains("auth_metadata") {
                return ("404 Not Found", "{}".to_owned());
            }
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
                metadata["account_management_uri"] = if page.starts_with('/') {
                    json!(format!("{base}{page}"))
                } else {
                    json!(page)
                };
            }
            ("200 OK", metadata.to_string())
        })
        .await;
        if base.set(address.clone()).is_err() {
            panic!("the base was set already");
        }
        address
    }

    #[tokio::test]
    async fn a_password_account_manages_itself_in_the_app() {
        let base = delegating_server(Some("/account")).await;
        let session = AuthSession::Matrix(MatrixSession {
            meta: session_meta(),
            tokens: tokens(),
        });
        let client = signed_in(&base, session).await;

        assert_eq!(
            account_management_of(&client).await,
            AccountManagementData {
                is_external: false,
                url: None,
            }
        );
    }

    #[tokio::test]
    async fn an_oauth_account_is_managed_on_the_page_its_server_names() {
        let base = delegating_server(Some("/account")).await;
        let client = signed_in(&base, oauth_session()).await;

        assert_eq!(
            account_management_of(&client).await,
            AccountManagementData {
                is_external: true,
                url: Some(format!("{base}/account")),
            }
        );
    }

    #[tokio::test]
    async fn an_oauth_account_without_a_page_has_nowhere_to_go() {
        let base = delegating_server(None).await;
        let client = signed_in(&base, oauth_session()).await;

        assert_eq!(
            account_management_of(&client).await,
            AccountManagementData {
                is_external: true,
                url: None,
            }
        );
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

    #[tokio::test]
    async fn a_page_that_is_no_web_page_counts_as_no_page() {
        let server = delegating_server(Some("javascript:alert(1)")).await;
        let client = signed_in(&server, oauth_session()).await;

        assert_eq!(
            account_management_of(&client).await,
            AccountManagementData {
                is_external: true,
                url: None,
            }
        );
    }
}
