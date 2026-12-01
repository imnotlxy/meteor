//! The commands of the session domain: storage, the device's settings,
//! signing in and out, the moves between accounts and the state of sync.

use super::support::{UnitResultExt, optional_bytes, parse, unit};
use super::{Call, CommandResult, Routed};
use crate::ffi::accounts::browser_logins;
use crate::ffi::runtime::CommandOutput;
use meteor_dto::{
    BrowserLoginPage, ComposerDraftData, ComposerDraftSlotData, SyncState, SyncStatusData,
};
use meteor_matrix::accounts::{
    AppEvent, NotificationSwitches, PasswordLogin, QrGrantStart, QrLoginInput, QrLoginStart,
    events::LoginCompleted,
};
use meteor_matrix::send::LeftDraft;
use meteor_net::OAuthIntent;
use ruma::{OwnedEventId, OwnedRoomId};
use serde::Deserialize;
use std::path::PathBuf;

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "configure_storage" => Ok(Box::pin(configure_storage(call))),
        "probe_login_types" => Ok(Box::pin(async move {
            let a: ServerArgs = parse(call.args)?;
            let response = meteor_net::probe_login_types(&a.server_name_or_url).await?;
            CommandOutput::json(&response)
        })),
        "login" => Ok(Box::pin(login(call))),
        "logout" => Ok(Box::pin(async move {
            call.manager.logout(&call.issued).await;
            unit()
        })),
        "oauth_login" => Ok(Box::pin(async move {
            let a: OAuthLoginArgs = parse(call.args)?;
            let intent = if a.create_account {
                OAuthIntent::CreateAccount
            } else {
                OAuthIntent::SignIn
            };
            let url = browser_logins()
                .start_oauth(
                    &a.server_name_or_url,
                    intent,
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
        "set_browser_login_scheme" => Ok(Box::pin(async move {
            let a: BrowserLoginSchemeArgs = parse(call.args)?;
            browser_logins().come_back_to(&a.scheme)?;
            unit()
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
        "qr_login_start" => Ok(Box::pin(async move {
            let a: QrLoginStartArgs = parse(call.args)?;
            let start = match a.server_name_or_url {
                Some(server_name_or_url) if call.payload.is_empty() => {
                    QrLoginStart::Showing { server_name_or_url }
                }
                _ => QrLoginStart::Scanned(call.payload),
            };
            CommandOutput::json(&call.manager.qr_sign_in(&call.issued, start)?)
        })),
        "qr_login_support" => Ok(Box::pin(async move {
            CommandOutput::json(&call.account()?.qr_grant_support().await?)
        })),
        "qr_login_grant" => Ok(Box::pin(async move {
            let account = call.account()?.clone();
            let start = if call.payload.is_empty() {
                QrGrantStart::Showing
            } else {
                QrGrantStart::Scanned(call.payload)
            };
            CommandOutput::json(&call.manager.qr_let_in(&account, start)?)
        })),
        "qr_login_check_code" => Ok(Box::pin(async move {
            let a: QrCheckCodeArgs = parse(call.args)?;
            call.manager
                .qr_login_input(a.attempt, QrLoginInput::CheckCode(a.code));
            unit()
        })),
        "qr_login_verification_opened" => Ok(Box::pin(async move {
            let a: QrVerificationOpenedArgs = parse(call.args)?;
            call.manager
                .qr_login_input(a.attempt, QrLoginInput::VerificationOpened(a.opened));
            unit()
        })),
        "qr_login_cancel" => Ok(Box::pin(async move {
            let a: QrAttemptArgs = parse(call.args)?;
            call.manager.cancel_qr_login(a.attempt);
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
        "catch_up_other_accounts" => Ok(Box::pin(async move {
            call.manager.catch_up_behind().await;
            unit()
        })),
        "refresh_tokens_ahead" => Ok(Box::pin(async move {
            call.manager.refresh_tokens_ahead();
            unit()
        })),
        "land_refreshes_before_quitting" => Ok(Box::pin(async move {
            meteor_net::land_refreshes_before_quitting().await;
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
        "keep_composer_drafts" => Ok(Box::pin(async move {
            let a: KeepComposerDraftsArgs = parse(call.args)?;
            let drafts = a
                .drafts
                .into_iter()
                .map(|draft| LeftDraft {
                    room_id: draft.room_id,
                    thread: draft.thread_root_event_id,
                    slot: draft.slot,
                    draft: draft.draft,
                })
                .collect();
            call.manager
                .keep_left_drafts(&a.account_id, drafts)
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
        "set_notification_switches" => Ok(Box::pin(async move {
            let a: NotificationSwitchesArgs = parse(call.args)?;
            call.manager
                .settings()
                .set_notification_switches(NotificationSwitches {
                    enabled: a.enabled,
                    mentions_only: a.mentions_only,
                });
            unit()
        })),
        "set_notification_locales" => Ok(Box::pin(async move {
            let a: NotificationLocalesArgs = parse(call.args)?;
            meteor_matrix::notify::set_system_locales(&a.locales);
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
    let completed = LoginCompleted::new(Ok(()), None);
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

/// The device's switches for notifications as the app has them, which the
/// running accounts go by from here on, whatever the settings file says.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct NotificationSwitchesArgs {
    enabled: bool,
    mentions_only: bool,
}

/// The languages to word notifications in where the settings name none, best
/// first and separated by commas: the one the app's interface shows.
#[derive(Deserialize)]
struct NotificationLocalesArgs {
    locales: String,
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
    /// Starts at the server's registration instead of its login.
    #[serde(default)]
    create_account: bool,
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
struct BrowserLoginSchemeArgs {
    scheme: String,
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
struct QrLoginStartArgs {
    /// Where the code this device shows leads. Absent when it scanned one,
    /// which comes as the payload.
    server_name_or_url: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct QrCheckCodeArgs {
    attempt: u64,
    code: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct QrVerificationOpenedArgs {
    attempt: u64,
    opened: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct QrAttemptArgs {
    attempt: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountArgs {
    account_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct KeepComposerDraftsArgs {
    account_id: String,
    drafts: Vec<LeftDraftArgs>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LeftDraftArgs {
    room_id: OwnedRoomId,
    #[serde(default)]
    thread_root_event_id: Option<OwnedEventId>,
    slot: ComposerDraftSlotData,
    draft: ComposerDraftData,
}

#[cfg(test)]
#[path = "session_tests.rs"]
mod tests;
