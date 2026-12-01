//! The commands of the session domain: storage, the device's settings,
//! signing in and out, the moves between accounts and the state of sync.

use super::Call;
use super::support::{Bytes, optional_event_id, room_id};
use crate::ffi::accounts::browser_logins;
use meteor_dto::HubResult;
use meteor_dto::{
    AccountArgs, AccountsData, BrowserLoginAttemptArgs, BrowserLoginSchemeArgs, BrowserLoginUrl,
    HideUnknownEventsArgs, KeepComposerDraftsArgs, LoginArgs, NotificationLocalesArgs,
    NotificationSwitchesArgs, OAuthLoginArgs, OAuthRedirectArgs, ProbeLoginTypesResponse,
    QrAttemptArgs, QrCheckCodeArgs, QrLoginStartArgs, QrVerificationOpenedArgs,
    SendReadReceiptsArgs, ServerArgs, SsoLoginArgs, SsoProviderIconArgs, StorageArgs, SyncState,
    SyncStatusData,
};
use meteor_matrix::accounts::{
    AppEvent, NotificationSwitches, PasswordLogin, QrGrantStart, QrGrantSupport, QrLoginInput,
    QrLoginStart, events::LoginCompleted,
};
use meteor_matrix::send::LeftDraft;
use meteor_net::OAuthIntent;
use std::path::PathBuf;

pub(super) async fn probe_login_types(
    _call: Call<'_>,
    a: ServerArgs,
) -> HubResult<ProbeLoginTypesResponse> {
    let response = meteor_net::probe_login_types(&a.server_name_or_url).await?;
    Ok(response)
}

pub(super) async fn logout(call: Call<'_>) -> HubResult<()> {
    call.manager.logout(&call.issued).await;
    Ok(())
}

pub(super) async fn oauth_login(call: Call<'_>, a: OAuthLoginArgs) -> HubResult<BrowserLoginUrl> {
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
    Ok(url)
}

pub(super) async fn sso_login(call: Call<'_>, a: SsoLoginArgs) -> HubResult<BrowserLoginUrl> {
    let url = browser_logins()
        .start_sso(
            &a.server_name_or_url,
            a.idp_id.as_deref(),
            a.expected_user_id,
            a.callback_page,
            call.issued.generation(),
        )
        .await?;
    Ok(url)
}

pub(super) async fn sso_provider_icon(_call: Call<'_>, a: SsoProviderIconArgs) -> HubResult<Bytes> {
    let icon = meteor_net::sso_provider_icon(&a.homeserver_url, a.mxc_uri).await;
    Ok(Bytes(icon))
}

pub(super) async fn set_browser_login_scheme(
    _call: Call<'_>,
    a: BrowserLoginSchemeArgs,
) -> HubResult<()> {
    browser_logins().come_back_to(&a.scheme)?;
    Ok(())
}

pub(super) async fn oauth_abort_login(
    _call: Call<'_>,
    a: BrowserLoginAttemptArgs,
) -> HubResult<()> {
    browser_logins().abort(a.attempt);
    Ok(())
}

pub(super) async fn oauth_redirect(_call: Call<'_>, a: OAuthRedirectArgs) -> HubResult<()> {
    browser_logins()
        .complete_from_redirect(a.attempt, &a.redirect_url)
        .await;
    Ok(())
}

pub(super) async fn qr_login_start(call: Call<'_>, a: QrLoginStartArgs) -> HubResult<u64> {
    let start = match a.server_name_or_url {
        Some(server_name_or_url) if call.payload.is_empty() => {
            QrLoginStart::Showing { server_name_or_url }
        }
        _ => QrLoginStart::Scanned(call.payload),
    };
    Ok(call.manager.qr_sign_in(&call.issued, start)?)
}

pub(super) async fn qr_login_support(call: Call<'_>) -> HubResult<QrGrantSupport> {
    Ok(call.account()?.qr_grant_support().await?)
}

pub(super) async fn qr_login_grant(call: Call<'_>) -> HubResult<u64> {
    let account = call.account()?.clone();
    let start = if call.payload.is_empty() {
        QrGrantStart::Showing
    } else {
        QrGrantStart::Scanned(call.payload)
    };
    Ok(call.manager.qr_let_in(&account, start)?)
}

pub(super) async fn qr_login_check_code(call: Call<'_>, a: QrCheckCodeArgs) -> HubResult<()> {
    call.manager
        .qr_login_input(a.attempt, QrLoginInput::CheckCode(a.code));
    Ok(())
}

