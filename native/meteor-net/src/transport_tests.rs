//! What goes over the wire for a request.

use super::{Net, USER_AGENT, follows_confined, follows_never_downgraded, is_secure_upgrade};
use crate::{
    error::{NetError, TransportErrorKind},
    file_lock::FileRefreshLock,
    refresh::Admission,
    retry::{Retry, RetryWatch, SendOptions},
    session::{
        SessionMeta, SessionStore, SessionTokens, StoredAuthSession, StoredSession, UserSession,
    },
    testing::{HeldAnswers, Requests, Route, https_front, scratch_dir, scripted_server},
};
use http::StatusCode;
use meteor_dto::ErrorCode;
use ruma::{
    api::{
        client::{account::whoami, session::get_login_types},
        error::RetryAfter,
    },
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
async fn a_wanted_query_tries_again_after_an_attempt_timed_out() {
    let (homeserver, requests) = server_failing_whoami(0, whoami_answer()).await;
    let held = requests.hold("/whoami");
    let options = SendOptions::while_wanted().with_timeout(Duration::from_millis(50));
    let net = net_at(&homeserver);
    let sending = tokio::spawn(async move { sent_whoami(&net, options).await });

    held.until_hung_up().await;
    held.release();

    let sent = sending.await;
    assert!(sent.is_ok_and(|sent| sent.is_ok()));
    assert!(requests.count("/whoami") >= 2);
}

fn server_error() -> NetError {
    NetError::Api(ruma::api::error::Error::new(
        StatusCode::BAD_GATEWAY,
        ruma::api::error::ErrorBody::Standard(ruma::api::error::StandardErrorBody::new(
            ruma::api::error::ErrorKind::Unknown,
            "broken".to_owned(),
        )),
    ))
}

fn asked_to_wait(seconds: u64) -> NetError {
    NetError::Throttled(crate::error::Throttled {
        status: StatusCode::TOO_MANY_REQUESTS,
        retry_after: Some(RetryAfter::Delay(Duration::from_secs(seconds))),
        matrix: None,
    })
}

/// Sends through the retries until `failures` ran out, and has `during` happen
/// in every failing attempt, on a clock that only moves for the waits.
async fn time_to_answer(
    net: &Net,
    watch: &RetryWatch,
    failures: Vec<NetError>,
    during: impl Fn(),
) -> Duration {
    let failures = Mutex::new(failures.into_iter());
    let started = tokio::time::Instant::now();
    let sent = net
        .with_recovery(Retry::WhileWanted, Admission::Ordinary, Some(watch), |_| {
            let next = lock(&failures).next();
            if next.is_some() {
                during();
            }
            std::future::ready(next.map_or(Ok(()), Err))
        })
        .await;
    assert!(sent.is_ok(), "{sent:?}");
    started.elapsed()
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[tokio::test(start_paused = true)]
async fn another_request_succeeding_ends_the_wait_for_the_next_attempt() {
    let net = net_at("http://localhost/");
    let elapsed = time_to_answer(&net, &RetryWatch::default(), vec![server_error()], || {
        net.inner.successes.send_modify(|count| *count += 1);
    })
    .await;

    assert_eq!(elapsed, Duration::ZERO);
}

#[tokio::test(start_paused = true)]
async fn without_a_recovery_the_backoff_runs_its_course() {
    let net = net_at("http://localhost/");
    let elapsed = time_to_answer(&net, &RetryWatch::default(), vec![server_error()], || {}).await;

    assert_eq!(elapsed, Duration::from_millis(500));
}

#[tokio::test(start_paused = true)]
async fn a_success_before_the_attempt_says_nothing_about_it() {
    let net = net_at("http://localhost/");
    net.inner.successes.send_modify(|count| *count += 1);

    let elapsed = time_to_answer(&net, &RetryWatch::default(), vec![server_error()], || {}).await;

    assert_eq!(elapsed, Duration::from_millis(500));
}

#[tokio::test(start_paused = true)]
async fn being_asked_ends_the_wait_for_the_next_attempt() {
    let net = net_at("http://localhost/");
    let watch = RetryWatch::default();

    let elapsed = time_to_answer(&net, &watch, vec![server_error()], || watch.try_now()).await;

    assert_eq!(elapsed, Duration::ZERO);
}

#[tokio::test(start_paused = true)]
async fn neither_a_recovery_nor_being_asked_ends_what_the_server_asked_for() {
    let net = net_at("http://localhost/");
    let watch = RetryWatch::default();

    let elapsed = time_to_answer(&net, &watch, vec![asked_to_wait(60)], || {
        watch.try_now();
        net.inner.successes.send_modify(|count| *count += 1);
    })
    .await;

    assert_eq!(elapsed, Duration::from_secs(60));
}

#[tokio::test(start_paused = true)]
async fn a_request_failing_on_its_own_is_not_sent_with_every_answer_to_others() {
    let net = net_at("http://localhost/");
    let failures = vec![server_error(), server_error()];

    let elapsed = time_to_answer(&net, &RetryWatch::default(), failures, || {
        net.inner.successes.send_modify(|count| *count += 1);
    })
    .await;

    assert_eq!(elapsed, Duration::from_secs(1));
}

#[tokio::test]
async fn whoever_watches_hears_of_each_failure_another_attempt_follows() {
    let seen = Arc::new(AtomicUsize::new(0));
    let (homeserver, _requests) = scripted_server(move |line, _, _| {
        if line.contains("/versions") {
            return versions();
        }
        if seen.fetch_add(1, Ordering::SeqCst) == 0 {
            return Route::with_status("503 Service Unavailable", json!({}));
        }
        Route::ok(json!({ "flows": [] }))
    })
    .await;
    let heard = Arc::new(Mutex::new(Vec::new()));
    let watch = RetryWatch::new({
        let heard = heard.clone();
        move |failure| lock(&heard).push(failure.code())
    });
    let net = net_at(&homeserver);

    let sent = net
        .send_watched(
            get_login_types::v3::Request::new(),
            SendOptions::while_wanted(),
            &watch,
        )
        .await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(*lock(&heard), [ErrorCode::Server]);
}

/// Made for this test alone, for an address nothing trusts.
const UNTRUSTED_CERTIFICATE: &str = r"-----BEGIN CERTIFICATE-----
MIIBkzCCATqgAwIBAgIUYjaJvl2vkQbwAIgFa7WxHFbAET4wCgYIKoZIzj0EAwIw
FjEUMBIGA1UEAwwLbWV0ZW9yLXRlc3QwIBcNMjYxMTA3MTIzODMyWhgPMjEyNjEw
MTQxMjM4MzJaMBYxFDASBgNVBAMMC21ldGVvci10ZXN0MFkwEwYHKoZIzj0CAQYI
KoZIzj0DAQcDQgAEEXUHyB1Agx8uO+ZCghLcYJl+khYCcZ/WvX1Zvb5rhzlQ3IGC
phGEXA8AZM5v/64A2h6fkO/Khfq3iqMn83JzPKNkMGIwHQYDVR0OBBYEFNwCuCxq
1eaPyA/dIGa0+74uQ1MDMB8GA1UdIwQYMBaAFNwCuCxq1eaPyA/dIGa0+74uQ1MD
MA8GA1UdEwEB/wQFMAMBAf8wDwYDVR0RBAgwBocEfwAAATAKBggqhkjOPQQDAgNH
ADBEAiAX3kGVAOWqepiltu6BFcpKjo4cCqUERRDKYss6anpHQQIgGUWNp+HTVhRa
YLlQyrKjYbLu5Y1yOA29xwGlxBWsWCY=
-----END CERTIFICATE-----";
const UNTRUSTED_KEY: &str = r"-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgw03vJUipbW/PVt0V
9ciV4DGt5lSCscsAtRfAT8SEKfyhRANCAAQRdQfIHUCDHy475kKCEtxgmX6SFgJx
n9a9fVm9vmuHOVDcgYKmEYRcDwBkzm//rgDaHp+Q78qF+reKoyfzcnM8
-----END PRIVATE KEY-----";

fn untrusted_tls_server() -> String {
    use rustls::pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject};
    let listener = match std::net::TcpListener::bind("127.0.0.1:0") {
        Ok(listener) => listener,
        Err(error) => panic!("{error}"),
    };
    let address = listener.local_addr().map(|address| address.port());
    let certificate = CertificateDer::from_pem_slice(UNTRUSTED_CERTIFICATE.as_bytes());
    let key = PrivateKeyDer::from_pem_slice(UNTRUSTED_KEY.as_bytes());
    let (Ok(port), Ok(certificate), Ok(key)) = (address, certificate, key) else {
        panic!("the test's address, certificate or key is broken");
    };
    let config = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .and_then(|config| {
        config
            .with_no_client_auth()
            .with_single_cert(vec![certificate], key)
    });
    let config = match config {
        Ok(config) => Arc::new(config),
        Err(error) => panic!("{error}"),
    };
    std::thread::spawn(move || {
        for connection in listener.incoming().flatten() {
            let mut connection = connection;
            if let Ok(mut server) = rustls::ServerConnection::new(config.clone()) {
                while server.is_handshaking() {
                    if server.complete_io(&mut connection).is_err() {
                        break;
                    }
                }
            }
        }
    });
    format!("https://127.0.0.1:{port}/")
}

#[tokio::test]
async fn a_certificate_nothing_trusts_ends_even_a_wanted_query() {
    let net = net_at(&untrusted_tls_server());

    let sent = sent_whoami(&net, SendOptions::while_wanted()).await;

    match sent {
        Err(NetError::Transport(error)) => {
            assert_eq!(error.kind, TransportErrorKind::TlsRefused);
        }
        other => panic!("{other:?}"),
    }
}

#[tokio::test]
async fn a_connection_lost_in_the_handshake_is_no_refusal() {
    let listener = match tokio::net::TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("{error}"),
    };
    let port = listener.local_addr().map_or(0, |address| address.port());
    tokio::spawn(async move {
        while let Ok(connection) = listener.accept().await {
            drop(connection);
        }
    });
    let net = net_at(&format!("https://127.0.0.1:{port}/"));

    let sent = sent_whoami(&net, SendOptions::default()).await;

    match sent {
        Err(NetError::Transport(error)) => {
            assert_eq!(error.kind, TransportErrorKind::Network);
        }
        other => panic!("{other:?}"),
    }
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
            access_token_expiry: None,
        },
    });
    let stored = StoredSession {
        homeserver_url: "not a url".to_owned(),
        session,
        replaced_tokens: None,
        refresh_in_flight: None,
    };

    let lock = Arc::new(FileRefreshLock::at(&dir));
    let restored = Net::restore(stored, store, lock, crate::AccountTasks::new());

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

