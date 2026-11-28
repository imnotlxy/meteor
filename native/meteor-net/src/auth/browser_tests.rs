//! Browser logins against a server that goes as far as handing out the
//! authorization URL: what happens to an attempt that was given up, replaced
//! or answered with something else than it asked for.

use super::{
    APP_REDIRECT_URI, BrowserLoginHost, BrowserLogins, Installing, OAuthIntent, System, WayBack,
    WaysBack, app_redirect_uri, oauth::CLIENT_URI, sso_provider_icon,
};
use crate::{
    auth::LoggedIn,
    session::StoredAuthSession,
    testing::{HeldAnswers, Requests, Route, plain_http_server, scripted_server},
};
use meteor_dto::{BrowserLoginPage, BrowserLoginUrl, ErrorCode, HubError, HubResult};
use serde_json::{Value, json};
use std::sync::{
    Arc, Mutex, MutexGuard, OnceLock,
    atomic::{AtomicBool, AtomicU64, Ordering},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    task::JoinHandle,
};
use url::Url;

fn page() -> BrowserLoginPage {
    BrowserLoginPage {
        finishing_title: "Almost there".to_owned(),
        success_title: "Signed in".to_owned(),
        success_message: "Close this tab".to_owned(),
        failure_title: "Not signed in".to_owned(),
        failure_message: "Try again".to_owned(),
    }
}

#[derive(Default)]
struct Host {
    finishing: Mutex<Vec<u64>>,
    installed: Mutex<Vec<(LoggedIn, Option<String>)>>,
    reports: Mutex<Vec<(u64, HubResult<()>)>>,
    session_replaced: AtomicBool,
    refuses_logins: AtomicBool,
    /// The session logins are accepted from.
    session: AtomicU64,
    /// What every install was told an attempt started in.
    install_sessions: Mutex<Vec<u64>>,
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl BrowserLoginHost for Host {
    fn finishing(&self, attempt: u64) {
        locked(&self.finishing).push(attempt);
    }

    fn accepts_logins(&self, started_in: u64) -> bool {
        !self.session_replaced.load(Ordering::SeqCst)
            && started_in == self.session.load(Ordering::SeqCst)
    }

    fn install(
        &self,
        login: LoggedIn,
        expected_user_id: Option<String>,
        started_in: u64,
    ) -> Installing<'_> {
        locked(&self.install_sessions).push(started_in);
        if self.refuses_logins.load(Ordering::SeqCst) {
            return Box::pin(async { Err(HubError::invalid("Not the expected user")) });
        }
        locked(&self.installed).push((login, expected_user_id));
        Box::pin(async { Ok(()) })
    }

    fn report(&self, attempt: u64, result: HubResult<()>) {
        locked(&self.reports).push((attempt, result));
    }
}

fn logins() -> (Arc<Host>, Arc<BrowserLogins>) {
    logins_on(System::Desktop)
}

/// Logins that an authentication session brings back, whichever kind they
/// are of.
fn session_logins() -> (Arc<Host>, Arc<BrowserLogins>) {
    logins_on(System::Ios)
}

fn logins_on(system: System) -> (Arc<Host>, Arc<BrowserLogins>) {
    let host = Arc::new(Host::default());
    let logins = BrowserLogins::coming_back(host.clone(), WaysBack::of(system));
    (host, logins)
}

fn versions() -> Route {
    Route::ok(json!({
        "versions": ["v1.15"],
        "unstable_features": { "org.matrix.simplified_msc3575": true },
    }))
}

fn not_here() -> Route {
    Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }),
    )
}

/// Answers what starting an OAuth login takes. Token requests fail, so that a
/// redirect that gets through shows in the log.
async fn oauth_server() -> (String, Requests) {
    scripted_oauth_server(|| {
        Route::with_status("400 Bad Request", json!({ "error": "invalid_grant" }))
    })
    .await
}

/// A server whose token endpoint hands out a session.
async fn oauth_server_with_tokens() -> (String, Requests) {
    scripted_oauth_server(issued_tokens).await
}

async fn scripted_oauth_server(
    token_answer: impl Fn() -> Route + Send + Sync + 'static,
) -> (String, Requests) {
    oauth_server_answering(move |line| line.contains("/oauth2/token").then(&token_answer)).await
}

