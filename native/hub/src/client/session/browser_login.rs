//! Logins that finish in a browser, through OAuth 2.0 or, on servers without
//! it, the older `m.login.sso` redirect. An attempt waits in the registry as a
//! [`PendingBrowserLogin`] until the browser comes back, on desktop through
//! the loopback server of [`login_callback`] and on mobile through the webview
//! that intercepts the redirect. Each attempt has an ID: Dart aborts or
//! completes only the attempt it means, and an answer for one that was
//! replaced in the meantime reaches nothing.
//!
//! Once the browser is back the attempt is exchanged for a session, over the
//! network and without [`SESSION_SWITCH`], and Dart hears that it can't be
//! cancelled any more. Only an abort that crossed that news, or whatever
//! replaced the session or the attempt meanwhile, still keeps the result from
//! being installed.

use super::{
    AccountDir, MAIN_PROCESS_LOCK_HOLDER, SESSION_SWITCH, app_data_dir, check_issuing_session,
    device_display_name, ensure_data_path_at, ensure_sliding_sync_supported,
    finish_layout_migration, install_session_persistence_at, layout, main_app_client_builder,
    password_login_client_builder, remove_stored_session_at, start_new_account,
    start_password_account,
};
use crate::client::session::{
    login_callback,
    registry::{self, BrowserLoginFlow, PendingBrowserLogin, inheriting_session},
};
use crate::dto::{BrowserLoginPage, BrowserLoginUrl, LoginResponse};
use crate::error::{ErrorCode, HubError, HubResult, categorize_login};
use crate::ffi::events;
use matrix_sdk::{
    Client,
    authentication::oauth::{
        ClientRegistrationData, CsrfToken,
        registration::{ApplicationType, ClientMetadata, Localized, OAuthGrantType},
    },
    reqwest,
    ruma::{OwnedMxcUri, serde::Raw},
};
use std::sync::Arc;
use tokio::net::TcpListener;
use tokio_util::sync::CancellationToken;

/// Starts an OAuth login to an account of its own directory, which like a
/// password login only replaces the running account once it succeeds. `page`
/// is what the browser shows when it comes back.
pub async fn oauth_login(
    server_name_or_url: String,
    expected_user_id: Option<String>,
    page: BrowserLoginPage,
) -> HubResult<BrowserLoginUrl> {
    let _switch = SESSION_SWITCH.lock().await;
    let dir = new_login_dir().await?;
    let started = start_oauth_login(server_name_or_url, &dir, expected_user_id, page).await;
    if started.is_err() {
        remove_stored_session_at(dir.path().to_path_buf()).await;
    }
    started
}

/// Starts a login through a server's `m.login.sso` redirect, at identity
/// provider `idp_id` if the server offers a choice. Otherwise it goes like
/// [`oauth_login`].
pub async fn sso_login(
    server_name_or_url: String,
    idp_id: Option<String>,
    expected_user_id: Option<String>,
    page: BrowserLoginPage,
) -> HubResult<BrowserLoginUrl> {
    let _switch = SESSION_SWITCH.lock().await;
    let dir = new_login_dir().await?;
    let started = start_sso_login(server_name_or_url, idp_id, &dir, expected_user_id, page).await;
    if started.is_err() {
        remove_stored_session_at(dir.path().to_path_buf()).await;
    }
    started
}

/// Where a new attempt signs in to, once it took the place of the one before.
/// The caller holds [`SESSION_SWITCH`].
async fn new_login_dir() -> HubResult<AccountDir> {
    check_issuing_session()?;
    finish_layout_migration().await?;
    discard_pending_browser_login().await;
    Ok(layout::new_login_dir(&app_data_dir()))
}

async fn start_oauth_login(
    server_name_or_url: String,
    dir: &AccountDir,
    expected_user_id: Option<String>,
    page: BrowserLoginPage,
) -> HubResult<BrowserLoginUrl> {
    let data_path =
        ensure_data_path_at(dir.path()).map_err(|e| HubError::new(ErrorCode::Unknown, e))?;
    let client = main_app_client_builder(&data_path)
        .server_name_or_homeserver_url(&server_name_or_url)
        .build()
        .await
        .map(Arc::new)
        .map_err(|e| HubError::sdk("Failed to build client", &e))?;
    ensure_sliding_sync_supported(&client).await?;
    install_session_persistence_at(&client, dir.path().to_path_buf(), MAIN_PROCESS_LOCK_HOLDER)
        .await?;

    let (redirect_uri, listener) = bind_redirect().await?;
    let auth_data = client
        .oauth()
        .login(
            redirect_uri.clone(),
            None,
            Some(client_registration(&redirect_uri)?),
            None,
        )
        .build()
        .await
        .map_err(|e| HubError::sdk("Failed to start OAuth login", &e))?;

    let pending = PendingBrowserLogin {
        id: registry::next_browser_login_id(),
        flow: BrowserLoginFlow::OAuth,
        client,
        dir: dir.path().to_path_buf(),
        expected_user_id,
        state: auth_data.state,
        cancel: CancellationToken::new(),
    };
    Ok(wait_for_browser(
        pending,
        listener,
        redirect_uri,
        page,
        auth_data.url.to_string(),
    ))
}

