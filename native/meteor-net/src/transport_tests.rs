//! What goes over the wire for a request.

use super::{Net, is_secure_upgrade};
use crate::{
    error::{NetError, TransportErrorKind},
    file_lock::FileRefreshLock,
    refresh::ProcessRole,
    retry::{Retry, SendOptions},
    session::{
        SessionMeta, SessionStore, SessionTokens, StoredAuthSession, StoredSession, UserSession,
    },
    testing::{HeldAnswers, Requests, Route, scratch_dir, scripted_server},
};
use http::StatusCode;
use meteor_dto::ErrorCode;
use ruma::{
    api::{client::account::whoami, error::RetryAfter},
    owned_device_id, owned_user_id,
};
use serde_json::json;
use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicU16, AtomicUsize, Ordering},
    },
    time::Duration,
};
use url::Url;

fn net_at(homeserver: &str) -> Net {
    let url = match Url::parse(homeserver) {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    };
    match Net::anonymous(url) {
        Ok(net) => net,
        Err(error) => panic!("{error}"),
    }
}

fn versions() -> Route {
    Route::ok(json!({ "versions": ["v1.11"] }))
}

fn whoami_answer() -> Route {
    Route::ok(json!({ "user_id": "@me:localhost", "device_id": "DEVICE" }))
}

async fn server_failing_whoami(failures: usize, failure: Route) -> (String, Requests) {
    let seen = Arc::new(AtomicUsize::new(0));
    scripted_server(move |line, _, _| {
        if line.contains("/versions") {
            return versions();
        }
        if seen.fetch_add(1, Ordering::SeqCst) < failures {
            return failure.clone();
        }
        whoami_answer()
    })
    .await
}

async fn sent_whoami(net: &Net, options: SendOptions) -> Result<(), NetError> {
    net.send_as(whoami::v3::Request::new(), options, Some("token"))
        .await
        .map(|_| ())
}

#[tokio::test]
async fn a_rate_limited_request_goes_out_again_when_the_server_says() {
    let limited = Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow", "retry_after_ms": 1 }),
    );
    let (homeserver, requests) = server_failing_whoami(2, limited).await;

    let sent = sent_whoami(&net_at(&homeserver), SendOptions::until_cancelled()).await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(requests.count("/whoami"), 3);
}

#[tokio::test]
async fn a_refused_request_goes_out_once() {
    let refused = Route::with_status(
        "403 Forbidden",
        json!({ "errcode": "M_FORBIDDEN", "error": "no" }),
    );
    let (homeserver, requests) = server_failing_whoami(1, refused).await;

    let sent = sent_whoami(&net_at(&homeserver), SendOptions::default()).await;

    match sent {
        Err(error) => assert_eq!(error.status(), Some(StatusCode::FORBIDDEN)),
        Ok(()) => panic!("the refusal was lost"),
    }
    assert_eq!(requests.count("/whoami"), 1);
}

#[tokio::test]
async fn a_failing_server_gets_one_attempt_by_default() {
    let failing = Route::with_status(
        "502 Bad Gateway",
        json!({ "errcode": "M_UNKNOWN", "error": "down" }),
    );
    let (homeserver, requests) = server_failing_whoami(1, failing).await;

    let sent = sent_whoami(&net_at(&homeserver), SendOptions::default()).await;

    assert!(sent.is_err(), "{sent:?}");
    assert_eq!(requests.count("/whoami"), 1);
}

#[tokio::test]
async fn a_timeout_of_its_own_ends_a_request_as_a_timeout() {
    let (homeserver, requests) = server_failing_whoami(0, whoami_answer()).await;
    let held = requests.hold("/whoami");
    let options = SendOptions::default().with_timeout(Duration::from_millis(50));

    let sent = sent_whoami(&net_at(&homeserver), options).await;

    match sent {
        Err(NetError::Transport(error)) => assert_eq!(error.kind, TransportErrorKind::Timeout),
        other => panic!("{other:?}"),
    }
    held.until_hung_up().await;
}

