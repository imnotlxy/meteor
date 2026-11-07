//! The commands of the session domain: storage, the device's settings,
//! signing in and out, the moves between accounts and the state of sync.

use super::support::{UnitResultExt, optional_bytes, parse, unit};
use super::{Call, CommandResult, Routed};
use crate::ffi::accounts::browser_logins;
use crate::ffi::runtime::CommandOutput;
use meteor_dto::{BrowserLoginPage, ErrorCode, HubError, LoginResponse, SyncState, SyncStatusData};
use meteor_matrix::accounts::{AppEvent, PasswordLogin, events::LoginCompleted};
use serde::Deserialize;
use std::path::PathBuf;

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "configure_storage" => Ok(Box::pin(configure_storage(call))),
        "probe_login_types" => Ok(Box::pin(async move {
            let a: ServerArgs = parse(call.args)?;
            let response = meteor_net::probe_login_types(&a.server_name_or_url).await;
            match response.success {
                true => CommandOutput::json(&response),
                false => Err(response.error.unwrap_or_else(|| {
                    HubError::new(ErrorCode::Unknown, "Failed to probe server")
                })),
            }
        })),
        "login" => Ok(Box::pin(login(call))),
        "logout" => Ok(Box::pin(async move {
            call.manager.logout(&call.issued).await;
            unit()
        })),
        "oauth_login" => Ok(Box::pin(async move {
            let a: OAuthLoginArgs = parse(call.args)?;
            let url = browser_logins()
                .start_oauth(
                    &a.server_name_or_url,
                    a.expected_user_id,
                    a.callback_page,
                    call.issued.generation(),
                )
                .await?;
            CommandOutput::json(&url)
        })),
        "sso_login" => Ok(Box::pin(async move {
            let a: SsoLoginArgs = parse(call.args)?;
            let url = browser_logins()
                .start_sso(
                    &a.server_name_or_url,
                    a.idp_id.as_deref(),
                    a.expected_user_id,
                    a.callback_page,
                    call.issued.generation(),
                )
                .await?;
            CommandOutput::json(&url)
        })),
        "sso_provider_icon" => Ok(Box::pin(async move {
            let a: SsoProviderIconArgs = parse(call.args)?;
            let icon = meteor_net::sso_provider_icon(&a.homeserver_url, a.mxc_uri).await;
            Ok(optional_bytes(icon))
        })),
        "oauth_abort_login" => Ok(Box::pin(async move {
            let a: BrowserLoginAttemptArgs = parse(call.args)?;
            browser_logins().abort(a.attempt);
            unit()
        })),
        "oauth_redirect" => Ok(Box::pin(async move {
            let a: OAuthRedirectArgs = parse(call.args)?;
            browser_logins()
                .complete_from_redirect(a.attempt, &a.redirect_url)
                .await;
            unit()
        })),
        "sync_state" => Ok(Box::pin(async move {
            let status = call.account()?.sync_state();
            CommandOutput::json(
                &status.unwrap_or(SyncStatusData::without_error(SyncState::Updating)),
            )
        })),
        "retry_sync_now" => Ok(Box::pin(async move {
            if let Some(session) = call.account()?.session() {
                session.sync.retry_now();
            }
            unit()
        })),
        "list_accounts" => Ok(Box::pin(async move {
            CommandOutput::json(&call.manager.list_accounts().await)
        })),
        "chat_background_dir" => Ok(Box::pin(async move {
            CommandOutput::json(&call.account()?.chat_background_dir().await?)
        })),
        "switch_account" => Ok(Box::pin(async move {
            let a: AccountArgs = parse(call.args)?;
            let manager = call.manager;
            manager
                .switch_account(&call.issued, &a.account_id)
                .await
                .unit()
        })),
        "remove_account" => Ok(Box::pin(async move {
            let a: AccountArgs = parse(call.args)?;
            let manager = call.manager;
            manager
                .remove_account(&call.issued, &a.account_id)
                .await
                .unit()
        })),
        "set_hide_unknown_events" => Ok(Box::pin(async move {
            let a: HideUnknownEventsArgs = parse(call.args)?;
            call.manager.settings().set_hide_unknown_events(a.hide);
            unit()
        })),
        "set_send_read_receipts" => Ok(Box::pin(async move {
            let a: SendReadReceiptsArgs = parse(call.args)?;
            call.manager.settings().set_send_read_receipts(a.send);
            unit()
        })),
        _ => Err(call),
    }
}

async fn login(call: Call<'_>) -> CommandResult {
    let a: LoginArgs = parse(call.args)?;
    let login = PasswordLogin {
        homeserver_url: a.homeserver_url,
        username: a.username,
        password: a.password,
        device_id: a.device_id,
        expected_user_id: a.expected_user_id,
    };
    call.manager.password_login(&call.issued, login).await?;
    // A browser left open on another login must not take over from here.
    browser_logins().discard_all();
    let response = LoginResponse {
        success: true,
        error: None,
    };
    let completed = LoginCompleted::new(response, None);
    call.manager.emit_app(AppEvent::LoginCompleted(completed));
    unit()
}

async fn configure_storage(call: Call<'_>) -> CommandResult {
    let a: StorageArgs = parse(call.args)?;
    // Before anything is restored, so the first timelines and previews
    // already follow them.
    let settings = call.manager.settings();
    settings.set_hide_unknown_events(a.hide_unknown_events);
    settings.set_send_read_receipts(a.send_read_receipts);
    call.manager.configure(PathBuf::from(a.data_dir)).await;
    unit()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StorageArgs {
    data_dir: String,
    #[serde(default)]
    hide_unknown_events: bool,
    #[serde(default = "default_true")]
    send_read_receipts: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HideUnknownEventsArgs {
    hide: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendReadReceiptsArgs {
    send: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ServerArgs {
    server_name_or_url: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LoginArgs {
    homeserver_url: String,
    username: String,
    password: String,
    expected_user_id: Option<String>,
    /// Only `meteor-headless` names a device.
    #[serde(default)]
    device_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OAuthLoginArgs {
    server_name_or_url: String,
    expected_user_id: Option<String>,
    callback_page: BrowserLoginPage,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SsoLoginArgs {
    server_name_or_url: String,
    idp_id: Option<String>,
    expected_user_id: Option<String>,
    callback_page: BrowserLoginPage,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SsoProviderIconArgs {
    homeserver_url: String,
    mxc_uri: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BrowserLoginAttemptArgs {
    attempt: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OAuthRedirectArgs {
    attempt: u64,
    redirect_url: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountArgs {
    account_id: String,
}

#[cfg(test)]
#[path = "session_tests.rs"]
mod tests;
