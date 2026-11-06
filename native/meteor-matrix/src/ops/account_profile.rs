//! The account's profile, password and lifetime.
//!
//! The account card holds the profile last fetched, which the switcher shows
//! for accounts that do not run and this shows before the homeserver answers.

use super::{
    account_data::ask,
    rooms_create::{own_user, session_of, while_running},
};
use crate::accounts::Account;
use crate::runtime::Session;
use meteor_dto::{AccountInfoData, AccountManagementData, ErrorCode, HubError};
use meteor_net::{
    AuthInput, EndpointFailure, NetError, PathInput, SendOptions, StoredAuthSession,
    auth::account_management_url,
    uiaa::{password_auth, password_error, supports_password_auth},
};
use ruma::{
    OwnedMxcUri,
    api::{
        Metadata, OutgoingRequest,
        client::{
            account::{change_password, deactivate},
            media::create_content,
            profile::{delete_profile_field, get_profile, set_avatar_url, set_profile_field},
            uiaa::AuthData,
        },
        error::ErrorKind,
    },
    profile::{ProfileFieldName, ProfileFieldValue},
};

/// What saving the profile does to the account avatar.
pub enum AvatarChange {
    Keep,
    Replace {
        content_type: Option<String>,
        data: Vec<u8>,
    },
    Remove,
}

/// The account's avatar at `avatar_url`, kept for the account switcher.
pub async fn account_avatar(
    account: &Account,
    avatar_url: &str,
    width: u32,
    height: u32,
) -> Result<Option<Vec<u8>>, HubError> {
    let session = session_of(account)?;
    let image = session
        .media
        .mxc_image(avatar_url, width, height, false, false);
    let Some(bytes) = while_running(account, image).await?? else {
        return Ok(None);
    };
    account
        .record_avatar(avatar_url.to_owned(), bytes.clone())
        .await;
    Ok(Some(bytes))
}

pub(super) fn uses_oauth(account: &Account) -> bool {
    let stored = account.dir().session_store().read();
    matches!(
        stored.map(|stored| stored.session),
        Some(StoredAuthSession::OAuth { .. })
    )
}

/// `None` once the account has ended. Falls back to the card when the
/// homeserver is unreachable, so an offline fetch does not replace the known
/// profile with the bare user ID.
pub async fn account_info(account: &Account) -> Option<AccountInfoData> {
    let session = account.session()?;
    let user_id = own_user(&session).ok()?;
    let request = get_profile::v3::Request::new(user_id.clone());
    let options = SendOptions::waiting_out_rate_limits();
    let answer = while_running(account, session.net.send_with(request, options))
        .await
        .ok()?;
    let user_id = user_id.to_string();
    let (display_name, avatar_url) = match answer {
        Ok(profile) => (
            profile
                .data
                .get("displayname")
                .and_then(|name| name.as_str())
                .map_or_else(|| user_id.clone(), str::to_owned),
            profile
                .data
                .get("avatar_url")
                .and_then(|url| url.as_str())
                .map(str::to_owned),
        ),
        Err(_) => {
            let card = account.dir().card();
            (
                card.display_name.unwrap_or_else(|| user_id.clone()),
                card.avatar_url,
            )
        }
    };
    record_profile(account, &display_name, avatar_url.as_deref()).await;
    Some(AccountInfoData {
        matrix_id: user_id,
        display_name,
        avatar_url,
    })
}

/// The profile without the network. `None` until a fetch has recorded a
/// display name.
pub fn cached_account_info(account: &Account) -> Option<AccountInfoData> {
    let session = account.session()?;
    let user_id = own_user(&session).ok()?;
    let card = account.dir().card();
    Some(AccountInfoData {
        matrix_id: user_id.to_string(),
        display_name: card.display_name?,
        avatar_url: card.avatar_url,
    })
}

async fn record_profile(account: &Account, display_name: &str, avatar_url: Option<&str>) {
    let display_name = display_name.to_owned();
    let avatar_url = avatar_url.map(str::to_owned);
    account
        .record_card(move |card| {
            card.display_name = Some(display_name);
            card.avatar_url = avatar_url;
        })
        .await;
}

pub async fn update_account_profile(
    account: &Account,
    display_name: Option<String>,
    avatar: AvatarChange,
) -> Result<AccountInfoData, HubError> {
    let session = session_of(account)?;
    let user_id = own_user(&session)?;

    if let Some(display_name) = display_name {
        let value = ProfileFieldValue::DisplayName(display_name);
        let request = set_profile_field::v3::Request::new(user_id, value);
        ask(account, &session, request, "Failed to update display name").await?;
    }
    match avatar {
        AvatarChange::Keep => {}
        AvatarChange::Replace { content_type, data } => {
            if data.is_empty() {
                return Err(HubError::invalid("Selected avatar is empty"));
            }
            let url = upload_avatar(account, &session, content_type.as_deref(), data).await?;
            set_avatar(account, &session, url).await?;
        }
        AvatarChange::Remove => remove_avatar(account, &session).await?,
    }

    account_info(account)
        .await
        .ok_or_else(|| HubError::new(ErrorCode::Unknown, "Profile is unavailable after update"))
}

async fn upload_avatar(
    account: &Account,
    session: &Session,
    content_type: Option<&str>,
    data: Vec<u8>,
) -> Result<OwnedMxcUri, HubError> {
    let content_type = avatar_mime(content_type)?;
    let mut request = create_content::v3::Request::new(data);
    request.content_type = Some(content_type.to_string());
    let response = ask(account, session, request, "Failed to update avatar").await?;
    Ok(response.content_uri)
}