#[tokio::test]
async fn requests_starting_together_ask_for_the_versions_once() {
    let (homeserver, requests) = server_failing_whoami(0, whoami_answer()).await;
    let net = net_at(&homeserver);

    let (first, second) = tokio::join!(
        sent_whoami(&net, SendOptions::default()),
        sent_whoami(&net, SendOptions::default()),
    );

    assert!(first.is_ok() && second.is_ok(), "{first:?} {second:?}");
    assert_eq!(requests.count("/versions"), 1);
}

#[tokio::test]
async fn a_probe_asks_the_server_even_with_the_versions_known() {
    let (homeserver, requests) = server_failing_whoami(0, whoami_answer()).await;
    let net = net_at(&homeserver);

    let known = net.supported_versions().await;
    let probed = net.probe(Duration::from_secs(5)).await;

    assert!(known.is_ok() && probed.is_ok(), "{known:?} {probed:?}");
    assert_eq!(requests.count("/versions"), 2);
}

#[tokio::test]
async fn a_probe_fails_while_nothing_answers() {
    // Bound but not listening: a port let go of could be another test's by now.
    let socket = tokio::net::TcpSocket::new_v4().and_then(|socket| {
        socket.bind(([127, 0, 0, 1], 0).into())?;
        Ok(socket)
    });
    let (socket, closed_port) = match socket.and_then(|socket| {
        let address = socket.local_addr()?;
        Ok((socket, address))
    }) {
        Ok(bound) => bound,
        Err(error) => panic!("{error}"),
    };
    let net = net_at(&format!("http://{closed_port}/"));

    assert!(net.probe(Duration::from_secs(5)).await.is_err());
    drop(socket);
}

#[tokio::test]
async fn forgotten_versions_are_asked_for_again() {
    let (homeserver, requests) = server_failing_whoami(0, whoami_answer()).await;
    let net = net_at(&homeserver);

    let first = net.supported_versions().await;
    net.forget_supported_versions().await;
    let second = net.supported_versions().await;

    assert!(first.is_ok() && second.is_ok(), "{first:?} {second:?}");
    assert_eq!(requests.count("/versions"), 2);
}

#[tokio::test]
async fn sliding_sync_is_read_off_the_servers_features() {
    let (with, _) = scripted_server(|_, _, _| {
        Route::ok(json!({
            "versions": ["v1.11"],
            "unstable_features": { "org.matrix.simplified_msc3575": true },
        }))
    })
    .await;
    let (without, _) = scripted_server(|_, _, _| versions()).await;

    assert!(matches!(
        net_at(&with).supports_sliding_sync().await,
        Ok(true)
    ));
    assert!(matches!(
        net_at(&without).supports_sliding_sync().await,
        Ok(false)
    ));
}

#[test]
fn a_stored_homeserver_that_is_no_url_cannot_restore_the_session() {
    let dir = scratch_dir("unusable-homeserver");
    let store = SessionStore::at(dir.to_path_buf());
    let session = StoredAuthSession::Matrix(UserSession {
        meta: SessionMeta {
            user_id: owned_user_id!("@me:localhost"),
            device_id: owned_device_id!("DEVICE"),
        },
        tokens: SessionTokens {
            access_token: "token".to_owned(),
            refresh_token: None,
        },
    });
    let stored = StoredSession {
        homeserver_url: "not a url".to_owned(),
        session,
        replaced_tokens: None,
        refresh_in_flight: None,
    };

    let lock = Arc::new(FileRefreshLock::at(&dir));
    let restored = Net::restore(
        stored,
        store,
        ProcessRole::MainApp,
        lock,
        crate::AccountTasks::new(),
    );

    assert!(
        matches!(restored, Err(NetError::InvalidServerAddress)),
        "{restored:?}"
    );
}