/// A server that hands out a session, and answers what `special` has an
/// answer to its own way.
async fn oauth_server_except(
    special: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> (String, Requests) {
    oauth_server_answering(move |line| {
        special(line).or_else(|| line.contains("/oauth2/token").then(issued_tokens))
    })
    .await
}

fn issued_tokens() -> Route {
    Route::ok(json!({
        "access_token": "access",
        "refresh_token": "refresh",
        "token_type": "Bearer",
        "expires_in": 3600,
    }))
}

async fn oauth_server_answering(
    special: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> (String, Requests) {
    oauth_server_prompting(&[], special).await
}

/// A server that hands out a session and takes registrations.
async fn oauth_server_with_registration() -> (String, Requests) {
    oauth_server_prompting(&["create"], |line| {
        line.contains("/oauth2/token").then(issued_tokens)
    })
    .await
}

/// [`oauth_server_answering`], on a server that names `prompts` as the ones
/// it knows, if any.
async fn oauth_server_prompting(
    prompts: &'static [&'static str],
    special: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> (String, Requests) {
    oauth_server_naming(move || prompts, special).await
}

/// [`oauth_server_prompting`], asked for the prompts each time its metadata
/// is read.
async fn oauth_server_naming(
    prompts: impl Fn() -> &'static [&'static str] + Send + Sync + 'static,
    special: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
) -> (String, Requests) {
    let base: Arc<OnceLock<String>> = Arc::default();
    let own_base = base.clone();
    let (url, requests) = scripted_server(move |line, _, _| {
        let base = own_base.get().map_or("", String::as_str);
        if let Some(route) = special(line) {
            return route;
        }
        if line.contains("/_matrix/client/versions") {
            return versions();
        }
        if line.contains("auth_metadata") {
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
            let prompts = prompts();
            if !prompts.is_empty() {
                metadata["prompt_values_supported"] = json!(prompts);
            }
            return Route::ok(metadata);
        }
        if line.contains("/oauth2/registration") {
            return Route::with_status("201 Created", json!({ "client_id": "meteor" }));
        }
        if line.contains("/oauth2/revoke") {
            return Route::ok(json!({}));
        }
        if line.contains("/account/whoami") {
            return Route::ok(json!({ "user_id": "@me:localhost", "device_id": "DEVICE" }));
        }
        if line.starts_with("PUT") && line.contains("/devices/") {
            return Route::ok(json!({}));
        }
        not_here()
    })
    .await;
    let _ = base.set(url.clone());
    (url, requests)
}

async fn started_login(logins: &Arc<BrowserLogins>, homeserver: &str) -> BrowserLoginUrl {
    match logins
        .start_oauth(homeserver, OAuthIntent::SignIn, None, page(), 0)
        .await
    {
        Ok(url) => url,
        Err(error) => panic!("starting the login failed: {error:?}"),
    }
}

fn parsed(url: &str) -> Url {
    match Url::parse(url) {
        Ok(url) => url,
        Err(error) => panic!("{url}: {error}"),
    }
}

fn query_value(url: &Url, name: &str) -> String {
    match query_values(url, name).as_slice() {
        [value] => value.clone(),
        values => panic!("{url} has {} of {name}", values.len()),
    }
}

fn query_values(url: &Url, name: &str) -> Vec<String> {
    url.query_pairs()
        .filter(|(key, _)| key == name)
        .map(|(_, value)| value.into_owned())
        .collect()
}

/// Where the browser would be sent back to for `login`, with `query`.
fn redirect_of(login: &BrowserLoginUrl, query: &str) -> Url {
    let auth_url = parsed(&login.auth_url);
    parsed(&format!(
        "{}?state={}&{query}",
        query_value(&auth_url, "redirect_uri"),
        query_value(&auth_url, "state"),
    ))
}

/// Brings `login` back from the browser, up to the request held by `held`.
async fn begin_exchange(
    logins: &Arc<BrowserLogins>,
    attempt: u64,
    redirect: Url,
    held: &HeldAnswers,
) -> JoinHandle<Option<HubResult<()>>> {
    let completing = logins.clone();
    let exchange = tokio::spawn(async move { completing.complete(attempt, redirect).await });
    held.until_arrived().await;
    exchange
}

async fn outcome_of(exchange: JoinHandle<Option<HubResult<()>>>) -> Option<HubResult<()>> {
    match exchange.await {
        Ok(outcome) => outcome,
        Err(error) => panic!("the exchange panicked: {error}"),
    }
}

async fn can_connect(url: &Url) -> bool {
    let (Some(host), Some(port)) = (url.host_str(), url.port()) else {
        panic!("{url} has no address");
    };
    TcpStream::connect((host, port)).await.is_ok()
}

fn error_code(outcome: Option<HubResult<()>>) -> Option<ErrorCode> {
    outcome.and_then(Result::err).map(|error| error.code)
}

#[tokio::test]
async fn a_finished_oauth_login_is_installed_as_what_it_is() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server_with_tokens().await;
    let login = match logins
        .start_oauth(
            &homeserver,
            OAuthIntent::SignIn,
            Some("@me:localhost".to_owned()),
            page(),
            0,
        )
        .await
    {
        Ok(login) => login,
        Err(error) => panic!("{error:?}"),
    };
    let auth_url = parsed(&login.auth_url);
    let scope = query_value(&auth_url, "scope");
    let Some(device_id) = scope
        .split(' ')
        .find_map(|scope| scope.strip_prefix("urn:matrix:org.matrix.msc2967.client:device:"))
    else {
        panic!("no device in {scope}");
    };
    assert!(scope.contains("urn:matrix:org.matrix.msc2967.client:api:*"));
    assert_eq!(query_value(&auth_url, "code_challenge_method"), "S256");

    let outcome = logins
        .complete(login.attempt, redirect_of(&login, "code=the-code"))
        .await;

    assert_eq!(outcome, Some(Ok(())));
    let installed = locked(&host.installed);
    let [(logged_in, expected_user_id)] = installed.as_slice() else {
        panic!("installed {} logins", installed.len());
    };
    assert_eq!(expected_user_id.as_deref(), Some("@me:localhost"));
    let StoredAuthSession::OAuth { client_id, .. } = &logged_in.session else {
        panic!("{:?}", logged_in.session);
    };
    assert_eq!(client_id, "meteor");
    assert_eq!(logged_in.session.meta().user_id, "@me:localhost");
    assert_eq!(logged_in.session.meta().device_id.as_str(), device_id);
    assert_eq!(logged_in.session.tokens().access_token, "access");
    assert_eq!(
        logged_in.session.tokens().refresh_token.as_deref(),
        Some("refresh")
    );
    let Some(exchange) = requests.text_body("/oauth2/token") else {
        panic!("no token request");
    };
    assert!(exchange.contains("code=the-code"), "{exchange}");
    assert!(exchange.contains("code_verifier="), "{exchange}");
    assert_eq!(
        requests
            .json_body("/devices/")
            .map(|body| body["display_name"].clone()),
        Some(json!(crate::auth::device_display_name()))
    );
    let reports = locked(&host.reports);
    assert!(matches!(reports.as_slice(), [(_, Ok(()))]));
}

#[tokio::test]
async fn creating_an_account_starts_at_the_registration_and_ends_as_a_login() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server_with_registration().await;
    let started = logins
        .start_oauth(&homeserver, OAuthIntent::CreateAccount, None, page(), 0)
        .await;
    let login = match started {
        Ok(login) => login,
        Err(error) => panic!("{error:?}"),
    };
    let auth_url = parsed(&login.auth_url);
    assert_eq!(query_value(&auth_url, "prompt"), "create");
    assert_eq!(query_value(&auth_url, "response_type"), "code");
    assert_eq!(query_value(&auth_url, "code_challenge_method"), "S256");
    let scope = query_value(&auth_url, "scope");
    assert!(scope.contains("urn:matrix:org.matrix.msc2967.client:api:*"));
    assert!(scope.contains("urn:matrix:org.matrix.msc2967.client:device:"));

    let outcome = logins
        .complete(login.attempt, redirect_of(&login, "code=the-code"))
        .await;

    assert_eq!(outcome, Some(Ok(())));
    let installed = locked(&host.installed);
    let [(logged_in, None)] = installed.as_slice() else {
        panic!("installed {} logins", installed.len());
    };
    assert_eq!(logged_in.session.meta().user_id, "@me:localhost");
    assert!(matches!(logged_in.session, StoredAuthSession::OAuth { .. }));
    assert_eq!(requests.count("/oauth2/token"), 1);
}

#[tokio::test]
async fn an_account_created_in_a_session_comes_back_to_the_scheme_of_the_app() {
    let (_, logins) = session_logins();
    let (homeserver, _) = oauth_server_with_registration().await;

    let started = logins
        .start_oauth(&homeserver, OAuthIntent::CreateAccount, None, page(), 0)
        .await;

    let login = match started {
        Ok(login) => login,
        Err(error) => panic!("{error:?}"),
    };
    let auth_url = parsed(&login.auth_url);
    assert_eq!(query_value(&auth_url, "prompt"), "create");
    assert_eq!(query_value(&auth_url, "redirect_uri"), APP_REDIRECT_URI);
    assert_eq!(login.redirect_uri.as_deref(), Some(APP_REDIRECT_URI));
    logins.abort(login.attempt);
}