async fn start_sso_login(
    server_name_or_url: String,
    idp_id: Option<String>,
    dir: &AccountDir,
    expected_user_id: Option<String>,
    page: BrowserLoginPage,
) -> HubResult<BrowserLoginUrl> {
    let data_path =
        ensure_data_path_at(dir.path()).map_err(|e| HubError::new(ErrorCode::Unknown, e))?;
    // Like a password login, this one must not end up with a refresh token.
    let client = password_login_client_builder(&data_path)
        .server_name_or_homeserver_url(&server_name_or_url)
        .build()
        .await
        .map(Arc::new)
        .map_err(|e| HubError::sdk("Failed to build client", &e))?;
    ensure_sliding_sync_supported(&client).await?;

    let (redirect_uri, listener) = bind_redirect().await?;
    // The server keeps the query of the URL it redirects to, and `m.login.sso`
    // has no state of its own to tell this attempt's redirect by.
    let state = CsrfToken::new_random();
    let mut return_url = redirect_uri.clone();
    return_url
        .query_pairs_mut()
        .append_pair("state", state.secret());
    let auth_url = client
        .matrix_auth()
        .get_sso_login_url(return_url.as_str(), idp_id.as_deref())
        .await
        .map_err(|e| HubError::sdk("Failed to start SSO login", &e))?;

    let pending = PendingBrowserLogin {
        id: registry::next_browser_login_id(),
        flow: BrowserLoginFlow::LegacySso,
        client,
        dir: dir.path().to_path_buf(),
        expected_user_id,
        state,
        cancel: CancellationToken::new(),
    };
    Ok(wait_for_browser(
        pending,
        listener,
        redirect_uri,
        page,
        auth_url,
    ))
}

/// Makes `pending` the attempt waiting for the browser.
fn wait_for_browser(
    pending: PendingBrowserLogin,
    listener: Option<TcpListener>,
    redirect_uri: url::Url,
    page: BrowserLoginPage,
    auth_url: String,
) -> BrowserLoginUrl {
    let attempt = pending.id;
    let webview_redirect = IS_MOBILE.then(|| redirect_uri.to_string());
    if let Some(listener) = listener {
        spawn_callback_server(
            attempt,
            listener,
            redirect_uri,
            pending.state.secret().clone(),
            page,
            pending.cancel.clone(),
        );
    }
    registry::set_pending_browser_login(pending);
    BrowserLoginUrl {
        attempt,
        auth_url,
        redirect_uri: webview_redirect,
    }
}

const IS_MOBILE: bool = cfg!(any(target_os = "android", target_os = "ios"));

/// The redirect URI of a new attempt, and on desktop the listener behind it.
/// On mobile the webview intercepts the redirect, so only the port is needed:
/// the listener goes right away and nothing ever connects to it.
async fn bind_redirect() -> HubResult<(url::Url, Option<TcpListener>)> {
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .map_err(|e| HubError::sdk("Failed to start redirect server", &e))?;
    let port = listener
        .local_addr()
        .map_err(|e| HubError::sdk("Failed to get redirect port", &e))?
        .port();
    let uri = url::Url::parse(&format!("http://127.0.0.1:{port}/callback"))
        .map_err(|e| HubError::sdk("Failed to parse redirect URI", &e))?;
    Ok((uri, (!IS_MOBILE).then_some(listener)))
}

fn client_registration(redirect_uri: &url::Url) -> HubResult<ClientRegistrationData> {
    let client_uri = url::Url::parse("https://github.com/meteor")
        .map_err(|e| HubError::sdk("Failed to parse client URI", &e))?;

    // RFC 8252 §7.3: loopback redirect URIs are registered without a port,
    // and the authorization server must accept any port at authorization time.
    // Some servers reject registration if a port is given.
    let mut registered_redirect_uri = redirect_uri.clone();
    let _ = registered_redirect_uri.set_port(None);

    let metadata = ClientMetadata {
        application_type: ApplicationType::Native,
        grant_types: vec![OAuthGrantType::AuthorizationCode {
            redirect_uris: vec![registered_redirect_uri],
        }],
        client_uri: Localized::new(client_uri, []),
        client_name: Some(Localized::new("Meteor".to_string(), [])),
        logo_uri: None,
        policy_uri: None,
        tos_uri: None,
    };
    Raw::new(&metadata)
        .map(ClientRegistrationData::from)
        .map_err(|e| HubError::sdk("Failed to serialize client metadata", &e))
}

