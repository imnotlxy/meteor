//! Every decision about a failure comes from its type. The texts here say the
//! opposite of what the types do, so that any look at them shows.

use super::{
    EndpointFailure, NetError, OAuthError, OAuthTokenError, RefreshError, RefreshRejection,
    SessionValidity, Throttled, describe_error, response_failure,
};
use http::StatusCode;
use meteor_dto::ErrorCode;
use oauth2::basic::BasicErrorResponseType;
use ruma::api::{
    client::uiaa::UiaaResponse,
    error::{
        Error as ApiError, ErrorBody, ErrorKind, FromHttpResponseError, LimitExceededErrorData,
        StandardErrorBody, UnknownTokenErrorData,
    },
};
use std::{
    error::Error,
    fmt, io,
    net::{Ipv4Addr, SocketAddr},
    sync::Arc,
    time::Duration,
};

const MISLEADING_TEXTS: [&str; 7] = [
    "M_UNKNOWN_TOKEN",
    "soft_logout",
    "invalid_grant",
    "timed out",
    "connection refused",
    "M_LIMIT_EXCEEDED: too many requests",
    "wrong password",
];

fn api_error_saying(status: StatusCode, kind: ErrorKind, text: &str) -> ApiError {
    ApiError::new(
        status,
        ErrorBody::Standard(StandardErrorBody::new(kind, text.to_owned())),
    )
}

fn api_error(status: StatusCode, kind: ErrorKind) -> NetError {
    NetError::Api(api_error_saying(status, kind, "message"))
}

fn unknown_token(soft_logout: bool) -> ErrorKind {
    let mut data = UnknownTokenErrorData::new();
    data.soft_logout = soft_logout;
    ErrorKind::UnknownToken(data)
}

#[test]
fn categorizes_matrix_error_kinds() {
    let cases = [
        (
            StatusCode::BAD_REQUEST,
            ErrorKind::RoomInUse,
            ErrorCode::AddressInUse,
        ),
        (
            StatusCode::TOO_MANY_REQUESTS,
            ErrorKind::LimitExceeded(LimitExceededErrorData::new()),
            ErrorCode::RateLimited,
        ),
        (
            StatusCode::FORBIDDEN,
            ErrorKind::Forbidden,
            ErrorCode::Forbidden,
        ),
        (
            StatusCode::NOT_FOUND,
            ErrorKind::NotFound,
            ErrorCode::NotFound,
        ),
        (
            StatusCode::PAYLOAD_TOO_LARGE,
            ErrorKind::TooLarge,
            ErrorCode::TooLarge,
        ),
        (
            StatusCode::BAD_REQUEST,
            ErrorKind::InvalidParam,
            ErrorCode::Invalid,
        ),
        (
            StatusCode::BAD_GATEWAY,
            ErrorKind::Unknown,
            ErrorCode::Server,
        ),
        (
            StatusCode::GATEWAY_TIMEOUT,
            ErrorKind::Unknown,
            ErrorCode::Timeout,
        ),
    ];
    for (status, kind, expected) in cases {
        let error = api_error(status, kind);
        assert_eq!(error.code(), expected, "{error}");
    }
}

#[test]
fn only_what_a_second_try_can_fix_is_transient() {
    let is_transient = |status, kind| api_error(status, kind).is_transient();
    assert!(is_transient(
        StatusCode::INTERNAL_SERVER_ERROR,
        ErrorKind::Unknown
    ));
    assert!(is_transient(
        StatusCode::TOO_MANY_REQUESTS,
        ErrorKind::LimitExceeded(LimitExceededErrorData::new())
    ));
    assert!(!is_transient(StatusCode::FORBIDDEN, ErrorKind::Forbidden));
    assert!(!is_transient(
        StatusCode::PAYLOAD_TOO_LARGE,
        ErrorKind::TooLarge
    ));
}

async fn failed_request_to(address: SocketAddr) -> reqwest::Error {
    let Err(error) = reqwest::Client::new()
        .get(format!("http://{address}/"))
        .timeout(Duration::from_millis(50))
        .send()
        .await
    else {
        panic!("request to {address} unexpectedly succeeded");
    };
    error
}

/// A listener that takes the connection and never answers.
async fn timed_out_request() -> reqwest::Error {
    let Ok(listener) = tokio::net::TcpListener::bind("127.0.0.1:0").await else {
        panic!("failed to bind a local listener");
    };
    let Ok(address) = listener.local_addr() else {
        panic!("listener has no address");
    };
    failed_request_to(address).await
}