#[tokio::test]
async fn signing_in_where_accounts_can_be_created_asks_for_no_registration() {
    let (_, logins) = logins();
    let (homeserver, _) = oauth_server_with_registration().await;

    let login = started_login(&logins, &homeserver).await;

    assert_eq!(
        query_values(&parsed(&login.auth_url), "prompt"),
        Vec::<String>::new()
    );
    logins.abort(login.attempt);
}

/// Such a server would show its login, to a user who came for an account.
#[tokio::test]
async fn no_account_is_created_where_the_server_does_not_say_it_registers() {
    for prompts in [&[][..], &["login", "consent"][..]] {
        let (host, logins) = logins();
        let (homeserver, requests) = oauth_server_prompting(prompts, |_| None).await;

        let started = logins
            .start_oauth(&homeserver, OAuthIntent::CreateAccount, None, page(), 0)
            .await;

        assert_eq!(
            started.err().map(|error| error.code),
            Some(ErrorCode::Unknown),
            "{prompts:?}"
        );
        assert!(!requests.has("/oauth2/registration"), "{prompts:?}");
        assert!(locked(&host.reports).is_empty());
    }
}

/// The login page may have asked before the server closed its registration.
#[tokio::test]
async fn a_registration_closed_since_the_server_was_asked_creates_no_account() -> HubResult<()> {
    let (host, logins) = logins();
    let closed = Arc::new(AtomicBool::new(false));
    let is_closed = closed.clone();
    let (homeserver, requests) = oauth_server_naming(
        move || {
            if is_closed.load(Ordering::SeqCst) {
                &[]
            } else {
                &["create"]
            }
        },
        |_| None,
    )
    .await;
    assert!(
        crate::probe_login_types(&homeserver)
            .await?
            .supports_registration
    );
    let read_before = requests.count("auth_metadata");

    closed.store(true, Ordering::SeqCst);
    let started = logins
        .start_oauth(&homeserver, OAuthIntent::CreateAccount, None, page(), 0)
        .await;

    assert_eq!(
        started.err().map(|error| error.code),
        Some(ErrorCode::Unknown)
    );
    assert!(requests.count("auth_metadata") > read_before);
    assert!(!requests.has("/oauth2/registration"));
    assert!(locked(&host.reports).is_empty());
    Ok(())
}

/// RFC 8252 §7.3: the port of a loopback redirect is no part of what a client
/// registers.
#[tokio::test]
async fn the_registration_names_no_port() {
    let (_, logins) = logins();
    let (homeserver, requests) = oauth_server().await;

    let login = started_login(&logins, &homeserver).await;

    let Some(body) = requests.json_body("/oauth2/registration") else {
        panic!("no registration");
    };
    assert_eq!(body["redirect_uris"], json!(["http://127.0.0.1/callback"]));
    assert_eq!(body["token_endpoint_auth_method"], "none");
    assert_eq!(body["application_type"], "native");
    assert_eq!(body["client_name"], "Meteor");
    let redirect = redirect_of(&login, "code=code");
    assert!(redirect.port().is_some(), "{redirect}");
    assert_eq!(login.redirect_uri, None);
    assert_eq!(login.redirect_state, None);
    logins.abort(login.attempt);
}

/// RFC 8252 §7.1: an authentication session comes back to a scheme of the
/// app's own, which is what gets registered, asked for and exchanged, and no
/// port waits for a browser that never connects to one.
#[tokio::test]
async fn a_session_login_comes_back_to_the_scheme_of_the_app() {
    let (host, logins) = session_logins();
    let (homeserver, requests) = oauth_server_with_tokens().await;

    let login = started_login(&logins, &homeserver).await;

    assert_eq!(login.redirect_uri.as_deref(), Some(APP_REDIRECT_URI));
    let Some(registration) = requests.json_body("/oauth2/registration") else {
        panic!("no registration");
    };
    assert_eq!(registration["redirect_uris"], json!([APP_REDIRECT_URI]));
    assert_eq!(registration["application_type"], "native");
    assert_eq!(
        registration["client_uri"],
        "https://github.com/imnotlxy/meteor"
    );
    let auth_url = parsed(&login.auth_url);
    assert_eq!(query_value(&auth_url, "redirect_uri"), APP_REDIRECT_URI);
    assert_eq!(
        login.redirect_state.as_deref(),
        Some(query_value(&auth_url, "state").as_str())
    );

    let redirect = redirect_of(&login, "code=the-code");
    logins
        .complete_from_redirect(login.attempt, redirect.as_str())
        .await;

    assert_eq!(locked(&host.installed).len(), 1);
    assert!(matches!(locked(&host.reports).as_slice(), [(_, Ok(()))]));
    let Some(exchange) = requests.text_body("/oauth2/token") else {
        panic!("no token request");
    };
    let asked_for: Vec<_> = url::form_urlencoded::parse(exchange.as_bytes())
        .filter(|(name, _)| name == "redirect_uri")
        .map(|(_, value)| value.into_owned())
        .collect();
    assert_eq!(asked_for, [APP_REDIRECT_URI]);
}

/// The authorization servers that take a scheme at all take the reverse of the
/// client URI's host, with whatever follows it.
#[test]
fn the_scheme_of_the_app_is_the_reverse_of_where_the_client_lives() {
    let redirect = parsed(APP_REDIRECT_URI);
    let client = parsed(CLIENT_URI);
    let Some(host) = client.host_str() else {
        panic!("{client} has no host");
    };
    let reversed_host: Vec<_> = host.split('.').rev().collect();
    let scheme: Vec<_> = redirect.scheme().split('.').collect();

    assert!(
        scheme.starts_with(&reversed_host),
        "{redirect} for {client}"
    );
    let Some(page) = client.path_segments() else {
        panic!("{client} has no path");
    };
    let named_by_the_page: Vec<_> = reversed_host.iter().copied().chain(page).collect();
    assert_eq!(scheme, named_by_the_page, "{redirect} for {client}");
    // RFC 8252 §7.1 and the registration both want the form with one slash.
    assert!(!redirect.has_authority(), "{redirect}");
    assert_eq!(redirect.query(), None);
}

