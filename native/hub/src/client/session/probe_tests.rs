//! What the login page learns about addresses that hold no usable homeserver.

use matrix_sdk::ClientBuildError;
use serde_json::json;
use std::time::Duration;

use crate::client::{
    session::lifecycle::{probe_login_types, probed_homeserver_url},
    testing::homeserver::{Route, plain_http_server, scripted_server},
};
use crate::error::ErrorCode;

async fn probe_error(address: &str) -> Option<ErrorCode> {
    let response = probe_login_types(address.to_owned()).await;
    assert!(!response.success, "{address} passed the probe");
    response.error.map(|error| error.code)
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
    let discovery_failed = ClientBuildError::Url(url::ParseError::EmptyHost);
    let probed = |input: &str, error: &ClientBuildError| {
        probed_homeserver_url(input, error).map(|url| url.to_string())
    };

    assert_eq!(
        probed("example.org", &discovery_failed).as_deref(),
        Some("https://example.org/")
    );
    assert_eq!(
        probed("localhost:8008", &discovery_failed).as_deref(),
        Some("https://localhost:8008/")
    );
    assert_eq!(
        probed("http://example.org/base", &discovery_failed).as_deref(),
        Some("http://example.org/base")
    );
    assert_eq!(
        probed("example.org/path", &ClientBuildError::InvalidServerName),
        None
    );
}

#[tokio::test]
async fn a_server_refusing_to_name_its_login_types_is_no_matter_of_credentials() {
    let (homeserver, _) = scripted_server(|line, _| {
        if line.contains("/_matrix/client/versions") {
            return Route::ok(json!({
                "versions": ["v1.11"],
                "unstable_features": { "org.matrix.simplified_msc3575": true },
            }));
        }
        Route {
            status: "403 Forbidden",
            body: json!({ "errcode": "M_FORBIDDEN", "error": "no" }).to_string(),
            delay: Duration::ZERO,
        }
    })
    .await;

    assert_eq!(probe_error(&homeserver).await, Some(ErrorCode::Forbidden));
}
