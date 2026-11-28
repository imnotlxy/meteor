//! What the login page learns about an address.

use super::{Found, homeserver_url_in, insecure, probe_login_types, server_name_in};
use crate::{
    AuthFlow,
    testing::{Requests, Route, https_front, plain_http_server, scripted_server},
};
use meteor_dto::{ErrorCode, InsecureHomeserver};
use serde_json::json;
use url::Url;

async fn probe_error(address: &str) -> Option<ErrorCode> {
    match probe_login_types(address).await {
        Ok(_) => panic!("{address} passed the probe"),
        Err(error) => Some(error.code),
    }
}

const WEB_PAGE: &str = "<html><body>Welcome</body></html>";

#[tokio::test]
async fn text_that_cannot_be_an_address_says_so() {
    for address in ["not a server", "ftp://example.org", "example.org/some/path"] {
        assert_eq!(
            probe_error(address).await,
            Some(ErrorCode::InvalidServerAddress),
            "{address}"
        );
    }
}

#[tokio::test]
async fn a_name_that_does_not_resolve_is_not_found() {
    assert_eq!(
        probe_error("no-such-host.invalid").await,
        Some(ErrorCode::ServerNotFound)
    );
}

#[tokio::test]
async fn a_url_whose_host_does_not_resolve_is_not_found() {
    assert_eq!(
        probe_error("http://no-such-host.invalid/sub/path").await,
        Some(ErrorCode::ServerNotFound)
    );
}

#[tokio::test]
async fn an_address_nothing_listens_at_is_a_network_problem() {
    for address in ["http://127.0.0.1:1", "http://127.0.0.1:1/sub/path"] {
        assert_eq!(
            probe_error(address).await,
            Some(ErrorCode::Network),
            "{address}"
        );
    }
}

#[tokio::test]
async fn a_web_server_without_the_matrix_api_is_not_a_matrix_server() {
    let missing = plain_http_server(|_| ("404 Not Found", WEB_PAGE.to_owned())).await;
    let web_page = plain_http_server(|_| ("200 OK", WEB_PAGE.to_owned())).await;
    let denied = plain_http_server(|_| ("403 Forbidden", WEB_PAGE.to_owned())).await;
    for address in [
        missing.clone(),
        web_page,
        denied,
        format!("{missing}/sub/path"),
    ] {
        assert_eq!(
            probe_error(&address).await,
            Some(ErrorCode::NotMatrixServer),
            "{address}"
        );
    }
}

#[tokio::test]
async fn a_failing_server_is_not_called_something_else() {
    let failing = plain_http_server(|_| ("500 Internal Server Error", WEB_PAGE.to_owned())).await;

    assert_eq!(probe_error(&failing).await, Some(ErrorCode::Server));
}

#[tokio::test]
async fn a_homeserver_failing_is_not_taken_for_its_missing_well_known() {
    let server = plain_http_server(|request| {
        if request.contains("/.well-known/") {
            ("404 Not Found", WEB_PAGE.to_owned())
        } else {
            ("500 Internal Server Error", WEB_PAGE.to_owned())
        }
    })
    .await;

    assert_eq!(probe_error(&server).await, Some(ErrorCode::Server));
}

#[tokio::test]
async fn a_failing_well_known_does_not_hide_that_no_homeserver_is_there() {
    let server = plain_http_server(|request| {
        if request.contains("/.well-known/") {
            ("500 Internal Server Error", WEB_PAGE.to_owned())
        } else {
            ("404 Not Found", WEB_PAGE.to_owned())
        }
    })
    .await;

    assert_eq!(probe_error(&server).await, Some(ErrorCode::NotMatrixServer));
}

#[test]
fn a_name_is_probed_where_the_sdk_probed_it() {
    let named =
        |input: &str| server_name_in(input).map(|(name, scheme)| format!("{scheme}://{name}"));

    assert_eq!(named("example.org").as_deref(), Some("https://example.org"));
    assert_eq!(
        named(" https://example.org/ ").as_deref(),
        Some("https://example.org")
    );
    assert_eq!(
        named("localhost:8008").as_deref(),
        Some("https://localhost:8008")
    );
    assert_eq!(
        named("http://example.org").as_deref(),
        Some("http://example.org")
    );
    assert_eq!(named("http://example.org/base"), None);
    assert_eq!(
        homeserver_url_in("http://example.org/base").map(|url| url.to_string()),
        Some("http://example.org/base".to_owned())
    );
    assert_eq!(named("example.org/path"), None);
    assert_eq!(homeserver_url_in("example.org/path"), None);
}