/// An avatar handed over without a type is taken for a JPEG.
fn avatar_mime(content_type: Option<&str>) -> Result<mime::Mime, HubError> {
    content_type
        .unwrap_or("image/jpeg")
        .parse::<mime::Mime>()
        .map_err(|error| HubError::invalid(format!("Invalid avatar content type: {error}")))
}

async fn set_avatar(
    account: &Account,
    session: &Session,
    url: OwnedMxcUri,
) -> Result<(), HubError> {
    let value = ProfileFieldValue::AvatarUrl(url);
    let request = set_profile_field::v3::Request::new(own_user(session)?, value);
    ask(account, session, request, "Failed to update avatar")
        .await
        .map(|_| ())
}

/// Servers before Matrix 1.16 have no endpoint to delete a field with, and
/// take an empty URL for that.
async fn remove_avatar(account: &Account, session: &Session) -> Result<(), HubError> {
    const FAILURE: &str = "Failed to remove avatar";
    let user_id = own_user(session)?;
    let versions = while_running(account, session.net.supported_versions())
        .await?
        .map_err(|error| error.to_hub(FAILURE))?;
    if <delete_profile_field::v3::Request as Metadata>::PATH_BUILDER.is_supported(&versions) {
        let request = delete_profile_field::v3::Request::new(user_id, ProfileFieldName::AvatarUrl);
        ask(account, session, request, FAILURE).await.map(|_| ())
    } else {
        #[allow(deprecated)]
        let request = set_avatar_url::v3::Request::new(user_id, None);
        ask(account, session, request, FAILURE).await.map(|_| ())
    }
}

pub async fn change_password(
    account: &Account,
    current_password: String,
    new_password: String,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    with_password(
        account,
        &session,
        current_password,
        "change your password",
        |auth| {
            let mut request = change_password::v3::Request::new(new_password.clone());
            request.auth = auth;
            request
        },
    )
    .await
}

/// Permanently deactivates the account. The server has revoked every access
/// token when this returns, so whoever called it ends the session.
pub async fn deactivate_account(account: &Account, password: String) -> Result<(), HubError> {
    let session = session_of(account)?;
    with_password(
        account,
        &session,
        password,
        "deactivate your account",
        |auth| {
            let mut request = deactivate::v3::Request::new();
            request.auth = auth;
            request
        },
    )
    .await
}

/// Sends a UIAA-protected request, answering the server's challenge with the
/// account password. The first unauthenticated attempt is what yields the UIAA
/// session id the password stage must reference.
async fn with_password<R>(
    account: &Account,
    session: &Session,
    password: String,
    action: &str,
    request: impl Fn(Option<AuthData>) -> R,
) -> Result<(), HubError>
where
    R: OutgoingRequest,
    R::Authentication: AuthInput,
    R::PathBuilder: PathInput,
    R::EndpointError: EndpointFailure,
{
    if uses_oauth(account) {
        return Err(HubError::new(
            ErrorCode::Unsupported,
            format!(
                "Your account is managed by your homeserver's identity provider; \
                 use its account page to {action}"
            ),
        ));
    }
    let options = SendOptions::waiting_out_rate_limits();
    let first = session.net.send_with(request(None), options);
    let challenge = match while_running(account, first).await? {
        Ok(_) => return Ok(()),
        Err(error) => match error.uiaa() {
            Some(challenge) => challenge.clone(),
            None => return Err(describe_account_error(action, &error)),
        },
    };
    if !supports_password_auth(&challenge) {
        return Err(HubError::new(
            ErrorCode::Unsupported,
            format!(
                "Your homeserver requires an authentication method Meteor does not support to {action}"
            ),
        ));
    }

    let auth = password_auth(&own_user(session)?, &challenge, password);
    let second = session.net.send_with(request(Some(auth)), options);
    match while_running(account, second).await? {
        Ok(_) => Ok(()),
        Err(error) if error.uiaa().is_some() => {
            Err(password_error(&format!("Failed to {action}"), &error))
        }
        Err(error) => Err(describe_account_error(action, &error)),
    }
}

fn describe_account_error(action: &str, error: &NetError) -> HubError {
    match error.api_kind() {
        Some(ErrorKind::WeakPassword) => {
            HubError::invalid(format!("The new password is too weak: {error}"))
        }
        _ => error.to_hub(&format!("Failed to {action}")),
    }
}

pub async fn account_management(account: &Account) -> Result<AccountManagementData, HubError> {
    let session = session_of(account)?;
    if !uses_oauth(account) {
        return Ok(AccountManagementData {
            is_external: false,
            url: None,
        });
    }
    let page = while_running(account, account_management_url(&session.net)).await?;
    Ok(AccountManagementData {
        is_external: true,
        url: page.and_then(browsable_url),
    })
}

/// The server chooses this URL, and over plain HTTP nothing has checked it, so
/// only what a browser shows as a web page may reach the desktop's URL opener.
fn browsable_url(url: url::Url) -> Option<String> {
    let is_web_page = matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some_and(|host| !host.is_empty());
    is_web_page.then(|| url.to_string())
}

#[cfg(test)]
#[path = "account_profile_tests.rs"]
mod tests;