async fn throttled_by(answer: Route) -> NetError {
    let (homeserver, _) = server_failing_whoami(1, answer).await;
    match sent_whoami(&net_at(&homeserver), SendOptions::default()).await {
        Err(error) => error,
        Ok(()) => panic!("the failure was lost"),
    }
}

fn assert_asks_to_wait(error: &NetError, asked: Duration) {
    assert!(matches!(error, NetError::Throttled(_)), "{error:?}");
    assert_eq!(error.status(), Some(StatusCode::TOO_MANY_REQUESTS));
    assert_eq!(error.code(), ErrorCode::RateLimited);
    assert!(error.is_transient());
    assert_eq!(error.retry_after(), Some(asked));
}

#[tokio::test]
async fn a_proxys_limit_is_a_limit_whatever_its_body_says() {
    let matrix_error = Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_UNKNOWN", "error": "slow down" }),
    );
    let page = Route::page("429 Too Many Requests", "<html>slow down</html>");
    let empty = Route::page("429 Too Many Requests", "");

    for answer in [matrix_error, page, empty] {
        let error = throttled_by(answer.with_header("Retry-After", "120")).await;
        assert_asks_to_wait(&error, Duration::from_secs(120));
    }
}

#[tokio::test]
async fn a_limit_without_a_header_is_still_a_limit() {
    let error = throttled_by(Route::page("429 Too Many Requests", "<html>")).await;

    assert_eq!(error.code(), ErrorCode::RateLimited);
    assert!(error.is_transient());
    assert_eq!(error.retry_after(), None);
}

#[tokio::test]
async fn the_matrix_error_of_a_limit_adds_to_the_answer() {
    let answer = Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow", "retry_after_ms": 7000 }),
    );

    let error = throttled_by(answer).await;

    assert_asks_to_wait(&error, Duration::from_secs(7));
    let NetError::Throttled(throttled) = &error else {
        panic!("{error:?}");
    };
    assert!(throttled.matrix.is_some());
}

#[tokio::test]
async fn the_header_says_more_than_the_body() {
    let answer = Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow", "retry_after_ms": 7000 }),
    )
    .with_header("Retry-After", "120");

    assert_asks_to_wait(&throttled_by(answer).await, Duration::from_secs(120));
}

#[tokio::test]
async fn a_limit_can_name_a_date() {
    let answer = Route::page("429 Too Many Requests", "<html>")
        .with_header("Retry-After", "Fri, 31 Dec 9999 23:59:59 GMT");

    let error = throttled_by(answer).await;

    let NetError::Throttled(throttled) = &error else {
        panic!("{error:?}");
    };
    assert!(matches!(
        throttled.retry_after,
        Some(RetryAfter::DateTime(_))
    ));
    assert!(error.retry_after().is_some());
}

#[tokio::test]
async fn a_server_error_saying_how_long_counts_as_one_asking_to_wait() {
    let answer = Route::page("503 Service Unavailable", "<html>").with_header("Retry-After", "120");

    let error = throttled_by(answer).await;

    assert!(matches!(error, NetError::Throttled(_)), "{error:?}");
    assert_eq!(error.code(), ErrorCode::Server);
    assert_eq!(error.retry_after(), Some(Duration::from_secs(120)));
}

#[tokio::test]
async fn a_limit_by_a_proxy_is_waited_out_until_cancelled() {
    let limited = Route::page("429 Too Many Requests", "<html>").with_header("Retry-After", "0");
    let (homeserver, requests) = server_failing_whoami(3, limited).await;

    let sent = sent_whoami(&net_at(&homeserver), SendOptions::until_cancelled()).await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(requests.count("/whoami"), 4);
}

async fn streamed_whoami(
    net: &Net,
    url: &str,
    retry: Retry,
    built: &AtomicUsize,
) -> Result<reqwest::Response, NetError> {
    net.send_streamed(retry, |http, _| {
        built.fetch_add(1, Ordering::SeqCst);
        http.get(format!("{url}/_matrix/client/v3/account/whoami"))
    })
    .await
}