fn versions_with_sliding_sync() -> Route {
    Route::ok(json!({
        "versions": ["v1.15"],
        "unstable_features": { "org.matrix.simplified_msc3575": true },
    }))
}

#[tokio::test]
async fn a_server_refusing_to_name_its_login_types_is_no_matter_of_credentials() {
    let (homeserver, _) = scripted_server(|line, _, _| {
        if line.contains("/_matrix/client/versions") {
            return versions_with_sliding_sync();
        }
        Route::with_status(
            "403 Forbidden",
            json!({ "errcode": "M_FORBIDDEN", "error": "no" }),
        )
    })
    .await;

    assert_eq!(probe_error(&homeserver).await, Some(ErrorCode::Forbidden));
}

#[tokio::test]
async fn a_well_known_file_names_the_homeserver() {
    let (real, _) = scripted_server(|line, _, _| {
        if line.contains("/_matrix/client/versions") {
            return versions_with_sliding_sync();
        }
        Route::ok(json!({ "flows": [{ "type": "m.login.password" }] }))
    })
    .await;
    let base_url = real.clone();
    let (named, _) = scripted_server(move |_, _, _| {
        Route::ok(json!({ "m.homeserver": { "base_url": base_url } }))
    })
    .await;

    let probed = match probe_login_types(&named).await {
        Ok(probed) => probed,
        Err(error) => panic!("{error:?}"),
    };

    assert_eq!(probed.homeserver_url, format!("{real}/"));
    assert!(probed.supports_password);
    assert!(!probed.supports_sso);
}

#[tokio::test]
async fn a_server_without_sliding_sync_is_turned_away_by_name() {
    let (homeserver, _) =
        scripted_server(|_, _, _| Route::ok(json!({ "versions": ["v1.11"] }))).await;

    let probed = probe_login_types(&homeserver).await;

    assert_eq!(
        probed.err().map(|error| error.code),
        Some(ErrorCode::Unsupported)
    );
}

fn oauth_metadata(base: &str) -> serde_json::Value {
    json!({
        "issuer": format!("{base}/"),
        "authorization_endpoint": format!("{base}/authorize"),
        "token_endpoint": format!("{base}/token"),
        "revocation_endpoint": format!("{base}/revoke"),
        "registration_endpoint": format!("{base}/register"),
        "response_types_supported": ["code"],
        "response_modes_supported": ["query", "fragment"],
        "grant_types_supported": ["authorization_code", "refresh_token"],
        "code_challenge_methods_supported": ["S256"],
    })
}

#[tokio::test]
async fn a_server_only_speaking_oauth_needs_no_login_endpoint() {
    let (homeserver, _) = scripted_server(|line, _, _| {
        if line.contains("/_matrix/client/versions") {
            return versions_with_sliding_sync();
        }
        if line.contains("auth_metadata") {
            return Route::ok(oauth_metadata("http://127.0.0.1:9"));
        }
        Route::with_status(
            "404 Not Found",
            json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }),
        )
    })
    .await;

    let probed = match probe_login_types(&homeserver).await {
        Ok(probed) => probed,
        Err(error) => panic!("{error:?}"),
    };

    assert!(probed.supports_oauth && probed.supports_sso);
    assert!(probed.sso_oauth_aware_preferred);
    assert!(!probed.supports_password);
    assert!(!probed.supports_registration);
}

/// What a server says about registering, with and without a `/login` of its
/// own next to OAuth.
async fn registration_probed(prompts: Option<serde_json::Value>, has_login: bool) -> bool {
    let (homeserver, _) = scripted_server(move |line, _, _| {
        if line.contains("/_matrix/client/versions") {
            return versions_with_sliding_sync();
        }
        if line.contains("auth_metadata") {
            let mut metadata = oauth_metadata("http://127.0.0.1:9");
            if let Some(prompts) = &prompts {
                metadata["prompt_values_supported"] = prompts.clone();
            }
            return Route::ok(metadata);
        }
        if has_login && line.contains("/login") {
            return Route::ok(json!({ "flows": [{ "type": "m.login.sso" }] }));
        }
        Route::with_status(
            "404 Not Found",
            json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }),
        )
    })
    .await;
    match probe_login_types(&homeserver).await {
        Ok(probed) => probed.supports_registration,
        Err(error) => panic!("{error:?}"),
    }
}