/// The browser can only come back to a scheme Android knows to be Meteor's:
/// the manifest claims the one the app's build sets, and tells the app which.
#[test]
fn android_claims_the_scheme_of_the_app() {
    let manifest =
        include_str!("../../../../packages/meteor_files/android/src/main/AndroidManifest.xml");
    let build = include_str!("../../../../android/app/build.gradle.kts");
    let claimed: Vec<_> = manifest
        .split("android:scheme=\"")
        .skip(1)
        .filter_map(|rest| rest.split('"').next())
        .collect();
    let told: Vec<_> = manifest
        .split("android:name=\"cc.lxy.meteor.files.SIGN_IN_SCHEME\"")
        .skip(1)
        .filter_map(|rest| rest.split("android:value=\"").nth(1))
        .filter_map(|rest| rest.split('"').next())
        .collect();
    let set: Vec<_> = build
        .split("manifestPlaceholders[\"meteorSignInScheme\"] = \"")
        .skip(1)
        .filter_map(|rest| rest.split('"').next())
        .collect();

    assert_eq!(claimed, ["${meteorSignInScheme}"]);
    assert_eq!(told, ["${meteorSignInScheme}"]);
    let [meteor, e2e] = set.as_slice() else {
        panic!("{set:?}");
    };
    assert_eq!(*meteor, parsed(APP_REDIRECT_URI).scheme());
    let Ok(e2e) = app_redirect_uri(e2e) else {
        panic!("{e2e} is no scheme of the app");
    };
    assert_ne!(e2e.as_str(), APP_REDIRECT_URI);
}

/// Authorization servers take the app's scheme with further labels, but
/// nothing else.
#[test]
fn another_build_comes_back_to_the_scheme_with_further_labels() {
    let Ok(uri) = app_redirect_uri("com.github.imnotlxy.meteor.e2e") else {
        panic!("no redirect URI");
    };
    assert_eq!(
        uri.as_str(),
        "com.github.imnotlxy.meteor.e2e:/login/callback"
    );
    let Ok(uri) = app_redirect_uri("com.github.imnotlxy.meteor") else {
        panic!("no redirect URI");
    };
    assert_eq!(uri.as_str(), APP_REDIRECT_URI);

    for scheme in [
        "com.github.imnotlxy",
        "com.github.imnotlxy.meteorite",
        "com.github.imnotlxy.meteor.",
        "com.github.imnotlxy.meteor..e2e",
        "com.github.imnotlxy.meteor.E2E",
        "com.github.imnotlxy.meteor.e2e:/x",
        "org.example.meteor",
    ] {
        let Err(error) = app_redirect_uri(scheme) else {
            panic!("{scheme} was taken");
        };
        assert_eq!(error.code, ErrorCode::Invalid, "{scheme}");
    }
}

#[tokio::test]
async fn a_login_comes_back_to_the_scheme_the_app_claims() {
    let (_, logins) = logins_on(System::Android);
    let (homeserver, requests) = oauth_server().await;
    let e2e = "com.github.imnotlxy.meteor.e2e:/login/callback";

    if let Err(error) = logins.come_back_to("com.github.imnotlxy.meteor.e2e") {
        panic!("{error:?}");
    }
    let login = started_login(&logins, &homeserver).await;

    assert_eq!(login.redirect_uri.as_deref(), Some(e2e));
    let auth_url = parsed(&login.auth_url);
    assert_eq!(query_value(&auth_url, "redirect_uri"), e2e);
    let Some(registration) = requests.json_body("/oauth2/registration") else {
        panic!("no registration");
    };
    assert_eq!(registration["redirect_uris"], json!([e2e]));
    logins.abort(login.attempt);
}

#[tokio::test]
async fn a_session_redirect_that_is_no_url_ends_the_attempt() {
    let (host, logins) = session_logins();
    let (homeserver, requests) = oauth_server().await;
    let login = started_login(&logins, &homeserver).await;

    logins
        .complete_from_redirect(login.attempt, "not a url")
        .await;

    let reports = locked(&host.reports);
    let [(attempt, Err(error))] = reports.as_slice() else {
        panic!("{} reports", reports.len());
    };
    assert_eq!(*attempt, login.attempt);
    assert_eq!(error.code, ErrorCode::Invalid);
    assert!(!requests.has("/oauth2/token"));
}

#[tokio::test]
async fn a_failing_rename_leaves_the_login_alone() {
    let (host, logins) = logins();
    let base: Arc<OnceLock<String>> = Arc::default();
    let own_base = base.clone();
    let (homeserver, _) = scripted_server(move |line, _, _| {
        let base = own_base.get().map_or("", String::as_str);
        if line.contains("/_matrix/client/versions") {
            return versions();
        }
        if line.contains("auth_metadata") {
            return Route::ok(json!({
                "issuer": format!("{base}/"),
                "authorization_endpoint": format!("{base}/authorize"),
                "token_endpoint": format!("{base}/token"),
                "revocation_endpoint": format!("{base}/revoke"),
                "registration_endpoint": format!("{base}/register"),
                "response_types_supported": ["code"],
                "response_modes_supported": ["query", "fragment"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["S256"],
            }));
        }
        if line.contains("/register") {
            return Route::ok(json!({ "client_id": "meteor" }));
        }
        if line.contains("/token") {
            return Route::ok(json!({ "access_token": "a", "token_type": "Bearer" }));
        }
        if line.contains("/whoami") {
            return Route::ok(json!({ "user_id": "@me:localhost" }));
        }
        Route::with_status(
            "403 Forbidden",
            json!({ "errcode": "M_FORBIDDEN", "error": "no" }),
        )
    })
    .await;
    let _ = base.set(homeserver.clone());
    let login = started_login(&logins, &homeserver).await;

    let outcome = logins
        .complete(login.attempt, redirect_of(&login, "code=code"))
        .await;

    assert_eq!(outcome, Some(Ok(())));
    assert_eq!(locked(&host.installed).len(), 1);
}

#[tokio::test]
async fn an_aborted_attempt_stops_listening_and_its_redirect_reaches_nothing() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server().await;
    let login = started_login(&logins, &homeserver).await;
    let redirect = redirect_of(&login, "code=code");
    assert!(can_connect(&redirect).await);

    logins.abort(login.attempt);
    let outcome = logins.complete(login.attempt, redirect.clone()).await;

    assert_eq!(outcome, None);
    assert!(!requests.has("/oauth2/token"));
    assert!(locked(&host.installed).is_empty());
    while can_connect(&redirect).await {
        tokio::task::yield_now().await;
    }
}