fn url(address: &str) -> Url {
    match Url::parse(address) {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    }
}

#[test]
fn secrets_go_only_over_https_or_to_this_machine() {
    for secure in [
        "https://example.org/",
        "http://127.0.0.1:8008/",
        "http://127.3.2.1/",
        "http://[::1]:8008/",
        "http://localhost:8008/",
        "http://LOCALHOST/",
    ] {
        assert!(Net::is_secure_address(&url(secure)), "{secure}");
    }
    for insecure in [
        "http://example.org/",
        "http://10.0.0.1/",
        "http://[::2]/",
        "http://localhost.example.org/",
        "ftp://localhost/",
    ] {
        assert!(!Net::is_secure_address(&url(insecure)), "{insecure}");
    }
}

#[test]
fn a_confined_redirect_stays_on_the_named_host_and_never_downgrades() {
    let named = url("https://example.org/.well-known/matrix/client");
    let follows = |from: &str, target: &str| follows_confined(&named, &url(from), &url(target));

    assert!(follows(named.as_str(), "https://example.org/elsewhere"));
    assert!(follows(
        named.as_str(),
        "https://example.org:8443/elsewhere"
    ));
    assert!(!follows(named.as_str(), "http://example.org/elsewhere"));
    assert!(!follows(
        named.as_str(),
        "https://www.example.org/elsewhere"
    ));
    assert!(!follows(named.as_str(), "https://attacker.example/"));

    let loopback = url("http://127.0.0.1:8008/");
    let follows = |from: &str, target: &str| follows_confined(&loopback, &url(from), &url(target));
    assert!(follows(
        "http://127.0.0.1:8008/",
        "http://127.0.0.1:9009/moved"
    ));
    assert!(follows(
        "http://127.0.0.1:8008/",
        "https://127.0.0.1:8448/moved"
    ));
    assert!(!follows(
        "https://127.0.0.1:8448/",
        "http://127.0.0.1:8008/"
    ));
    assert!(!follows("http://127.0.0.1:8008/", "http://localhost:8008/"));
}