#[tokio::test]
async fn accounts_can_be_created_where_the_authorization_server_names_the_prompt() {
    for has_login in [false, true] {
        assert!(registration_probed(Some(json!(["create"])), has_login).await);
        assert!(registration_probed(Some(json!(["login", "create"])), has_login).await);
        assert!(!registration_probed(Some(json!(["login", "consent"])), has_login).await);
        assert!(!registration_probed(Some(json!([])), has_login).await);
        assert!(!registration_probed(None, has_login).await);
    }
}

#[tokio::test]
async fn a_server_without_oauth_creates_no_accounts_here() {
    let (homeserver, _) = scripted_server(|line, _, _| {
        if line.contains("/_matrix/client/versions") {
            return versions_with_sliding_sync();
        }
        if line.contains("/login") {
            return Route::ok(json!({ "flows": [{ "type": "m.login.password" }] }));
        }
        Route::with_status(
            "404 Not Found",
            json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }),
        )
    })
    .await;

    let probed = match probe_login_types(&homeserver).await {
        Ok(probed) => probed,
        Err(error) => panic!("{error:?}"),
    };

    assert!(probed.supports_password && !probed.supports_oauth);
    assert!(!probed.supports_registration);
}

/// What probing tells of QR code login at a server whose authorization
/// server hands out device codes or not, with or without sessions for the
/// two devices to meet in, which it may let only its users open.
async fn qr_login_probed(
    device_codes: bool,
    sessions: bool,
    opened_by_anyone: bool,
) -> (bool, bool) {
    qr_login_probed_at(device_codes, sessions, opened_by_anyone, false).await
}

/// The same at a server that may fail to say whether it keeps MSC4388
/// sessions.
async fn qr_login_probed_at(
    device_codes: bool,
    sessions: bool,
    opened_by_anyone: bool,
    sequenced_fails: bool,
) -> (bool, bool) {
    let (homeserver, _) = scripted_server(move |line, _, _| {
        if line.contains("msc4388/rendezvous") && sequenced_fails {
            return Route::with_status(
                "502 Bad Gateway",
                json!({ "errcode": "M_UNKNOWN", "error": "try later" }),
            );
        }
        if line.contains("msc4388/rendezvous") && sessions {
            return Route::ok(json!({ "create_available": opened_by_anyone }));
        }
        if line.contains("/_matrix/client/versions") {
            return Route::ok(json!({
                "versions": ["v1.11"],
                "unstable_features": {
                    "org.matrix.simplified_msc3575": true,
                    "org.matrix.msc4108": sessions && opened_by_anyone,
                },
            }));
        }
        if line.contains("auth_metadata") {
            let mut metadata = oauth_metadata("http://127.0.0.1:9");
            if device_codes {
                metadata["device_authorization_endpoint"] = json!("http://127.0.0.1:9/device");
            }
            return Route::ok(metadata);
        }
        Route::with_status(
            "404 Not Found",
            json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }),
        )
    })
    .await;
    match probe_login_types(&homeserver).await {
        Ok(probed) => (probed.supports_qr_login, probed.qr_login_can_show),
        Err(error) => panic!("{error:?}"),
    }
}

#[tokio::test]
async fn a_server_with_device_codes_and_sessions_takes_qr_logins_both_ways() {
    assert_eq!(qr_login_probed(true, true, true).await, (true, true));
}

#[tokio::test]
async fn a_server_whose_users_open_the_sessions_takes_only_the_qr_login_of_a_device_that_scans() {
    assert_eq!(qr_login_probed(true, true, false).await, (true, false));
}

#[tokio::test]
async fn a_server_without_sessions_takes_no_qr_login() {
    assert_eq!(qr_login_probed(true, false, false).await, (false, false));
}

#[tokio::test]
async fn a_server_that_failed_to_say_which_sessions_it_keeps_still_offers_the_qr_login() {
    let with_2024_sessions = qr_login_probed_at(true, true, true, true).await;
    let nothing_known = qr_login_probed_at(true, false, false, true).await;

    assert_eq!(with_2024_sessions, (true, true));
    assert_eq!(nothing_known, (true, true));
}

#[tokio::test]
async fn a_server_without_device_codes_takes_no_qr_login() {
    assert_eq!(qr_login_probed(false, true, true).await, (false, false));
}