#[tokio::test]
async fn aborting_an_old_attempt_leaves_the_one_that_replaced_it() {
    let (_, logins) = logins();
    let (homeserver, _) = oauth_server().await;
    let replaced = started_login(&logins, &homeserver).await;
    let current = started_login(&logins, &homeserver).await;
    let old_port = redirect_of(&replaced, "code=code");

    logins.abort(replaced.attempt);

    assert!(can_connect(&redirect_of(&current, "code=code")).await);
    while can_connect(&old_port).await {
        tokio::task::yield_now().await;
    }
    let outcome = logins
        .complete(current.attempt, redirect_of(&current, "code=code"))
        .await;
    assert!(outcome.is_some(), "the attempt went with the old one");
}

#[tokio::test]
async fn a_session_redirect_of_a_replaced_attempt_leaves_the_current_one_alone() {
    let (_, logins) = session_logins();
    let (homeserver, requests) = oauth_server().await;
    let replaced = started_login(&logins, &homeserver).await;
    let current = started_login(&logins, &homeserver).await;

    let redirect = redirect_of(&replaced, "code=code");
    logins
        .complete_from_redirect(replaced.attempt, redirect.as_str())
        .await;

    assert!(!requests.has("/oauth2/token"));
    let outcome = logins
        .complete(current.attempt, redirect_of(&current, "code=code"))
        .await;
    assert!(outcome.is_some(), "the current attempt went away");
}

#[tokio::test]
async fn a_redirect_with_a_foreign_state_exchanges_no_code() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server().await;
    let login = started_login(&logins, &homeserver).await;
    let foreign = parsed("http://127.0.0.1:1/callback?code=code&state=other");

    let outcome = logins.complete(login.attempt, foreign).await;

    assert_eq!(error_code(outcome), Some(ErrorCode::Invalid));
    assert!(!requests.has("/oauth2/token"));
    assert_eq!(locked(&host.reports).len(), 1);
}

#[test]
fn the_code_of_another_state_is_not_taken() {
    let answer = parsed("http://127.0.0.1:1/callback?code=code&state=other");

    let taken = super::oauth::code_in(&answer, &oauth2::CsrfToken::new("mine".to_owned()));

    assert!(
        matches!(taken, Err(crate::OAuthError::InvalidRedirect)),
        "{taken:?}"
    );
}

#[tokio::test]
async fn turning_the_login_down_in_the_browser_is_told_from_a_failure() {
    let (_, logins) = logins();
    let (homeserver, requests) = oauth_server().await;
    let login = started_login(&logins, &homeserver).await;

    let redirect = redirect_of(&login, "error=access_denied");
    let outcome = logins.complete(login.attempt, redirect).await;

    assert_eq!(error_code(outcome), Some(ErrorCode::LoginCancelled));
    assert!(!requests.has("/oauth2/token"));
}

#[tokio::test]
async fn a_refused_code_ends_the_attempt() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server().await;
    let login = started_login(&logins, &homeserver).await;

    let redirect = redirect_of(&login, "code=code");
    let outcome = logins.complete(login.attempt, redirect.clone()).await;

    assert!(matches!(outcome, Some(Err(_))), "{outcome:?}");
    assert!(requests.has("/oauth2/token"));
    assert!(locked(&host.installed).is_empty());
    assert_eq!(logins.complete(login.attempt, redirect).await, None);
}

#[tokio::test]
async fn the_host_hears_when_an_attempt_can_no_longer_be_cancelled() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server_with_tokens().await;
    let held = requests.hold("/oauth2/token");
    let login = started_login(&logins, &homeserver).await;

    let exchange = begin_exchange(
        &logins,
        login.attempt,
        redirect_of(&login, "code=code"),
        &held,
    )
    .await;

    assert_eq!(*locked(&host.finishing), [login.attempt]);
    logins.abort(login.attempt);
    held.release();
    outcome_of(exchange).await;
}

#[tokio::test]
async fn an_abort_crossing_the_exchange_is_not_held_up_and_nothing_gets_installed() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server_with_tokens().await;
    let held = requests.hold("/oauth2/token");
    let login = started_login(&logins, &homeserver).await;
    let exchange = begin_exchange(
        &logins,
        login.attempt,
        redirect_of(&login, "code=code"),
        &held,
    )
    .await;

    logins.abort(login.attempt);
    assert!(!exchange.is_finished());

    held.release();
    assert!(outcome_of(exchange).await.is_none());
    assert!(locked(&host.installed).is_empty());
    let revoked = requests.text_body("/oauth2/revoke").unwrap_or_default();
    assert_eq!(
        revoked,
        "token=access&token_type_hint=access_token&client_id=meteor"
    );
}

#[tokio::test]
async fn a_login_started_during_an_exchange_outlives_the_one_it_overtook() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server_with_tokens().await;
    let held = requests.hold("/oauth2/token");
    let overtaken = started_login(&logins, &homeserver).await;
    let exchange = begin_exchange(
        &logins,
        overtaken.attempt,
        redirect_of(&overtaken, "code=code"),
        &held,
    )
    .await;

    let next = started_login(&logins, &homeserver).await;
    held.release();

    assert!(outcome_of(exchange).await.is_none());
    assert!(locked(&host.installed).is_empty());
    let outcome = logins
        .complete(next.attempt, redirect_of(&next, "code=code"))
        .await;
    assert_eq!(outcome, Some(Ok(())));
}

#[tokio::test]
async fn a_session_replaced_during_the_exchange_gets_no_login_on_top() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server_with_tokens().await;
    let held = requests.hold("/oauth2/token");
    let login = started_login(&logins, &homeserver).await;
    let exchange = begin_exchange(
        &logins,
        login.attempt,
        redirect_of(&login, "code=code"),
        &held,
    )
    .await;

    host.session_replaced.store(true, Ordering::SeqCst);
    held.release();

    assert!(outcome_of(exchange).await.is_none());
    assert!(locked(&host.installed).is_empty());
    assert!(requests.has("/oauth2/revoke"), "{:?}", requests.lines());
    let reports = locked(&host.reports);
    let [(_, result)] = reports.as_slice() else {
        panic!("{} reports", reports.len());
    };
    assert_eq!(
        result.as_ref().err().map(|error| error.code),
        Some(ErrorCode::LoginCancelled)
    );
}

#[tokio::test]
async fn an_attempt_goes_by_the_session_it_started_in_when_the_session_moves_on() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server_with_tokens().await;
    let held = requests.hold("/oauth2/token");
    let login = started_login(&logins, &homeserver).await;
    let exchange = begin_exchange(
        &logins,
        login.attempt,
        redirect_of(&login, "code=code"),
        &held,
    )
    .await;

    host.session.store(1, Ordering::SeqCst);
    held.release();

    assert!(outcome_of(exchange).await.is_none());
    assert!(locked(&host.installed).is_empty());
}