#[tokio::test]
async fn a_streamed_request_is_built_anew_for_every_attempt() {
    let limited = Route::page("429 Too Many Requests", "<html>").with_header("Retry-After", "0");
    let (homeserver, requests) = server_failing_whoami(3, limited).await;
    let built = AtomicUsize::new(0);

    let sent = streamed_whoami(
        &net_at(&homeserver),
        &homeserver,
        Retry::UntilCancelled,
        &built,
    )
    .await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(built.load(Ordering::SeqCst), 4);
    assert_eq!(requests.count("/whoami"), 4);
}

#[tokio::test]
async fn a_streamed_request_leaves_the_body_of_its_answer_to_the_caller() {
    let (homeserver, _) = server_failing_whoami(0, whoami_answer()).await;
    let built = AtomicUsize::new(0);

    let sent = streamed_whoami(&net_at(&homeserver), &homeserver, Retry::Once, &built).await;

    let body = match sent {
        Ok(response) => response.text().await,
        Err(error) => panic!("{error:?}"),
    };
    assert!(body.is_ok_and(|body| body.contains("@me:localhost")));
}

#[tokio::test]
async fn a_failing_server_gets_one_streamed_attempt_unless_asked_for_more() {
    let failure = Route::with_status("502 Bad Gateway", json!({}));
    let (homeserver, requests) = server_failing_whoami(usize::MAX, failure).await;
    let built = AtomicUsize::new(0);

    let sent = streamed_whoami(&net_at(&homeserver), &homeserver, Retry::Once, &built).await;

    assert!(sent.is_err());
    assert_eq!(requests.count("/whoami"), 1);
}

#[tokio::test]
async fn a_refusal_ends_a_streamed_request_however_long_it_may_wait() {
    let refusal = Route::with_status(
        "403 Forbidden",
        json!({ "errcode": "M_FORBIDDEN", "error": "no" }),
    );
    let (homeserver, requests) = server_failing_whoami(usize::MAX, refusal).await;
    let built = AtomicUsize::new(0);

    let sent = streamed_whoami(
        &net_at(&homeserver),
        &homeserver,
        Retry::UntilCancelled,
        &built,
    )
    .await;

    assert!(sent.is_err());
    assert_eq!(requests.count("/whoami"), 1);
}

#[tokio::test]
async fn dropping_a_streamed_request_that_waits_for_the_server_ends_it() {
    let held = HeldAnswers::default();
    let answer = Route::with_status("502 Bad Gateway", json!({})).held_by(&held);
    let (homeserver, _) = server_failing_whoami(usize::MAX, answer).await;
    let net = net_at(&homeserver);

    let sending = tokio::spawn(async move {
        let built = AtomicUsize::new(0);
        let sent = streamed_whoami(&net, &homeserver, Retry::UntilCancelled, &built).await;
        sent.map(|_| ())
    });
    held.until_arrived().await;
    sending.abort();

    held.until_hung_up().await;
}

#[tokio::test]
async fn dropping_a_request_that_waits_for_the_server_ends_it() {
    let held = HeldAnswers::default();
    let answer = Route::with_status("502 Bad Gateway", json!({})).held_by(&held);
    let (homeserver, _) = server_failing_whoami(usize::MAX, answer).await;
    let net = net_at(&homeserver);

    let sending =
        tokio::spawn(async move { sent_whoami(&net, SendOptions::until_cancelled()).await });
    held.until_arrived().await;
    sending.abort();

    held.until_hung_up().await;
}

async fn server_elsewhere() -> (String, Requests) {
    scripted_server(|_, _, _| Route::ok(json!({}))).await
}