#[tokio::test]
async fn a_server_without_oauth_takes_no_qr_login() {
    let (homeserver, _) = scripted_server(|line, _, _| {
        if line.contains("/_matrix/client/versions") {
            return Route::ok(json!({
                "versions": ["v1.11"],
                "unstable_features": {
                    "org.matrix.simplified_msc3575": true,
                    "org.matrix.msc4108": true,
                },
            }));
        }
        if line.contains("/login") {
            return Route::ok(json!({ "flows": [{ "type": "m.login.password" }] }));
        }
        Route::with_status(
            "404 Not Found",
            json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }),
        )
    })
    .await;

    let probed = match probe_login_types(&homeserver).await {
        Ok(probed) => probed,
        Err(error) => panic!("{error:?}"),
    };

    assert!(probed.supports_password);
    assert!(!probed.supports_qr_login && !probed.qr_login_can_show);
}

fn url(address: &str) -> Url {
    match Url::parse(address) {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    }
}

#[test]
fn plain_http_off_this_machine_is_for_the_user_to_decide_on() {
    for secure in [
        "https://matrix.example.org/",
        "http://127.0.0.1:8008/",
        "http://[::1]:8008/",
        "http://localhost:8008/",
    ] {
        assert_eq!(insecure(false, &url(secure)), None, "{secure}");
    }
    for plaintext in ["http://matrix.example.org/", "http://192.168.1.2:8008/"] {
        assert_eq!(
            insecure(false, &url(plaintext)),
            Some(InsecureHomeserver::Plaintext),
            "{plaintext}"
        );
    }
}

#[test]
fn a_well_known_file_found_over_https_naming_plain_http_downgrades() {
    let downgraded = |named: &str, well_known: Option<&str>| {
        Found::by_name(url(named), well_known.map(url)).downgraded
    };

    assert!(downgraded(
        "https://example.org",
        Some("http://matrix.example.org/")
    ));
    assert!(downgraded(
        "https://example.org",
        Some("http://127.0.0.1:8008/")
    ));
    assert!(!downgraded(
        "https://example.org",
        Some("https://matrix.example.org/")
    ));
    assert!(!downgraded("https://example.org", None));
    assert!(!downgraded(
        "http://example.org",
        Some("http://matrix.example.org/")
    ));
}

#[test]
fn an_https_lookup_ending_at_plain_http_is_asked_about_even_on_this_machine() {
    for homeserver in ["http://matrix.example.org/", "http://127.0.0.1:8008/"] {
        assert_eq!(
            insecure(true, &url(homeserver)),
            Some(InsecureHomeserver::Downgraded),
            "{homeserver}"
        );
    }
}

/// A homeserver with sliding sync and password logins.
async fn homeserver() -> (String, Requests) {
    scripted_server(|line, _, _| {
        if line.contains("/_matrix/client/versions") {
            return versions_with_sliding_sync();
        }
        if line.contains("/.well-known/") {
            return Route::with_status("404 Not Found", json!({}));
        }
        Route::ok(json!({ "flows": [{ "type": "m.login.password" }] }))
    })
    .await
}

/// A server name over HTTPS on `host` whose `.well-known` file `well_known`
/// answers for, and which is a homeserver itself.
async fn named_over_https(
    host: &str,
    well_known: impl Fn() -> Route + Send + Sync + 'static,
) -> String {
    let (backend, _) = scripted_server(move |line, _, _| {
        if line.contains("/.well-known/matrix/client") {
            return well_known();
        }
        if line.contains("/_matrix/client/versions") {
            return versions_with_sliding_sync();
        }
        Route::ok(json!({ "flows": [{ "type": "m.login.password" }] }))
    })
    .await;
    https_front(&backend, host).await
}

fn names(base_url: &str) -> Route {
    Route::ok(json!({ "m.homeserver": { "base_url": base_url } }))
}

fn moved(status: &'static str, to: &str) -> Route {
    Route::page(status, "").with_header("location", &format!("{to}/.well-known/matrix/client"))
}

const REDIRECTS: [&str; 5] = [
    "301 Moved Permanently",
    "302 Found",
    "303 See Other",
    "307 Temporary Redirect",
    "308 Permanent Redirect",
];

#[tokio::test]
async fn a_login_nobody_is_asked_about_refuses_an_https_lookup_ending_at_plain_http_unasked() {
    let (junk, junk_reached) =
        scripted_server(|_, _, _| Route::page("200 OK", "<html>not a homeserver</html>")).await;
    for plain in ["http://127.0.0.1:1".to_owned(), junk] {
        let base_url = plain.clone();
        let named = named_over_https("localhost", move || names(&base_url)).await;

        let refused = AuthFlow::discover(&named).await;

        assert_eq!(
            refused.err().map(|error| error.code),
            Some(ErrorCode::InsecureDiscovery),
            "{plain}"
        );
    }
    assert_eq!(junk_reached.received(), 0, "{:?}", junk_reached.lines());
}