#[tokio::test]
async fn the_install_is_told_the_session_of_the_attempt() {
    let (host, logins) = logins();
    host.session.store(7, Ordering::SeqCst);
    let (homeserver, _) = oauth_server_with_tokens().await;
    let started = logins
        .start_oauth(&homeserver, OAuthIntent::SignIn, None, page(), 7)
        .await;
    let login = match started {
        Ok(login) => login,
        Err(error) => panic!("{error:?}"),
    };

    let outcome = logins
        .complete(login.attempt, redirect_of(&login, "code=code"))
        .await;

    assert_eq!(outcome, Some(Ok(())));
    assert_eq!(*locked(&host.install_sessions), [7]);
}

/// A server that only knows `m.login.sso`, whose `POST /login` answers with
/// `login`.
async fn legacy_sso_server(login: Route) -> (String, Requests) {
    scripted_server(move |line, _, _| {
        if line.contains("/_matrix/client/versions") {
            return versions();
        }
        if line.starts_with("GET") && line.contains("/login") {
            return Route::ok(json!({ "flows": [{
                "type": "m.login.sso",
                "identity_providers": [
                    { "id": "rocket", "name": "Rocket ID", "icon": "mxc://localhost/rocket" },
                    { "id": "probe", "name": "Probe Pass" },
                ],
            }]}));
        }
        if line.starts_with("POST") && line.contains("/login") {
            return login.clone();
        }
        if line.starts_with("POST") && line.contains("/logout") {
            return Route::ok(json!({}));
        }
        not_here()
    })
    .await
}

fn refusal(status: &'static str, errcode: &str) -> Route {
    Route::with_status(status, json!({ "errcode": errcode, "error": "free text" }))
}

async fn started_sso_login(logins: &Arc<BrowserLogins>, homeserver: &str) -> BrowserLoginUrl {
    match logins
        .start_sso(homeserver, Some("rocket"), None, page(), 0)
        .await
    {
        Ok(url) => url,
        Err(error) => panic!("starting the login failed: {error:?}"),
    }
}

/// Where the server sends the browser back to: the URL the login asked for
/// with `query` added.
fn sso_redirect_of(login: &BrowserLoginUrl, query: &str) -> Url {
    let auth_url = parsed(&login.auth_url);
    parsed(&format!(
        "{}&{query}",
        query_value(&auth_url, "redirectUrl")
    ))
}

fn token_login(requests: &Requests) -> Option<Value> {
    requests
        .json_bodies("/login")
        .into_iter()
        .find(|body| body["type"] == "m.login.token")
}

#[tokio::test]
async fn the_probe_tells_a_server_with_only_legacy_sso_from_one_with_oauth() -> HubResult<()> {
    let (legacy, _) = legacy_sso_server(Route::ok(json!({}))).await;

    let probed = crate::probe_login_types(&legacy).await?;

    assert!(probed.supports_sso);
    assert!(!probed.supports_oauth);
    let providers: Vec<_> = probed
        .sso_identity_providers
        .iter()
        .map(|provider| (provider.id.as_str(), provider.icon.as_deref()))
        .collect();
    assert_eq!(
        providers,
        [("rocket", Some("mxc://localhost/rocket")), ("probe", None)]
    );
    Ok(())
}

#[tokio::test]
async fn a_legacy_login_goes_to_the_chosen_provider_and_comes_back_with_a_state() {
    let (_, logins) = logins();
    let (homeserver, _) = legacy_sso_server(Route::ok(json!({}))).await;

    let login = started_sso_login(&logins, &homeserver).await;

    let auth_url = parsed(&login.auth_url);
    assert!(
        auth_url.path().ends_with("/login/sso/redirect/rocket"),
        "{auth_url}"
    );
    let back = sso_redirect_of(&login, "loginToken=token");
    assert_eq!(back.path(), "/callback");
    assert!(!query_value(&back, "state").is_empty());
    assert!(can_connect(&back).await);
    logins.abort(login.attempt);
}

#[tokio::test]
async fn a_legacy_session_login_comes_back_to_the_scheme_of_the_app() {
    let (host, logins) = session_logins();
    let (homeserver, _) = legacy_sso_server(Route::ok(json!({
        "user_id": "@me:localhost",
        "access_token": "access",
        "device_id": "DEVICE",
    })))
    .await;

    let login = started_sso_login(&logins, &homeserver).await;

    assert_eq!(login.redirect_uri.as_deref(), Some(APP_REDIRECT_URI));
    let back = sso_redirect_of(&login, "loginToken=token");
    assert_eq!(back.scheme(), parsed(APP_REDIRECT_URI).scheme());
    assert_eq!(back.path(), parsed(APP_REDIRECT_URI).path());
    assert!(!query_value(&back, "state").is_empty());
    assert_eq!(
        login.redirect_state.as_deref(),
        Some(query_value(&back, "state").as_str())
    );

    logins
        .complete_from_redirect(login.attempt, back.as_str())
        .await;

    assert_eq!(locked(&host.installed).len(), 1);
}

/// RFC 8252 §8.1: Android gives a scheme to any app that claims it. A code
/// that came back that way is no use without its PKCE verifier, but a login
/// token is a session for whoever holds it, so it must not go that way.
#[tokio::test]
async fn android_sends_no_login_token_to_a_scheme() {
    let (_, logins) = logins_on(System::Android);
    let (homeserver, _) = legacy_sso_server(Route::ok(json!({}))).await;

    let login = started_sso_login(&logins, &homeserver).await;

    let back = sso_redirect_of(&login, "loginToken=token");
    assert_eq!(back.scheme(), "http");
    assert_eq!(back.host_str(), Some("127.0.0.1"));
    assert!(back.port().is_some(), "{back}");
    assert_eq!(login.redirect_uri, None);
    assert_eq!(login.redirect_state, None);
    logins.abort(login.attempt);
}

#[tokio::test]
async fn android_brings_an_oauth_login_back_to_the_scheme_of_the_app() {
    let (_, logins) = logins_on(System::Android);
    let (homeserver, _) = oauth_server().await;

    let login = started_login(&logins, &homeserver).await;

    assert_eq!(login.redirect_uri.as_deref(), Some(APP_REDIRECT_URI));
    logins.abort(login.attempt);
}

/// Only what can keep others from a redirect, or has nothing in it for them,
/// comes back to a scheme.
#[test]
fn each_system_has_its_ways_back() {
    let scheme_for_all = WaysBack {
        oauth: WayBack::AppScheme,
        legacy_sso: WayBack::AppScheme,
    };
    let loopback_for_all = WaysBack {
        oauth: WayBack::Loopback,
        legacy_sso: WayBack::Loopback,
    };

    assert_eq!(
        WaysBack::of(System::Android),
        WaysBack {
            oauth: WayBack::AppScheme,
            legacy_sso: WayBack::Loopback,
        }
    );
    assert_eq!(WaysBack::of(System::Ios), scheme_for_all);
    assert_eq!(WaysBack::of(System::Desktop), loopback_for_all);
}