/// The port stays bound without being listened on: given back, it could go to
/// a server of a test running next to this, or to this very connection, which
/// the kernel may give the port it is going to.
async fn refused_request() -> reqwest::Error {
    let bound = tokio::net::TcpSocket::new_v4().and_then(|socket| {
        socket.bind(SocketAddr::from((Ipv4Addr::LOCALHOST, 0)))?;
        Ok(socket)
    });
    let Ok(socket) = bound else {
        panic!("failed to bind a local port");
    };
    let Ok(address) = socket.local_addr() else {
        panic!("the socket has no address");
    };
    failed_request_to(address).await
}

#[tokio::test]
async fn transport_failures_are_told_apart_through_every_wrapper() {
    let timeout = NetError::from(timed_out_request().await);
    assert_eq!(timeout.code(), ErrorCode::Timeout);
    assert!(timeout.is_transient());

    let refused = NetError::from(refused_request().await);
    assert_eq!(refused.code(), ErrorCode::Network);

    let metadata = NetError::OAuth(OAuthError::Metadata(Box::new(refused.clone())));
    assert_eq!(metadata.code(), ErrorCode::Network);

    let refresh = NetError::Refresh(RefreshError::Failed(Box::new(timeout)));
    assert_eq!(refresh.code(), ErrorCode::Timeout);

    let exchange = OAuthTokenError::Transport(match refused_request().await.into() {
        NetError::Transport(error) => error,
        other => panic!("{other:?}"),
    });
    assert_eq!(
        NetError::OAuth(OAuthError::CodeExchange(exchange)).code(),
        ErrorCode::Network
    );
}

#[test]
fn storage_failures_go_by_their_io_kind() {
    let error = |kind| NetError::from(io::Error::new(kind, "timed out"));
    assert_eq!(
        error(io::ErrorKind::ConnectionRefused).code(),
        ErrorCode::Network
    );
    assert_eq!(error(io::ErrorKind::TimedOut).code(), ErrorCode::Timeout);
    assert_eq!(
        error(io::ErrorKind::PermissionDenied).code(),
        ErrorCode::Unknown
    );
}

#[test]
fn a_refusal_is_a_wrong_password_only_at_a_login() {
    let error = api_error(StatusCode::FORBIDDEN, ErrorKind::Forbidden);
    assert_eq!(error.code(), ErrorCode::Forbidden);
    assert_eq!(error.login_code(), ErrorCode::IncorrectPassword);
}

#[test]
fn what_is_refused_on_an_address_means_no_homeserver_is_there() {
    for error in [
        api_error(StatusCode::NOT_FOUND, ErrorKind::NotFound),
        api_error(StatusCode::FORBIDDEN, ErrorKind::Forbidden),
        api_error(StatusCode::NOT_FOUND, ErrorKind::Unrecognized),
    ] {
        assert_eq!(error.server_address_code(), ErrorCode::NotMatrixServer);
    }
    let failing = api_error(StatusCode::BAD_GATEWAY, ErrorKind::Unknown);
    assert_eq!(failing.server_address_code(), ErrorCode::Server);
}

#[test]
fn only_a_hard_unknown_token_revokes_the_session() {
    let validity =
        |soft| api_error(StatusCode::UNAUTHORIZED, unknown_token(soft)).session_validity();
    assert_eq!(validity(false), SessionValidity::Invalid);
    assert_eq!(validity(true), SessionValidity::Kept);
}

#[test]
fn server_outages_and_other_rejections_keep_the_session() {
    for (status, kind) in [
        (StatusCode::INTERNAL_SERVER_ERROR, ErrorKind::Unknown),
        (StatusCode::BAD_GATEWAY, ErrorKind::Unknown),
        (StatusCode::SERVICE_UNAVAILABLE, ErrorKind::Unknown),
        (StatusCode::GATEWAY_TIMEOUT, ErrorKind::Unknown),
        (StatusCode::FORBIDDEN, ErrorKind::Forbidden),
        (StatusCode::UNAUTHORIZED, ErrorKind::MissingToken),
    ] {
        assert_eq!(
            api_error(status, kind).session_validity(),
            SessionValidity::Kept,
            "{status}"
        );
    }
}