#[tokio::test]
async fn the_login_page_asks_about_an_https_lookup_ending_at_plain_http() {
    let (plain, _) = homeserver().await;
    let base_url = plain.clone();
    let named = named_over_https("localhost", move || names(&base_url)).await;

    let probed = match probe_login_types(&named).await {
        Ok(probed) => probed,
        Err(error) => panic!("{error:?}"),
    };

    assert_eq!(probed.homeserver_url, format!("{plain}/"));
    assert_eq!(probed.insecure, Some(InsecureHomeserver::Downgraded));
}

#[tokio::test]
async fn a_well_known_file_is_not_fetched_through_a_redirect_down_to_plain_http() {
    for status in REDIRECTS {
        let (plain, reached) = homeserver().await;
        let (plain_well_known, _) = {
            let base_url = plain.clone();
            scripted_server(move |_, _, _| names(&base_url)).await
        };
        let target = plain_well_known.clone();
        let named = named_over_https("localhost", move || moved(status, &target)).await;

        let probed = match probe_login_types(&named).await {
            Ok(probed) => probed,
            Err(error) => panic!("{status}: {error:?}"),
        };

        assert_eq!(probed.homeserver_url, format!("{named}/"), "{status}");
        assert_eq!(probed.insecure, None, "{status}");
        assert_eq!(reached.received(), 0, "{status}");
    }
}

#[tokio::test]
async fn a_well_known_file_moved_to_https_on_another_host_is_followed() {
    for status in REDIRECTS {
        let (real, _) = homeserver().await;
        let real = https_front(&real, "127.0.0.1").await;
        let base_url = real.clone();
        let elsewhere = named_over_https("127.0.0.1", move || names(&base_url)).await;
        let named = named_over_https("localhost", move || moved(status, &elsewhere)).await;

        let probed = match probe_login_types(&named).await {
            Ok(probed) => probed,
            Err(error) => panic!("{status}: {error:?}"),
        };

        assert_eq!(probed.homeserver_url, format!("{real}/"), "{status}");
        assert_eq!(probed.insecure, None, "{status}");
    }
}

#[tokio::test]
async fn a_chain_of_redirects_going_down_to_plain_http_halfway_is_not_followed() {
    let (plain, reached) = homeserver().await;
    let (plain_well_known, plain_well_known_reached) = {
        let base_url = plain.clone();
        scripted_server(move |_, _, _| names(&base_url)).await
    };
    let second = named_over_https("127.0.0.1", move || moved("302 Found", &plain_well_known)).await;
    let named =
        named_over_https("localhost", move || moved("301 Moved Permanently", &second)).await;

    let probed = match probe_login_types(&named).await {
        Ok(probed) => probed,
        Err(error) => panic!("{error:?}"),
    };

    assert_eq!(probed.homeserver_url, format!("{named}/"));
    assert_eq!(probed.insecure, None);
    assert_eq!(plain_well_known_reached.received(), 0);
    assert_eq!(reached.received(), 0);
}

#[tokio::test]
async fn a_homeserver_on_this_machine_is_not_asked_about() {
    let (homeserver, _) = scripted_server(|line, _, _| {
        if line.contains("/_matrix/client/versions") {
            return versions_with_sliding_sync();
        }
        Route::ok(json!({ "flows": [{ "type": "m.login.password" }] }))
    })
    .await;

    let probed = match probe_login_types(&homeserver).await {
        Ok(probed) => probed,
        Err(error) => panic!("{error:?}"),
    };

    assert_eq!(probed.insecure, None);
}

/// Off this machine as far as the address tells: an IPv4-mapped loopback
/// address is not taken for loopback.
// Windows connects to no IPv4-mapped address, as its IPv6 sockets take only
// IPv6.
#[cfg(not(windows))]
#[tokio::test]
async fn a_homeserver_at_plain_http_elsewhere_is_asked_about() {
    let (homeserver, _) = scripted_server(|line, _, _| {
        if line.contains("/_matrix/client/versions") {
            return versions_with_sliding_sync();
        }
        Route::ok(json!({ "flows": [{ "type": "m.login.password" }] }))
    })
    .await;
    let elsewhere = homeserver.replace("127.0.0.1", "[::ffff:127.0.0.1]");

    let probed = match probe_login_types(&elsewhere).await {
        Ok(probed) => probed,
        Err(error) => panic!("{error:?}"),
    };

    assert_eq!(probed.insecure, Some(InsecureHomeserver::Plaintext));
}