#[tokio::test]
async fn a_finished_legacy_login_is_a_matrix_session() {
    let (host, logins) = logins();
    let (homeserver, _) = legacy_sso_server(Route::ok(json!({
        "user_id": "@me:localhost",
        "access_token": "access",
        "device_id": "DEVICE",
    })))
    .await;
    let login = started_sso_login(&logins, &homeserver).await;

    let outcome = logins
        .complete(login.attempt, sso_redirect_of(&login, "loginToken=token"))
        .await;

    assert_eq!(outcome, Some(Ok(())));
    let installed = locked(&host.installed);
    assert!(matches!(
        installed.as_slice(),
        [(
            LoggedIn {
                session: StoredAuthSession::Matrix(_),
                ..
            },
            None
        )]
    ));
}

#[tokio::test]
async fn a_legacy_redirect_without_a_token_sends_nothing_to_the_server() {
    let (_, logins) = logins();
    let (homeserver, requests) = legacy_sso_server(Route::ok(json!({}))).await;
    let login = started_sso_login(&logins, &homeserver).await;

    let redirect = sso_redirect_of(&login, "nothing=here");
    let outcome = logins.complete(login.attempt, redirect).await;

    assert_eq!(error_code(outcome), Some(ErrorCode::Invalid));
    assert_eq!(token_login(&requests), None);
}

#[tokio::test]
async fn a_legacy_token_of_a_foreign_state_is_not_spent() {
    let (_, logins) = logins();
    let (homeserver, requests) = legacy_sso_server(Route::ok(json!({}))).await;
    let login = started_sso_login(&logins, &homeserver).await;
    let foreign = parsed("http://127.0.0.1:1/callback?state=other&loginToken=token");

    let outcome = logins.complete(login.attempt, foreign).await;

    assert!(matches!(outcome, Some(Err(_))), "{outcome:?}");
    assert_eq!(token_login(&requests), None);
}

#[tokio::test]
async fn a_refused_legacy_token_is_told_apart_and_no_matter_of_a_password() {
    for (errcode, expected) in [
        ("M_FORBIDDEN", ErrorCode::Forbidden),
        ("M_USER_DEACTIVATED", ErrorCode::UserDeactivated),
    ] {
        let (_, logins) = logins();
        let (homeserver, requests) = legacy_sso_server(refusal("403 Forbidden", errcode)).await;
        let login = started_sso_login(&logins, &homeserver).await;

        let redirect = sso_redirect_of(&login, "loginToken=token");
        let outcome = logins.complete(login.attempt, redirect).await;

        assert_eq!(error_code(outcome), Some(expected), "{errcode}");
        let Some(sent) = token_login(&requests) else {
            panic!("no token login reached the server");
        };
        assert_eq!(sent["token"], "token");
        assert_eq!(sent.get("refresh_token"), None);
    }
}

#[tokio::test]
async fn a_legacy_login_refuses_a_refresh_token_like_a_password_login() {
    let (host, logins) = logins();
    let (homeserver, requests) = legacy_sso_server(Route::ok(json!({
        "user_id": "@me:localhost",
        "access_token": "access",
        "device_id": "DEVICE",
        "refresh_token": "unasked-for",
    })))
    .await;
    let login = started_sso_login(&logins, &homeserver).await;

    let redirect = sso_redirect_of(&login, "loginToken=token");
    let outcome = logins.complete(login.attempt, redirect).await;

    assert_eq!(error_code(outcome), Some(ErrorCode::RefreshTokensRequired));
    assert!(requests.has("/logout"));
    assert!(locked(&host.installed).is_empty());
}

#[tokio::test]
async fn a_legacy_login_given_up_during_its_exchange_leaves_no_session_on_the_server() {
    let (host, logins) = logins();
    let signed_in = Route::ok(json!({
        "user_id": "@me:localhost",
        "access_token": "access",
        "device_id": "DEVICE",
    }));
    let (homeserver, requests) = legacy_sso_server(signed_in).await;
    let held = requests.hold("POST /_matrix/client/v3/login");
    let login = started_sso_login(&logins, &homeserver).await;
    let exchange = begin_exchange(
        &logins,
        login.attempt,
        sso_redirect_of(&login, "loginToken=token"),
        &held,
    )
    .await;
    assert_eq!(*locked(&host.finishing), [login.attempt]);

    logins.abort(login.attempt);
    held.release();

    assert!(outcome_of(exchange).await.is_none());
    assert!(requests.has("/logout"));
    assert!(locked(&host.installed).is_empty());
}

#[tokio::test]
async fn a_provider_icon_comes_from_the_unauthenticated_media_api() {
    let server = plain_http_server(|line| {
        if line.contains("/_matrix/media/v3/download/localhost/rocket") {
            ("200 OK", "icon".to_owned())
        } else {
            ("404 Not Found", String::new())
        }
    })
    .await;

    let found = sso_provider_icon(&server, "mxc://localhost/rocket".to_owned()).await;
    let missing = sso_provider_icon(&server, "mxc://localhost/other".to_owned()).await;
    let no_mxc = sso_provider_icon(&server, "https://example.org/icon".to_owned()).await;

    assert_eq!(found, Some(b"icon".to_vec()));
    assert_eq!(missing, None);
    assert_eq!(no_mxc, None);
}

/// Sends `head` and then `body` for as long as anyone reads it, and with an
/// empty `body` keeps the response open.
async fn endless_response(head: &'static str, body: Vec<u8>) -> String {
    let listener = match TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("binding failed: {error}"),
    };
    let address = match listener.local_addr() {
        Ok(address) => address,
        Err(error) => panic!("no address: {error}"),
    };
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let body = body.clone();
            tokio::spawn(async move {
                let mut request = [0; 2048];
                let _ = stream.read(&mut request).await;
                let _ = stream.write_all(head.as_bytes()).await;
                while !body.is_empty() && stream.write_all(&body).await.is_ok() {}
                // No body at all: left waiting by a client that reads on.
                let _ = stream.read(&mut request).await;
            });
        }
    });
    format!("http://{address}/")
}

#[tokio::test]
async fn a_provider_icon_without_a_length_is_dropped_as_soon_as_it_is_too_big() {
    let server = endless_response(
        "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
        vec![0; 65536],
    )
    .await;

    let icon = sso_provider_icon(&server, "mxc://localhost/rocket".to_owned()).await;

    assert_eq!(icon, None);
}