#[test]
fn a_revoked_refresh_token_invalidates_the_session() {
    let invalid_grant = || OAuthTokenError::Server {
        kind: BasicErrorResponseType::InvalidGrant,
        description: "the server is only busy".to_owned(),
    };
    let rejections = [
        RefreshError::NoRefreshToken,
        RefreshError::Rejected(RefreshRejection::OAuth(invalid_grant())),
        RefreshError::Rejected(RefreshRejection::Matrix(api_error_saying(
            StatusCode::UNAUTHORIZED,
            unknown_token(true),
            "message",
        ))),
    ];
    for rejection in rejections {
        assert_eq!(
            NetError::Refresh(rejection).session_validity(),
            SessionValidity::Invalid
        );
    }

    let outage = api_error(StatusCode::SERVICE_UNAVAILABLE, ErrorKind::Unknown);
    let failed = NetError::Refresh(RefreshError::Failed(Box::new(outage)));
    assert_eq!(failed.session_validity(), SessionValidity::Kept);
}

#[test]
fn no_text_turns_a_failure_into_another_one() {
    for text in MISLEADING_TEXTS {
        let forbidden = NetError::Api(api_error_saying(
            StatusCode::FORBIDDEN,
            ErrorKind::Forbidden,
            text,
        ));
        assert_eq!(forbidden.code(), ErrorCode::Forbidden, "{text}");
        assert_eq!(
            forbidden.login_code(),
            ErrorCode::IncorrectPassword,
            "{text}"
        );
        assert_eq!(
            forbidden.session_validity(),
            SessionValidity::Kept,
            "{text}"
        );
        assert!(!forbidden.is_unknown_token(), "{text}");
        assert!(!forbidden.is_transient(), "{text}");
        assert_eq!(forbidden.retry_after(), None, "{text}");

        let limit = NetError::Throttled(Throttled {
            status: StatusCode::TOO_MANY_REQUESTS,
            retry_after: None,
            matrix: Some(api_error_saying(
                StatusCode::TOO_MANY_REQUESTS,
                ErrorKind::Unknown,
                text,
            )),
        });
        assert_eq!(limit.code(), ErrorCode::RateLimited, "{text}");
        assert_eq!(limit.session_validity(), SessionValidity::Kept, "{text}");
        assert!(!limit.is_unknown_token(), "{text}");

        let hard = NetError::Api(api_error_saying(
            StatusCode::UNAUTHORIZED,
            unknown_token(false),
            text,
        ));
        assert_eq!(hard.session_validity(), SessionValidity::Invalid, "{text}");
        assert!(hard.is_unknown_token(), "{text}");

        let refused = NetError::Refresh(RefreshError::Failed(Box::new(NetError::OAuth(
            OAuthError::Refresh(OAuthTokenError::Unreadable(text.to_owned())),
        ))));
        assert_eq!(refused.session_validity(), SessionValidity::Kept, "{text}");
        assert_eq!(refused.code(), ErrorCode::Unknown, "{text}");

        let not_grant = NetError::OAuth(OAuthError::Refresh(OAuthTokenError::Server {
            kind: BasicErrorResponseType::InvalidClient,
            description: text.to_owned(),
        }));
        assert_eq!(
            not_grant.session_validity(),
            SessionValidity::Kept,
            "{text}"
        );

        let denied = NetError::OAuth(OAuthError::Denied {
            error: text.to_owned(),
            description: Some(text.to_owned()),
        });
        assert_eq!(denied.code(), ErrorCode::Unknown, "{text}");

        let storage = NetError::from(io::Error::other(text.to_owned()));
        assert_eq!(storage.code(), ErrorCode::Unknown, "{text}");
        assert!(!storage.is_transient(), "{text}");
    }
}

#[test]
fn an_endpoints_failures_come_out_as_what_they_are() {
    let refused = api_error_saying(StatusCode::FORBIDDEN, ErrorKind::Forbidden, "message");
    let error = response_failure(FromHttpResponseError::Server(refused.clone()));
    assert!(matches!(error, NetError::Api(_)), "{error:?}");

    let wrapped = UiaaResponse::MatrixError(refused).into_net_error();
    assert!(matches!(wrapped, NetError::Api(_)), "{wrapped:?}");
}

#[derive(Debug)]
struct Chain {
    text: &'static str,
    source: Option<Arc<Chain>>,
}

impl fmt::Display for Chain {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.text)
    }
}

impl Error for Chain {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        self.source
            .as_deref()
            .map(|source| source as &(dyn Error + 'static))
    }
}

fn chain(text: &'static str, causes: &[&'static str]) -> Chain {
    Chain {
        text,
        source: causes
            .split_first()
            .map(|(first, rest)| Arc::new(chain(first, rest))),
    }
}

#[test]
fn describe_error_appends_causes_not_already_mentioned() {
    let error = chain(
        "error sending request",
        &[
            "client error (Connect)",
            "Connect",
            "Connection refused (os error 111)",
        ],
    );
    assert_eq!(
        describe_error(&error),
        "error sending request: client error (Connect): Connection refused (os error 111)"
    );
}
