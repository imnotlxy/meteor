//! What the server of an endpoint says about its gateway.

use super::discover_push_gateway;
use crate::testing::{Route, plain_http_server, scripted_server};
use meteor_dto::ErrorCode;
use serde_json::json;
use std::sync::{Arc, Mutex};

const GATEWAY: &str = r#"{"unifiedpush":{"gateway":"matrix"}}"#;

async fn gateway_of(endpoint: &str) -> Option<String> {
    match discover_push_gateway(endpoint).await {
        Ok(found) => found.gateway_url,
        Err(error) => panic!("{endpoint}: {error}"),
    }
}

async fn error_of(endpoint: &str) -> ErrorCode {
    match discover_push_gateway(endpoint).await {
        Ok(found) => panic!("{endpoint} answered {found:?}"),
        Err(error) => error.code,
    }
}

async fn answering(status: &'static str, body: &'static str) -> String {
    plain_http_server(move |_| (status, body.to_owned())).await
}

#[tokio::test]
async fn the_gateway_of_the_endpoints_origin_is_found_at_its_notify_path() {
    let asked = Arc::new(Mutex::new(Vec::new()));
    let log = asked.clone();
    let server = plain_http_server(move |request| {
        if let Ok(mut log) = log.lock() {
            log.push(request.to_owned());
        }
        ("200 OK", GATEWAY.to_owned())
    })
    .await;

    let found = gateway_of(&format!("{server}/up/abc?up=1#part")).await;

    assert_eq!(found, Some(format!("{server}/_matrix/push/v1/notify")));
    let asked = asked.lock().map(|log| log.clone()).unwrap_or_default();
    assert_eq!(
        asked,
        vec!["GET /_matrix/push/v1/notify HTTP/1.1".to_owned()]
    );
}

#[tokio::test]
async fn a_server_answering_200_without_a_matrix_gateway_has_none() {
    for body in [
        "<html></html>",
        r#"{"unifiedpush":{"gateway":"other"}}"#,
        r#"{"gateway":"matrix"}"#,
        "",
    ] {
        let server = answering("200 OK", body).await;
        assert_eq!(
            gateway_of(&format!("{server}/up/abc")).await,
            None,
            "{body}"
        );
    }
}

#[tokio::test]
async fn a_server_refusing_the_request_has_no_gateway() {
    for status in [
        "401 Unauthorized",
        "403 Forbidden",
        "404 Not Found",
        "405 Method Not Allowed",
        "406 Not Acceptable",
    ] {
        let server = answering(status, GATEWAY).await;
        assert_eq!(
            gateway_of(&format!("{server}/up/abc")).await,
            None,
            "{status}"
        );
    }
}

#[tokio::test]
async fn what_is_no_web_address_has_no_gateway() {
    for endpoint in [
        "not an endpoint",
        "ftp://example.org/up",
        "unix:/run/up",
        "",
    ] {
        assert_eq!(gateway_of(endpoint).await, None, "{endpoint}");
    }
}

#[tokio::test]
async fn any_other_answer_may_hide_a_gateway() {
    for status in [
        "500 Internal Server Error",
        "503 Service Unavailable",
        "400 Bad Request",
        "429 Too Many Requests",
        "204 No Content",
    ] {
        let server = answering(status, GATEWAY).await;
        assert_eq!(
            error_of(&format!("{server}/up/abc")).await,
            ErrorCode::Server,
            "{status}"
        );
    }
}

#[tokio::test]
async fn a_server_nothing_answers_at_is_a_network_problem() {
    assert_eq!(
        error_of("http://127.0.0.1:1/up/abc").await,
        ErrorCode::Network
    );
}

#[test]
fn the_origin_keeps_a_port_only_where_it_is_not_the_schemes_default() {
    let notify = |endpoint: &str| super::notify_url_of(endpoint).map(String::from);
    assert_eq!(
        notify("https://up.example:443/up/abc?x=1").as_deref(),
        Some("https://up.example/_matrix/push/v1/notify")
    );
    assert_eq!(
        notify("https://user:secret@up.example:8443/up/abc").as_deref(),
        Some("https://up.example:8443/_matrix/push/v1/notify")
    );
    assert_eq!(
        notify("http://up.example:80/up").as_deref(),
        Some("http://up.example/_matrix/push/v1/notify")
    );
}

#[tokio::test]
async fn a_redirect_to_another_server_is_not_followed() {
    let (elsewhere, asked_elsewhere) =
        scripted_server(|_, _, _| Route::ok(json!({"unifiedpush": {"gateway": "matrix"}}))).await;
    // Another name for the machine, as the confined policy judges by name.
    let target = format!(
        "{}/_matrix/push/v1/notify",
        elsewhere.replace("127.0.0.1", "localhost")
    );
    let (server, _) = scripted_server(move |_, _, _| Route::redirect_to(&target)).await;

    assert_eq!(
        error_of(&format!("{server}/up/abc")).await,
        ErrorCode::Server
    );
    assert_eq!(asked_elsewhere.received(), 0);
}