#[tokio::test]
async fn a_request_with_a_body_stops_at_a_redirect() {
    let (elsewhere, followed) = server_elsewhere().await;
    let redirect = Route::redirect_to(&format!("{elsewhere}/somewhere"));
    let (homeserver, _) = scripted_server(move |line, _, _| {
        if line.contains("/versions") {
            return versions();
        }
        redirect.clone()
    })
    .await;
    let request = ruma::api::client::session::refresh_token::v3::Request::new("secret".to_owned());

    let sent = net_at(&homeserver)
        .send_as(request, SendOptions::default(), None)
        .await;

    assert!(
        matches!(sent, Err(NetError::Redirected { status }) if status.as_u16() == 307),
        "{sent:?}"
    );
    assert_eq!(followed.lines(), Vec::<String>::new());
}

#[test]
fn a_secure_upgrade_stays_at_the_service() {
    let upgrades = [
        ("http://hs.test/login", "https://hs.test/login", true),
        ("http://hs.test:80/login", "https://hs.test:443/login", true),
        (
            "http://hs.test:8008/login",
            "https://hs.test:8008/login",
            true,
        ),
        ("http://hs.test/login", "https://hs.test:80/login", true),
        (
            "http://hs.test/login",
            "https://hs.test:9443/collect",
            false,
        ),
        ("http://hs.test:8008/login", "https://hs.test/login", false),
        (
            "http://hs.test:8008/login",
            "https://hs.test:9443/login",
            false,
        ),
        ("http://hs.test/login", "https://other.test/login", false),
        ("http://hs.test/login", "https://sub.hs.test/login", false),
        ("http://hs.test/login", "http://hs.test/moved", false),
        ("https://hs.test/login", "https://hs.test/moved", false),
        ("http://hs.test/login", "https://me@hs.test/login", false),
        ("http://hs.test/login", "https://me:pw@hs.test/login", false),
        ("http://hs.test/login", "https://:pw@hs.test/login", false),
    ];
    for (from, target, upgrades) in upgrades {
        let (Ok(from), Ok(target)) = (Url::parse(from), Url::parse(target)) else {
            panic!("{from} {target}");
        };
        assert_eq!(is_secure_upgrade(&from, &target), upgrades, "{target}");
    }
}

/// The scripted server speaks no TLS, so a request that went on to its port
/// ends in a transport failure rather than the redirect being given up on.
#[tokio::test]
async fn a_request_with_a_body_goes_on_to_the_secure_port_of_its_service() {
    let port = Arc::new(AtomicU16::new(0));
    let answering = port.clone();
    let (homeserver, _) = scripted_server(move |line, _, _| {
        if line.contains("/versions") {
            return versions();
        }
        let port = answering.load(Ordering::SeqCst);
        Route::redirect_to(&format!("https://127.0.0.1:{port}/moved"))
    })
    .await;
    port.store(port_of(&homeserver), Ordering::SeqCst);
    let request = ruma::api::client::session::refresh_token::v3::Request::new("secret".to_owned());

    let sent = net_at(&homeserver)
        .send_as(request, SendOptions::default(), None)
        .await;

    assert!(matches!(sent, Err(NetError::Transport(_))), "{sent:?}");
}

fn port_of(address: &str) -> u16 {
    match Url::parse(address).map(|url| url.port()) {
        Ok(Some(port)) => port,
        other => panic!("{other:?}"),
    }
}

/// Listens without ever answering: a connection is all a request could leave.
fn unauthorized_target() -> (std::net::TcpListener, u16) {
    let bound = std::net::TcpListener::bind("127.0.0.1:0").and_then(|listener| {
        listener.set_nonblocking(true)?;
        let port = listener.local_addr()?.port();
        Ok((listener, port))
    });
    match bound {
        Ok(target) => target,
        Err(error) => panic!("{error}"),
    }
}

fn assert_nothing_reached(target: &std::net::TcpListener) {
    match target.accept() {
        Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {}
        accepted => panic!("something reached the target: {accepted:?}"),
    }
}