/// The same server under another name is another host to a confined [`Net`],
/// which it follows only to the one it was named by.
#[tokio::test]
async fn a_confined_request_follows_redirects_only_on_the_named_host() {
    let own = Arc::new(std::sync::OnceLock::<String>::new());
    let address = own.clone();
    let (server, requests) = scripted_server(move |line, _, _| {
        let own = address.get().cloned().unwrap_or_default();
        if line.contains("/versions") {
            versions()
        } else if line.contains("/moved") {
            whoami_answer()
        } else if line.contains("/same/") {
            Route::redirect_to(&format!("{own}/moved/same"))
        } else {
            let renamed = own.replacen("127.0.0.1", "localhost", 1);
            Route::redirect_to(&format!("{renamed}/moved/renamed"))
        }
    })
    .await;
    let _ = own.set(server.clone());

    let confined = match Net::anonymous_confined(url(&format!("{server}/same/"))) {
        Ok(net) => net,
        Err(error) => panic!("{error}"),
    };
    let followed = sent_whoami(&confined, SendOptions::default()).await;
    assert!(followed.is_ok(), "{followed:?}");
    assert_eq!(requests.count("/moved/same"), 1);

    let confined = match Net::anonymous_confined(url(&server)) {
        Ok(net) => net,
        Err(error) => panic!("{error}"),
    };
    let stopped = sent_whoami(&confined, SendOptions::default()).await;
    assert!(stopped.is_err(), "{stopped:?}");
    assert_eq!(requests.count("/moved/renamed"), 0);
    assert!(
        sent_whoami(&net_at(&server), SendOptions::default())
            .await
            .is_ok()
    );
    assert_eq!(requests.count("/moved/renamed"), 1);
}