#[tokio::test]
async fn a_provider_icon_with_too_big_a_length_is_not_read_at_all() {
    let server = endless_response(
        "HTTP/1.1 200 OK\r\nContent-Length: 1048577\r\nConnection: close\r\n\r\n",
        Vec::new(),
    )
    .await;

    let icon = sso_provider_icon(&server, "mxc://localhost/rocket".to_owned()).await;

    assert_eq!(icon, None);
}

const REVOKED_SESSION: &str = "token=access&token_type_hint=access_token&client_id=meteor";

/// The code is spent and the server holds a session nobody knows the tokens
/// of, unless the login ends it.
#[tokio::test]
async fn tokens_the_homeserver_then_fails_to_identify_are_revoked() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server_except(|line| {
        line.contains("/whoami").then(|| {
            Route::with_status(
                "502 Bad Gateway",
                json!({ "errcode": "M_UNKNOWN", "error": "down" }),
            )
        })
    })
    .await;
    let login = started_login(&logins, &homeserver).await;
    let metadata_asked = requests.count("auth_metadata");

    let outcome = logins
        .complete(login.attempt, redirect_of(&login, "code=code"))
        .await;

    assert_eq!(error_code(outcome), Some(ErrorCode::Server));
    assert!(locked(&host.installed).is_empty());
    assert_eq!(
        requests.text_body("/oauth2/revoke").as_deref(),
        Some(REVOKED_SESSION)
    );
    assert_eq!(requests.count("auth_metadata"), metadata_asked);
}

#[tokio::test]
async fn tokens_of_an_exchange_dropped_on_the_way_are_revoked() {
    let (_host, logins) = logins();
    let held = HeldAnswers::default();
    let held_whoami = held.clone();
    let revoked = HeldAnswers::default();
    let held_revocation = revoked.clone();
    let (homeserver, requests) = oauth_server_except(move |line| {
        if line.contains("/whoami") {
            return Some(Route::ok(json!({})).held_by(&held_whoami));
        }
        line.contains("/oauth2/revoke")
            .then(|| Route::ok(json!({})).held_by(&held_revocation))
    })
    .await;
    let login = started_login(&logins, &homeserver).await;
    let exchange = begin_exchange(
        &logins,
        login.attempt,
        redirect_of(&login, "code=code"),
        &held,
    )
    .await;

    exchange.abort();

    revoked.until_arrived().await;
    assert_eq!(
        requests.text_body("/oauth2/revoke").as_deref(),
        Some(REVOKED_SESSION)
    );
}

#[tokio::test]
async fn a_login_the_host_does_not_take_up_is_revoked() {
    let (host, logins) = logins();
    host.refuses_logins.store(true, Ordering::SeqCst);
    let (homeserver, requests) = oauth_server_with_tokens().await;
    let login = started_login(&logins, &homeserver).await;

    let outcome = logins
        .complete(login.attempt, redirect_of(&login, "code=code"))
        .await;

    assert_eq!(error_code(outcome), Some(ErrorCode::Invalid));
    assert_eq!(
        requests.text_body("/oauth2/revoke").as_deref(),
        Some(REVOKED_SESSION)
    );
}

#[tokio::test]
async fn a_login_the_host_took_up_stays() {
    let (host, logins) = logins();
    let (homeserver, requests) = oauth_server_with_tokens().await;
    let login = started_login(&logins, &homeserver).await;

    let outcome = logins
        .complete(login.attempt, redirect_of(&login, "code=code"))
        .await;

    assert_eq!(outcome, Some(Ok(())));
    assert_eq!(locked(&host.installed).len(), 1);
    assert!(!requests.has("/oauth2/revoke"), "{:?}", requests.lines());
}

#[tokio::test]
async fn a_redirected_code_exchange_takes_no_code_verifier_elsewhere() {
    let (_host, logins) = logins();
    let (elsewhere, followed) = scripted_server(|_, _, _| Route::ok(json!({}))).await;
    let (homeserver, requests) = oauth_server_except(move |line| {
        line.contains("/oauth2/token")
            .then(|| Route::redirect_to(&format!("{elsewhere}/token")))
    })
    .await;
    let login = started_login(&logins, &homeserver).await;

    let outcome = logins
        .complete(login.attempt, redirect_of(&login, "code=code"))
        .await;

    assert!(matches!(outcome, Some(Err(_))), "{outcome:?}");
    let sent = requests.text_body("/oauth2/token").unwrap_or_default();
    assert!(sent.contains("code_verifier="), "{sent}");
    assert_eq!(followed.lines(), Vec::<String>::new());
}

#[tokio::test]
async fn a_redirected_revocation_takes_no_token_elsewhere() {
    let (host, logins) = logins();
    host.refuses_logins.store(true, Ordering::SeqCst);
    let (elsewhere, followed) = scripted_server(|_, _, _| Route::ok(json!({}))).await;
    let (homeserver, requests) = oauth_server_except(move |line| {
        line.contains("/oauth2/revoke")
            .then(|| Route::redirect_to(&format!("{elsewhere}/revoke")))
    })
    .await;
    let login = started_login(&logins, &homeserver).await;

    logins
        .complete(login.attempt, redirect_of(&login, "code=code"))
        .await;

    assert!(requests.has("/oauth2/revoke"), "{:?}", requests.lines());
    assert_eq!(followed.lines(), Vec::<String>::new());
}

async fn revoked_where_the_server_answers(answer: Route) -> Result<(), crate::NetError> {
    let (server, _requests) = scripted_server(move |_, _, _| answer.clone()).await;
    let url = |path: &str| match Url::parse(&format!("{server}{path}")) {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    };
    let net = match crate::Net::anonymous(url("/")) {
        Ok(net) => net,
        Err(error) => panic!("{error}"),
    };
    let endpoint = url("/oauth2/revoke");
    super::oauth::revoke_at(&net, endpoint, "client", "token").await
}

#[tokio::test]
async fn a_revocation_counts_only_when_the_server_says_it_is_done() {
    let done = revoked_where_the_server_answers(Route::ok(json!({}))).await;
    let redirected = revoked_where_the_server_answers(Route::redirect_to("/elsewhere")).await;
    let not_modified = revoked_where_the_server_answers(Route::page("304 Not Modified", "")).await;

    assert!(done.is_ok(), "{done:?}");
    for failed in [redirected, not_modified] {
        let failed = match failed {
            Err(crate::NetError::OAuth(failed)) => failed,
            other => panic!("{other:?}"),
        };
        assert!(
            matches!(failed, crate::OAuthError::Revocation(_)),
            "{failed:?}"
        );
    }
}