pub(super) async fn qr_login_verification_opened(
    call: Call<'_>,
    a: QrVerificationOpenedArgs,
) -> HubResult<()> {
    call.manager
        .qr_login_input(a.attempt, QrLoginInput::VerificationOpened(a.opened));
    Ok(())
}

pub(super) async fn qr_login_cancel(call: Call<'_>, a: QrAttemptArgs) -> HubResult<()> {
    call.manager.cancel_qr_login(a.attempt);
    Ok(())
}

pub(super) async fn sync_state(call: Call<'_>) -> HubResult<SyncStatusData> {
    let status = call.account()?.sync_state();
    Ok(status.unwrap_or(SyncStatusData::without_error(SyncState::Updating)))
}

pub(super) async fn retry_sync_now(call: Call<'_>) -> HubResult<()> {
    if let Some(session) = call.account()?.session() {
        session.sync.retry_now();
    }
    Ok(())
}

pub(super) async fn catch_up_other_accounts(call: Call<'_>) -> HubResult<()> {
    call.manager.catch_up_behind().await;
    Ok(())
}

pub(super) async fn refresh_tokens_ahead(call: Call<'_>) -> HubResult<()> {
    call.manager.refresh_tokens_ahead();
    Ok(())
}

pub(super) async fn land_refreshes_before_quitting(_call: Call<'_>) -> HubResult<()> {
    meteor_net::land_refreshes_before_quitting().await;
    Ok(())
}

pub(super) async fn list_accounts(call: Call<'_>) -> HubResult<AccountsData> {
    Ok(call.manager.list_accounts().await)
}

pub(super) async fn chat_background_dir(call: Call<'_>) -> HubResult<String> {
    Ok(call.account()?.chat_background_dir().await?)
}

pub(super) async fn switch_account(call: Call<'_>, a: AccountArgs) -> HubResult<()> {
    let manager = call.manager;
    Ok(manager.switch_account(&call.issued, &a.account_id).await?)
}

pub(super) async fn remove_account(call: Call<'_>, a: AccountArgs) -> HubResult<()> {
    let manager = call.manager;
    Ok(manager.remove_account(&call.issued, &a.account_id).await?)
}

pub(super) async fn keep_composer_drafts(
    call: Call<'_>,
    a: KeepComposerDraftsArgs,
) -> HubResult<()> {
    let mut drafts = Vec::with_capacity(a.drafts.len());
    for draft in a.drafts {
        drafts.push(LeftDraft {
            room_id: room_id(&draft.room_id)?,
            thread: optional_event_id(draft.thread_root_event_id.as_deref())?,
            slot: draft.slot,
            draft: draft.draft,
        });
    }
    Ok(call.manager.keep_left_drafts(&a.account_id, drafts).await?)
}

pub(super) async fn set_hide_unknown_events(
    call: Call<'_>,
    a: HideUnknownEventsArgs,
) -> HubResult<()> {
    call.manager.settings().set_hide_unknown_events(a.hide);
    Ok(())
}

pub(super) async fn set_send_read_receipts(
    call: Call<'_>,
    a: SendReadReceiptsArgs,
) -> HubResult<()> {
    call.manager.settings().set_send_read_receipts(a.send);
    Ok(())
}

pub(super) async fn set_notification_switches(
    call: Call<'_>,
    a: NotificationSwitchesArgs,
) -> HubResult<()> {
    call.manager
        .settings()
        .set_notification_switches(NotificationSwitches {
            enabled: a.enabled,
            mentions_only: a.mentions_only,
        });
    Ok(())
}

pub(super) async fn set_notification_locales(
    _call: Call<'_>,
    a: NotificationLocalesArgs,
) -> HubResult<()> {
    meteor_matrix::notify::set_system_locales(&a.locales);
    Ok(())
}

pub(super) async fn login(call: Call<'_>, a: LoginArgs) -> HubResult<()> {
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
    Ok(())
}

pub(super) async fn configure_storage(call: Call<'_>, a: StorageArgs) -> HubResult<()> {
    // Before anything is restored, so the first timelines and previews
    // already follow them.
    let settings = call.manager.settings();
    settings.set_hide_unknown_events(a.hide_unknown_events);
    settings.set_send_read_receipts(a.send_read_receipts);
    call.manager.configure(PathBuf::from(a.data_dir)).await;
    Ok(())
}

#[cfg(test)]
#[path = "session_tests.rs"]
mod tests;