async fn assert_body_stays_away_from(location: String, target: &std::net::TcpListener) {
    let (homeserver, _) = scripted_server(move |line, _, _| {
        if line.contains("/versions") {
            return versions();
        }
        Route::redirect_to(&location)
    })
    .await;
    let request = ruma::api::client::session::refresh_token::v3::Request::new("secret".to_owned());

    let sent = net_at(&homeserver)
        .send_as(request, SendOptions::default(), None)
        .await;

    assert!(
        matches!(sent, Err(NetError::Redirected { status }) if status.as_u16() == 307),
        "{sent:?}"
    );
    assert_nothing_reached(target);
}

#[tokio::test]
async fn a_request_without_a_body_leaves_its_token_behind_when_redirected_away() {
    let tokens = Arc::new(Mutex::new(Vec::new()));
    let seen = tokens.clone();
    let (elsewhere, followed) = scripted_server(move |_, token, _| {
        if let Ok(mut tokens) = seen.lock() {
            tokens.push(token.map(str::to_owned));
        }
        whoami_answer()
    })
    .await;
    let (homeserver, _) = scripted_server(move |line, _, _| {
        if line.contains("/versions") {
            return versions();
        }
        Route::redirect_to(&format!("{elsewhere}/_matrix/client/v3/account/whoami"))
    })
    .await;

    let sent = sent_whoami(&net_at(&homeserver), SendOptions::default()).await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(followed.count("/whoami"), 1);
    assert!(
        tokens.lock().is_ok_and(|tokens| *tokens == vec![None]),
        "{tokens:?}"
    );
}

#[tokio::test]
async fn a_request_with_a_body_does_not_go_to_another_port_of_its_host() {
    let (target, port) = unauthorized_target();
    let location = format!("https://127.0.0.1:{port}/collect");
    assert_body_stays_away_from(location, &target).await;
}

#[tokio::test]
async fn a_request_with_a_body_does_not_go_to_another_host() {
    let (target, port) = unauthorized_target();
    let location = format!("https://localhost:{port}/login");
    assert_body_stays_away_from(location, &target).await;
}

#[tokio::test]
async fn a_request_with_a_body_does_not_go_to_credentials_in_an_address() {
    let (target, _) = unauthorized_target();
    let port = Arc::new(AtomicU16::new(0));
    let answering = port.clone();
    let (homeserver, _) = scripted_server(move |line, _, _| {
        if line.contains("/versions") {
            return versions();
        }
        let port = answering.load(Ordering::SeqCst);
        Route::redirect_to(&format!("https://me:pw@127.0.0.1:{port}/login"))
    })
    .await;
    port.store(port_of(&homeserver), Ordering::SeqCst);
    let request = ruma::api::client::session::refresh_token::v3::Request::new("secret".to_owned());

    let sent = net_at(&homeserver)
        .send_as(request, SendOptions::default(), None)
        .await;

    assert!(
        matches!(sent, Err(NetError::Redirected { status }) if status.as_u16() == 307),
        "{sent:?}"
    );
    assert_nothing_reached(&target);
}

/// `.well-known` files and homeservers moved to another address depend on it,
/// and a `GET` has no body to give away.
#[tokio::test]
async fn a_request_without_a_body_follows_redirects() {
    let (elsewhere, followed) = scripted_server(|line, _, _| {
        if line.contains("/versions") {
            return versions();
        }
        whoami_answer()
    })
    .await;
    let target = elsewhere.clone();
    let (homeserver, _) = scripted_server(move |line, _, _| {
        if line.contains("/versions") {
            return versions();
        }
        Route::redirect_to(&format!("{target}/_matrix/client/v3/account/whoami"))
    })
    .await;

    let sent = sent_whoami(&net_at(&homeserver), SendOptions::default()).await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(followed.count("/whoami"), 1);
}