/// Not one of the session's tasks: completing the login ends that session,
/// which waits for all of those. The completion is a task of its own, as the
/// server may stop before it has ended. The next attempt releases the port if
/// the browser never asked how this one went.
fn spawn_callback_server(
    attempt: u64,
    listener: TcpListener,
    redirect_uri: url::Url,
    state: String,
    page: BrowserLoginPage,
    cancel: CancellationToken,
) {
    let release = CancellationToken::new();
    registry::replace_callback_server_release(release.clone());
    tokio::spawn(inheriting_session(async move {
        let finish = |url| {
            let completing = tokio::spawn(inheriting_session(complete_browser_login(attempt, url)));
            async move { completing.await.ok().flatten() }
        };
        let served =
            login_callback::serve(listener, redirect_uri, state, page, cancel, release, finish)
                .await;
        if let Err(error) = served {
            fail_browser_login(
                attempt,
                HubError::sdk("The redirect server stopped", &error),
            )
            .await;
        }
    }));
}

/// Finishes login `attempt` with the redirect the browser came back with.
/// `None` when the attempt was discarded in the meantime, and nobody is
/// waiting for its outcome any more.
pub(super) async fn complete_browser_login(attempt: u64, url: url::Url) -> Option<HubResult<()>> {
    let pending = match begin_redeeming(attempt, &url).await? {
        Ok(pending) => pending,
        Err(error) => return Some(Err(error)),
    };
    let redeemed = redeem(&pending, url).await;

    let switch = SESSION_SWITCH.lock().await;
    if !registry::take_redeeming_browser_login(attempt) || check_issuing_session().is_err() {
        drop(switch);
        drop_redeemed_login(pending, redeemed.is_ok()).await;
        // For a page still showing this attempt when the session changed.
        report_browser_login(
            attempt,
            Err(HubError::new(
                ErrorCode::LoginCancelled,
                "The login was replaced while it finished",
            )),
        );
        return None;
    }
    let result = match redeemed {
        Ok(()) => install_redeemed_login(pending).await,
        Err(error) => {
            discard_unfinished_login(pending).await;
            Err(error)
        }
    };
    report_browser_login(attempt, result.clone());
    Some(result)
}

/// Takes the attempt `url` came back for out of the registry, unless it is
/// gone (`None`) or `url` isn't its redirect.
async fn begin_redeeming(attempt: u64, url: &url::Url) -> Option<HubResult<PendingBrowserLogin>> {
    let _switch = SESSION_SWITCH.lock().await;
    let pending = registry::take_pending_browser_login(attempt)?;
    // Whatever replaced the session this login waited in reports for itself.
    if check_issuing_session().is_err() {
        discard_unfinished_login(pending).await;
        return None;
    }
    if !login_callback::carries_state(url, pending.state.secret()) {
        discard_unfinished_login(pending).await;
        let error = invalid_redirect();
        report_browser_login(attempt, Err(error.clone()));
        return Some(Err(error));
    }
    registry::set_redeeming_browser_login(attempt);
    events::browser_login_finishing(attempt);
    Some(Ok(pending))
}

async fn redeem(pending: &PendingBrowserLogin, url: url::Url) -> HubResult<()> {
    match pending.flow {
        BrowserLoginFlow::OAuth => {
            pending
                .client
                .oauth()
                .finish_login(url.into())
                .await
                .map_err(|e| HubError::sdk("OAuth login failed", &e))?;
            name_oauth_device(&pending.client).await;
            Ok(())
        }
        BrowserLoginFlow::LegacySso => pending
            .client
            .matrix_auth()
            .login_with_sso_callback(url.into())
            .map_err(|_| invalid_redirect())?
            .initial_device_display_name(&device_display_name())
            .send()
            .await
            .map(|_| ())
            .map_err(|e| refused_sso_login(&e)),
    }
}

/// The caller holds [`SESSION_SWITCH`].
async fn install_redeemed_login(pending: PendingBrowserLogin) -> HubResult<()> {
    let PendingBrowserLogin {
        flow,
        client,
        dir,
        expected_user_id,
        ..
    } = pending;
    match flow {
        BrowserLoginFlow::OAuth => {
            start_new_account(client, AccountDir::at(dir), expected_user_id).await
        }
        BrowserLoginFlow::LegacySso => {
            start_password_account(client, AccountDir::at(dir), expected_user_id).await
        }
    }
}

/// Ends a login nobody wants any more, which leaves no session behind on the
/// server if the exchange got that far.
async fn drop_redeemed_login(pending: PendingBrowserLogin, has_session: bool) {
    if has_session && let Err(error) = pending.client.logout().await {
        eprintln!("meteor: ending the session of a dropped login failed: {error}");
    }
    let _switch = SESSION_SWITCH.lock().await;
    discard_unfinished_login(pending).await;
}