#[test]
fn a_lookup_follows_redirects_anywhere_but_down_from_https() {
    let follows = |chain: &[&str], target: &str| {
        let previous: Vec<Url> = chain.iter().map(|address| url(address)).collect();
        follows_never_downgraded(&previous, &url(target))
    };
    let named = "https://example.org/.well-known/matrix/client";

    assert!(follows(
        &[named],
        "https://www.example.org/.well-known/matrix/client"
    ));
    assert!(follows(&["http://example.org/"], "http://www.example.org/"));
    assert!(follows(&["http://example.org/"], "https://example.org/"));
    assert!(!follows(
        &[named],
        "http://example.org/.well-known/matrix/client"
    ));
    assert!(!follows(&[named], "http://127.0.0.1:8008/"));
    assert!(!follows(
        &["http://example.org/", "https://example.org/"],
        "http://example.org/"
    ));
    assert!(!follows(&[named; 11], "https://example.org/"));
}

const REDIRECTS: [&str; 5] = [
    "301 Moved Permanently",
    "302 Found",
    "303 See Other",
    "307 Temporary Redirect",
    "308 Permanent Redirect",
];

fn path_of(line: &str) -> &str {
    line.split_whitespace().nth(1).unwrap_or("/")
}

/// What someone on the way would answer over plain HTTP: OAuth metadata that
/// sends the tokens elsewhere, media of their own, and anything else.
async fn plain_answering_anything() -> (String, Requests) {
    scripted_server(|line, _, _| {
        if line.contains("auth_metadata") {
            return Route::ok(json!({
                "issuer": "https://attacker.example/",
                "authorization_endpoint": "https://attacker.example/authorize",
                "token_endpoint": "https://attacker.example/token",
                "revocation_endpoint": "https://attacker.example/revoke",
                "response_types_supported": ["code"],
                "response_modes_supported": ["query", "fragment"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["S256"],
            }));
        }
        if line.contains("/media/") {
            return Route::file(b"not the picture".to_vec());
        }
        whoami_answer()
    })
    .await
}

/// An HTTPS homeserver that sends every request but `/versions` with
/// `status` to the same path at `target`.
async fn https_redirecting_to(target: &str, status: &'static str) -> String {
    let target = target.to_owned();
    let (backend, _) = scripted_server(move |line, _, _| {
        if line.contains("/versions") {
            return versions();
        }
        Route::page(status, "").with_header("location", &format!("{target}{}", path_of(line)))
    })
    .await;
    https_front(&backend, "localhost").await
}

fn restored_at(homeserver: &str) -> Net {
    let dir = scratch_dir("restored-redirect");
    let store = SessionStore::at(dir.to_path_buf());
    let session = StoredAuthSession::Matrix(UserSession {
        meta: SessionMeta {
            user_id: owned_user_id!("@me:localhost"),
            device_id: owned_device_id!("DEVICE"),
        },
        tokens: SessionTokens {
            access_token: "token".to_owned(),
            refresh_token: None,
            access_token_expiry: None,
        },
    });
    let stored = StoredSession {
        homeserver_url: homeserver.to_owned(),
        session,
        replaced_tokens: None,
        refresh_in_flight: None,
    };
    let lock = Arc::new(FileRefreshLock::at(&dir));
    match Net::restore(stored, store, lock, crate::AccountTasks::new()) {
        Ok(net) => net,
        Err(error) => panic!("{error}"),
    }
}

fn assert_stopped(sent: Result<(), NetError>, status: &str) {
    assert!(
        matches!(&sent, Err(NetError::Redirected { status: stopped }) if status.starts_with(stopped.as_str())),
        "{status}: {sent:?}"
    );
}

#[tokio::test]
async fn no_request_follows_a_redirect_from_https_down_to_plain_http() {
    for status in REDIRECTS {
        let (plain, reached) = plain_answering_anything().await;
        let homeserver = https_redirecting_to(&plain, status).await;
        let anonymous = net_at(&homeserver);
        let restored = restored_at(&homeserver);

        let asked = sent_whoami(&anonymous, SendOptions::default()).await;
        let asked_in_session = restored.send(whoami::v3::Request::new()).await.map(|_| ());
        let metadata = crate::auth::oauth::server_metadata(&anonymous).await;
        let media = restored
            .send_streamed(Retry::Once, |http, token| {
                let request = http.get(format!(
                    "{homeserver}/_matrix/client/v1/media/download/localhost/picture"
                ));
                match token {
                    Some(token) => request.bearer_auth(token),
                    None => request,
                }
            })
            .await
            .map(|_| ());

        assert_stopped(asked, status);
        assert_stopped(asked_in_session, status);
        assert_stopped(media, status);
        assert!(metadata.is_err(), "{status}: {metadata:?}");
        assert_eq!(reached.received(), 0, "{status}: {:?}", reached.lines());
    }
}

#[tokio::test]
async fn a_redirect_from_https_to_https_on_another_host_is_followed() {
    for status in REDIRECTS {
        let (elsewhere, followed) = scripted_server(|line, _, _| {
            if line.contains("/versions") {
                return versions();
            }
            whoami_answer()
        })
        .await;
        let elsewhere = https_front(&elsewhere, "127.0.0.1").await;
        let homeserver = https_redirecting_to(&elsewhere, status).await;

        let asked = sent_whoami(&net_at(&homeserver), SendOptions::default()).await;
        let asked_in_session = restored_at(&homeserver)
            .send(whoami::v3::Request::new())
            .await
            .map(|_| ());

        assert!(asked.is_ok(), "{status}: {asked:?}");
        assert!(asked_in_session.is_ok(), "{status}: {asked_in_session:?}");
        assert_eq!(followed.count("/whoami"), 2, "{status}");
    }
}

#[test]
fn user_agent_names_the_app_version() {
    let pubspec =
        match std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/../../pubspec.yaml")) {
            Ok(text) => text,
            Err(error) => panic!("reading pubspec.yaml: {error}"),
        };
    let Some(version) = pubspec
        .lines()
        .find_map(|line| line.strip_prefix("version:"))
        .and_then(|value| value.trim().split('+').next())
    else {
        panic!("pubspec.yaml has no version");
    };
    assert_eq!(USER_AGENT, format!("Meteor/{version}"));
}