/// No password went into this login, so a refusal is no matter of a wrong one.
fn refused_sso_login(error: &matrix_sdk::Error) -> HubError {
    let code = match categorize_login(error) {
        ErrorCode::IncorrectPassword => ErrorCode::Forbidden,
        code => code,
    };
    HubError {
        code,
        ..HubError::sdk("SSO login failed", error)
    }
}

/// OAuth has no initial device name; the authorization server names the
/// device after the client, if at all. A failed rename leaves that name and
/// must not fail the login.
async fn name_oauth_device(client: &Client) {
    if let Some(device_id) = client.device_id()
        && let Err(error) = client
            .rename_device(device_id, &device_display_name())
            .await
    {
        eprintln!("meteor: naming the new OAuth session failed: {error}");
    }
}

/// Ends login `attempt` with `error`, unless it was discarded already.
pub(super) async fn fail_browser_login(attempt: u64, error: HubError) {
    let _switch = SESSION_SWITCH.lock().await;
    if let Some(pending) = registry::take_pending_browser_login(attempt) {
        discard_unfinished_login(pending).await;
        report_browser_login(attempt, Err(error));
    }
}

fn report_browser_login(attempt: u64, result: HubResult<()>) {
    events::login_completed(
        &LoginResponse {
            success: result.is_ok(),
            error: result.err(),
        },
        Some(attempt),
    );
}

fn invalid_redirect() -> HubError {
    HubError::invalid("Invalid redirect from browser")
}

/// The webview's way back. A redirect of an attempt that is gone is ignored
/// like one reaching a closed port on desktop.
pub async fn oauth_complete_from_redirect(attempt: u64, redirect_url: String) {
    match url::Url::parse(&redirect_url) {
        Ok(url) => {
            complete_browser_login(attempt, url).await;
        }
        Err(e) => {
            let error = HubError::invalid(format!("Failed to parse redirect URL: {e}"));
            fail_browser_login(attempt, error).await;
        }
    }
}

/// Holding [`SESSION_SWITCH`] means a redirect already on its way either
/// finished first or finds the attempt gone. An attempt being exchanged is
/// dropped when the exchange ends.
pub async fn oauth_abort_login(attempt: u64) {
    let _switch = SESSION_SWITCH.lock().await;
    registry::take_redeeming_browser_login(attempt);
    if let Some(pending) = registry::take_pending_browser_login(attempt) {
        let _ = pending.client.oauth().abort_login(&pending.state).await;
        discard_unfinished_login(pending).await;
    }
}

/// Drops the login waiting for the browser, if any, with the account
/// directory it was going to sign in to, and the one being exchanged. The
/// caller holds [`SESSION_SWITCH`].
pub(super) async fn discard_pending_browser_login() {
    registry::forget_redeeming_browser_login();
    if let Some(pending) = registry::take_any_pending_browser_login() {
        discard_unfinished_login(pending).await;
    }
}

/// The caller holds [`SESSION_SWITCH`], which a redirect already on its way
/// waits for before it finds out that its login is gone.
async fn discard_unfinished_login(pending: PendingBrowserLogin) {
    let PendingBrowserLogin {
        client,
        dir,
        cancel,
        ..
    } = pending;
    cancel.cancel();
    drop(client);
    remove_stored_session_at(dir).await;
}

const MAX_PROVIDER_ICON_BYTES: usize = 1 << 20;

/// The icon of an identity provider. There is no account to fetch it with yet,
/// so this goes through the unauthenticated media API, which not every server
/// still answers. `None` when there is nothing to show.
pub async fn sso_provider_icon(homeserver_url: String, mxc_uri: String) -> Option<Vec<u8>> {
    let (server, media_id) = OwnedMxcUri::from(mxc_uri)
        .parts()
        .ok()
        .map(|(server, id)| (server.to_string(), id.to_owned()))?;
    let mut url = url::Url::parse(&homeserver_url).ok()?;
    url.path_segments_mut()
        .ok()?
        .pop_if_empty()
        .extend(["_matrix", "media", "v3", "download", &server, &media_id]);
    let mut response = reqwest::get(url).await.ok()?.error_for_status().ok()?;
    if response
        .content_length()
        .is_some_and(|length| length > MAX_PROVIDER_ICON_BYTES as u64)
    {
        return None;
    }
    let mut icon = Vec::new();
    while let Some(chunk) = response.chunk().await.ok()? {
        if icon.len() + chunk.len() > MAX_PROVIDER_ICON_BYTES {
            return None;
        }
        icon.extend_from_slice(&chunk);
    }
    Some(icon)
}
