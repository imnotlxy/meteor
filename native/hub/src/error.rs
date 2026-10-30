//! Errors returned to Dart: a machine-readable [`ErrorCode`] that the UI turns
//! into a localized sentence, plus the raw English message, which Dart only
//! shows when the user opted into "Show more error messages".

use matrix_sdk::{
    ClientBuildError, HttpError, RefreshTokenError,
    authentication::oauth::{
        OAuthError,
        error::{
            OAuthAuthorizationCodeError, OAuthClientRegistrationError, OAuthDiscoveryError,
            OAuthTokenRevocationError,
        },
    },
    encryption::{
        CryptoStoreError, identities::RequestVerificationError, recovery::RecoveryError,
        secret_storage::SecretStorageError,
    },
    event_cache::EventCacheError,
    media::MediaError,
    paginators::PaginatorError,
    reqwest::StatusCode,
    room::{edit::EditError as RoomEditError, reply::ReplyError},
    ruma::{
        IdParseError,
        api::{
            client::uiaa::UiaaResponse,
            error::{Error as ApiError, ErrorKind, FromHttpResponseError},
        },
    },
    send_queue::RoomSendQueueError,
};
use matrix_sdk_ui::{
    spaces::Error as SpacesError,
    timeline::{
        EditError as TimelineEditError, Error as TimelineError,
        PaginationError as TimelinePaginationError, RedactError as TimelineRedactError,
        thread_list_service::ThreadListServiceError,
    },
};
use serde::Serialize;
use std::{error::Error as StdError, fmt, sync::Arc};

/// Broad failure categories. Mirrored by `HubErrorCode` in
/// `lib/services/native/hub.dart`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ErrorCode {
    /// The homeserver could not be reached.
    Network,
    Timeout,
    RateLimited,
    /// Missing permission, or the session is no longer valid.
    Forbidden,
    /// The session the command was issued in was signed out or replaced by
    /// another account's: there is nothing left to tell the user about it.
    SessionEnded,
    NotFound,
    /// The upload exceeds the homeserver's size limit.
    TooLarge,
    /// The homeserver lacks a feature Meteor needs (e.g. sliding sync).
    Unsupported,
    /// The homeserver failed (5xx) or answered with something unreadable.
    Server,
    /// Bad local input, or a request the homeserver rejected as invalid.
    Invalid,
    Unknown,
}

impl ErrorCode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Network => "network",
            Self::Timeout => "timeout",
            Self::RateLimited => "rateLimited",
            Self::Forbidden => "forbidden",
            Self::SessionEnded => "sessionEnded",
            Self::NotFound => "notFound",
            Self::TooLarge => "tooLarge",
            Self::Unsupported => "unsupported",
            Self::Server => "server",
            Self::Invalid => "invalid",
            Self::Unknown => "unknown",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HubError {
    pub code: ErrorCode,
    pub message: String,
}

pub type HubResult<T> = Result<T, HubError>;

impl HubError {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }

    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new(ErrorCode::Invalid, message)
    }

    pub fn not_found(message: impl Into<String>) -> Self {
        Self::new(ErrorCode::NotFound, message)
    }

    /// Wraps an SDK (or any library) error: the category comes from the
    /// error and its sources, the message is `"{context}: {full chain}"`.
    pub fn sdk<E: StdError + 'static>(context: &str, error: &E) -> Self {
        Self::new(
            categorize(error),
            format!("{context}: {}", crate::client::describe_error(error)),
        )
    }
}

impl fmt::Display for HubError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl From<String> for HubError {
    fn from(message: String) -> Self {
        Self::new(ErrorCode::Unknown, message)
    }
}

impl From<&str> for HubError {
    fn from(message: &str) -> Self {
        Self::new(ErrorCode::Unknown, message)
    }
}

/// Finds the most specific category by downcasting the error and its
/// `source()` chain to known types. Anything unrecognized is `Unknown`.
pub fn categorize(error: &(dyn StdError + 'static)) -> ErrorCode {
    categorize_chain(error).unwrap_or(ErrorCode::Unknown)
}

fn categorize_chain(error: &(dyn StdError + 'static)) -> Option<ErrorCode> {
    let mut current = Some(error);
    while let Some(error) = current {
        if let Some(code) = categorize_typed(error) {
            return Some(code);
        }
        current = error.source();
    }
    None
}

/// `#[error(transparent)]` variants forward `source()` to the wrapped error's
/// own source, and some variants hold an error without exposing it as a
/// source at all, so wrapper enums are matched here and their inner errors
/// categorized explicitly.
fn categorize_typed(error: &(dyn StdError + 'static)) -> Option<ErrorCode> {
    macro_rules! dispatch {
        ($($error_type:ty => $categorize:expr),+ $(,)?) => {
            $(
                if let Some(error) = error.downcast_ref::<$error_type>() {
                    return $categorize(error);
                }
            )+
        };
    }
    dispatch! {
        matrix_sdk::Error => categorize_sdk,
        Arc<matrix_sdk::Error> => |error: &Arc<matrix_sdk::Error>| categorize_sdk(error),
        HttpError => categorize_http,
        Arc<HttpError> => |error: &Arc<HttpError>| categorize_http(error),
        FromHttpResponseError<UiaaResponse> => |error| Some(categorize_response(error)),
        matrix_sdk::reqwest::Error => |error| Some(categorize_reqwest(error)),
        Box<matrix_sdk::reqwest::Error> => |error: &Box<_>| Some(categorize_reqwest(error)),
        ApiError => |error| Some(categorize_api(error)),
        std::io::Error => categorize_io,
        tokio::time::error::Elapsed => |_| Some(ErrorCode::Timeout),
        IdParseError => |_| Some(ErrorCode::Invalid),
        ClientBuildError => categorize_client_build,
        RefreshTokenError => categorize_refresh_token,
        OAuthError => categorize_oauth,
        OAuthDiscoveryError => categorize_oauth_discovery,
        OAuthClientRegistrationError => categorize_oauth_registration,
        OAuthAuthorizationCodeError => categorize_oauth_authorization,
        OAuthTokenRevocationError => categorize_oauth_revocation,
        RecoveryError => categorize_recovery,
        SecretStorageError => categorize_secret_storage,
        CryptoStoreError => categorize_crypto_store,
        RequestVerificationError => categorize_request_verification,
        EventCacheError => categorize_event_cache,
        PaginatorError => categorize_paginator,
        MediaError => categorize_media,
        ReplyError => categorize_reply,
        RoomEditError => categorize_room_edit,
        RoomSendQueueError => categorize_room_send_queue,
        TimelineError => categorize_timeline,
        TimelineEditError => categorize_timeline_edit,
        TimelineRedactError => categorize_timeline_redact,
        TimelinePaginationError => categorize_timeline_pagination,
        SpacesError => categorize_spaces,
        ThreadListServiceError => categorize_thread_list,
    }
    None
}

fn categorize_sdk(error: &matrix_sdk::Error) -> Option<ErrorCode> {
    use matrix_sdk::Error as Sdk;
    match error {
        Sdk::Http(error) => categorize_http(error),
        Sdk::Timeout => Some(ErrorCode::Timeout),
        Sdk::AuthenticationRequired => Some(ErrorCode::Forbidden),
        Sdk::Io(error) => categorize_io(error),
        Sdk::Identifier(_) => Some(ErrorCode::Invalid),
        Sdk::CryptoStoreError(error) => categorize_crypto_store(error),
        Sdk::OAuth(error) => categorize_oauth(error),
        Sdk::EventCache(error) => categorize_event_cache(error),
        Sdk::Media(error) => categorize_media(error),
        Sdk::ReplyError(error) => categorize_reply(error),
        Sdk::UnknownError(error) => categorize_chain(error.as_ref()),
        _ => None,
    }
}

fn categorize_http(error: &HttpError) -> Option<ErrorCode> {
    match error {
        HttpError::Reqwest(error) => Some(categorize_reqwest(error)),
        HttpError::Api(error) => Some(categorize_response(error)),
        HttpError::RefreshToken(error) => categorize_refresh_token(error),
        HttpError::Cached(error) => categorize_http(error),
        _ => None,
    }
}

fn categorize_response(error: &FromHttpResponseError<UiaaResponse>) -> ErrorCode {
    match error {
        FromHttpResponseError::Server(UiaaResponse::MatrixError(error)) => categorize_api(error),
        FromHttpResponseError::Server(UiaaResponse::AuthResponse(_)) => ErrorCode::Forbidden,
        _ => ErrorCode::Server,
    }
}

fn categorize_reqwest(error: &matrix_sdk::reqwest::Error) -> ErrorCode {
    if error.is_timeout() {
        ErrorCode::Timeout
    } else if let Some(status) = error.status() {
        categorize_status(status.as_u16())
    } else {
        ErrorCode::Network
    }
}

fn categorize_api(error: &ApiError) -> ErrorCode {
    match error.error_kind() {
        Some(ErrorKind::LimitExceeded(_)) => ErrorCode::RateLimited,
        Some(ErrorKind::Forbidden | ErrorKind::UnknownToken(_) | ErrorKind::MissingToken) => {
            ErrorCode::Forbidden
        }
        Some(ErrorKind::NotFound) => ErrorCode::NotFound,
        Some(ErrorKind::TooLarge) => ErrorCode::TooLarge,
        Some(ErrorKind::Unrecognized) => ErrorCode::Unsupported,
        _ => categorize_status(error.status_code.as_u16()),
    }
}

fn categorize_status(status: u16) -> ErrorCode {
    match StatusCode::from_u16(status) {
        Ok(StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN) => ErrorCode::Forbidden,
        Ok(StatusCode::NOT_FOUND) => ErrorCode::NotFound,
        Ok(StatusCode::REQUEST_TIMEOUT | StatusCode::GATEWAY_TIMEOUT) => ErrorCode::Timeout,
        Ok(StatusCode::PAYLOAD_TOO_LARGE) => ErrorCode::TooLarge,
        Ok(StatusCode::TOO_MANY_REQUESTS) => ErrorCode::RateLimited,
        Ok(status) if status.is_server_error() => ErrorCode::Server,
        Ok(status) if status.is_client_error() => ErrorCode::Invalid,
        _ => ErrorCode::Unknown,
    }
}

fn categorize_io(error: &std::io::Error) -> Option<ErrorCode> {
    use std::io::ErrorKind as Io;
    match error.kind() {
        Io::TimedOut => Some(ErrorCode::Timeout),
        Io::ConnectionRefused
        | Io::ConnectionReset
        | Io::ConnectionAborted
        | Io::NotConnected
        | Io::AddrNotAvailable
        | Io::NetworkUnreachable
        | Io::HostUnreachable
        | Io::NetworkDown
        | Io::BrokenPipe => Some(ErrorCode::Network),
        _ => None,
    }
}

fn categorize_client_build(error: &ClientBuildError) -> Option<ErrorCode> {
    match error {
        ClientBuildError::InvalidServerName => Some(ErrorCode::Invalid),
        ClientBuildError::AutoDiscovery(error) => Some(categorize_response(error)),
        ClientBuildError::Http(error) => categorize_http(error),
        _ => None,
    }
}

fn categorize_refresh_token(error: &RefreshTokenError) -> Option<ErrorCode> {
    match error {
        RefreshTokenError::MatrixAuth(error) => categorize_http(error),
        RefreshTokenError::OAuth(error) => categorize_oauth(error),
        _ => Some(ErrorCode::Forbidden),
    }
}

fn categorize_oauth(error: &OAuthError) -> Option<ErrorCode> {
    match error {
        OAuthError::Discovery(error) => categorize_oauth_discovery(error),
        OAuthError::ClientRegistration(error) => categorize_oauth_registration(error),
        OAuthError::AuthorizationCode(error) => categorize_oauth_authorization(error),
        OAuthError::RefreshToken(error) => categorize_chain(error),
        OAuthError::Logout(error) => categorize_oauth_revocation(error),
        _ => None,
    }
}

fn categorize_oauth_discovery(error: &OAuthDiscoveryError) -> Option<ErrorCode> {
    match error {
        OAuthDiscoveryError::NotSupported => Some(ErrorCode::Unsupported),
        OAuthDiscoveryError::Http(error) => categorize_http(error),
        OAuthDiscoveryError::Oidc(error) => categorize_chain(error),
        _ => None,
    }
}

fn categorize_oauth_registration(error: &OAuthClientRegistrationError) -> Option<ErrorCode> {
    match error {
        OAuthClientRegistrationError::NotSupported => Some(ErrorCode::Unsupported),
        OAuthClientRegistrationError::OAuth(error) => categorize_chain(error),
        _ => None,
    }
}

fn categorize_oauth_authorization(error: &OAuthAuthorizationCodeError) -> Option<ErrorCode> {
    match error {
        OAuthAuthorizationCodeError::RequestToken(error) => categorize_chain(error),
        _ => None,
    }
}

fn categorize_oauth_revocation(error: &OAuthTokenRevocationError) -> Option<ErrorCode> {
    match error {
        OAuthTokenRevocationError::Revoke(error) => categorize_chain(error),
        _ => None,
    }
}

fn categorize_recovery(error: &RecoveryError) -> Option<ErrorCode> {
    match error {
        RecoveryError::Sdk(error) => categorize_sdk(error),
        RecoveryError::SecretStorage(error) => categorize_secret_storage(error),
        _ => None,
    }
}

fn categorize_secret_storage(error: &SecretStorageError) -> Option<ErrorCode> {
    match error {
        SecretStorageError::Sdk(error) => categorize_sdk(error),
        SecretStorageError::Storage(error) => categorize_crypto_store(error),
        _ => None,
    }
}

fn categorize_crypto_store(error: &CryptoStoreError) -> Option<ErrorCode> {
    match error {
        CryptoStoreError::Io(error) => categorize_io(error),
        _ => None,
    }
}

fn categorize_request_verification(error: &RequestVerificationError) -> Option<ErrorCode> {
    match error {
        RequestVerificationError::Sdk(error) => categorize_sdk(error),
        _ => None,
    }
}

fn categorize_event_cache(error: &EventCacheError) -> Option<ErrorCode> {
    match error {
        EventCacheError::PaginationError(error) => categorize_sdk(error),
        EventCacheError::InitialPaginationError(error) => categorize_paginator(error),
        _ => None,
    }
}

fn categorize_paginator(error: &PaginatorError) -> Option<ErrorCode> {
    match error {
        PaginatorError::SdkError(error) => categorize_sdk(error),
        _ => None,
    }
}

fn categorize_media(error: &MediaError) -> Option<ErrorCode> {
    match error {
        MediaError::MediaTooLargeToUpload { .. } => Some(ErrorCode::TooLarge),
        _ => None,
    }
}

fn categorize_reply(error: &ReplyError) -> Option<ErrorCode> {
    match error {
        ReplyError::Fetch(error) => categorize_sdk(error),
        _ => None,
    }
}

fn categorize_room_edit(error: &RoomEditError) -> Option<ErrorCode> {
    match error {
        RoomEditError::Fetch(error) => categorize_sdk(error),
        _ => None,
    }
}

fn categorize_room_send_queue(error: &RoomSendQueueError) -> Option<ErrorCode> {
    match error {
        RoomSendQueueError::RoomNotJoined => Some(ErrorCode::Forbidden),
        RoomSendQueueError::RoomDisappeared => Some(ErrorCode::NotFound),
        _ => None,
    }
}

fn categorize_timeline(error: &TimelineError) -> Option<ErrorCode> {
    match error {
        TimelineError::EventCacheError(error) => categorize_event_cache(error),
        TimelineError::PaginationError(error) => categorize_timeline_pagination(error),
        TimelineError::EditError(error) => categorize_timeline_edit(error),
        TimelineError::ReplyError(error) => categorize_reply(error),
        TimelineError::RedactError(error) => categorize_timeline_redact(error),
        _ => None,
    }
}

fn categorize_timeline_edit(error: &TimelineEditError) -> Option<ErrorCode> {
    match error {
        TimelineEditError::RoomError(error) => categorize_room_edit(error),
        _ => None,
    }
}

fn categorize_timeline_redact(error: &TimelineRedactError) -> Option<ErrorCode> {
    match error {
        TimelineRedactError::HttpError(error) => categorize_http(error),
        _ => None,
    }
}

fn categorize_timeline_pagination(error: &TimelinePaginationError) -> Option<ErrorCode> {
    match error {
        TimelinePaginationError::Pagination(error) => categorize_paginator(error),
        TimelinePaginationError::EventCache(error) => categorize_event_cache(error),
        _ => None,
    }
}

fn categorize_spaces(error: &SpacesError) -> Option<ErrorCode> {
    match error {
        SpacesError::UpdateRelationship(error)
        | SpacesError::UpdateInverseRelationship(error)
        | SpacesError::LeaveSpace(error)
        | SpacesError::LoadRoomMembers(error) => categorize_sdk(error),
        _ => None,
    }
}

fn categorize_thread_list(error: &ThreadListServiceError) -> Option<ErrorCode> {
    match error {
        ThreadListServiceError::Sdk(error) => categorize_sdk(error),
    }
}

#[cfg(test)]
mod tests {
    use super::{
        ClientBuildError, ErrorCode, HubError, OAuthDiscoveryError, OAuthError, PaginatorError,
        RecoveryError, RoomEditError, SecretStorageError, SpacesError, ThreadListServiceError,
        TimelineEditError, TimelineError, TimelinePaginationError, TimelineRedactError, categorize,
    };
    use matrix_sdk::{
        HttpError,
        reqwest::StatusCode,
        ruma::{
            UserId,
            api::{
                client::uiaa::UiaaResponse,
                error::{
                    Error as ApiError, ErrorBody, ErrorKind, FromHttpResponseError,
                    LimitExceededErrorData, StandardErrorBody,
                },
            },
        },
    };
    use std::sync::Arc;

    fn api_error(status: StatusCode, kind: ErrorKind) -> ApiError {
        ApiError::new(
            status,
            ErrorBody::Standard(StandardErrorBody::new(kind, "message".to_owned())),
        )
    }

    fn http_error(status: StatusCode, kind: ErrorKind) -> HttpError {
        let response =
            FromHttpResponseError::Server(UiaaResponse::MatrixError(api_error(status, kind)));
        HttpError::from(response)
    }

    fn sdk_error(status: StatusCode, kind: ErrorKind) -> matrix_sdk::Error {
        matrix_sdk::Error::from(http_error(status, kind))
    }

    #[test]
    fn categorizes_matrix_error_kinds() {
        let cases = [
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
            let error = sdk_error(status, kind);
            assert_eq!(categorize(&error), expected, "{error}");
        }
    }

    #[test]
    fn categorizes_http_errors_directly_and_through_cache() {
        let response = FromHttpResponseError::Server(UiaaResponse::MatrixError(api_error(
            StatusCode::NOT_FOUND,
            ErrorKind::NotFound,
        )));
        let http = HttpError::from(response);
        assert_eq!(categorize(&http), ErrorCode::NotFound);
        let cached = HttpError::Cached(std::sync::Arc::new(http));
        assert_eq!(categorize(&cached), ErrorCode::NotFound);
    }

    #[test]
    fn categorizes_sdk_timeout_and_io() {
        assert_eq!(categorize(&matrix_sdk::Error::Timeout), ErrorCode::Timeout);
        let refused = std::io::Error::from(std::io::ErrorKind::ConnectionRefused);
        assert_eq!(
            categorize(&matrix_sdk::Error::Io(refused)),
            ErrorCode::Network
        );
        assert_eq!(
            categorize(&matrix_sdk::Error::InsufficientData),
            ErrorCode::Unknown
        );
    }

    #[test]
    fn categorizes_wrapped_errors_by_source() {
        #[derive(Debug)]
        struct Wrapper(matrix_sdk::Error);
        impl std::fmt::Display for Wrapper {
            fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                formatter.write_str("wrapper")
            }
        }
        impl std::error::Error for Wrapper {
            fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
                Some(&self.0)
            }
        }
        let error = Wrapper(sdk_error(StatusCode::FORBIDDEN, ErrorKind::Forbidden));
        assert_eq!(categorize(&error), ErrorCode::Forbidden);
    }

    async fn reqwest_error(timeout: bool) -> matrix_sdk::reqwest::Error {
        let Ok(listener) = tokio::net::TcpListener::bind("127.0.0.1:0").await else {
            panic!("failed to bind a local listener");
        };
        let Ok(address) = listener.local_addr() else {
            panic!("listener has no address");
        };
        if !timeout {
            drop(listener);
        }
        let Err(error) = matrix_sdk::reqwest::Client::new()
            .get(format!("http://{address}/"))
            .timeout(std::time::Duration::from_millis(50))
            .send()
            .await
        else {
            panic!("request to {address} unexpectedly succeeded");
        };
        error
    }

    fn sdk_from_reqwest(error: matrix_sdk::reqwest::Error) -> matrix_sdk::Error {
        matrix_sdk::Error::from(HttpError::from(error))
    }

    #[tokio::test]
    async fn categorizes_reqwest_failures_through_wrappers() {
        let timeout = reqwest_error(true).await;
        assert!(timeout.is_timeout(), "{timeout}");
        let error =
            RecoveryError::SecretStorage(SecretStorageError::Sdk(sdk_from_reqwest(timeout)));
        assert_eq!(categorize(&error), ErrorCode::Timeout);

        let error = ClientBuildError::Http(HttpError::from(reqwest_error(false).await));
        assert_eq!(categorize(&error), ErrorCode::Network);

        let error = OAuthError::Discovery(OAuthDiscoveryError::Http(HttpError::from(
            reqwest_error(false).await,
        )));
        assert_eq!(categorize(&error), ErrorCode::Network);
    }

    #[test]
    fn categorizes_recovery_errors() {
        let error = RecoveryError::Sdk(sdk_error(
            StatusCode::TOO_MANY_REQUESTS,
            ErrorKind::LimitExceeded(LimitExceededErrorData::new()),
        ));
        assert_eq!(categorize(&error), ErrorCode::RateLimited);
        assert_eq!(
            HubError::sdk("Failed to recover", &error).code,
            ErrorCode::RateLimited
        );
        assert_eq!(
            categorize(&RecoveryError::BackupExistsOnServer),
            ErrorCode::Unknown
        );
    }

    #[test]
    fn categorizes_timeline_errors() {
        let redact = TimelineError::RedactError(TimelineRedactError::HttpError(http_error(
            StatusCode::NOT_FOUND,
            ErrorKind::NotFound,
        )));
        assert_eq!(categorize(&redact), ErrorCode::NotFound);

        let paginate = TimelineError::PaginationError(TimelinePaginationError::Pagination(
            PaginatorError::SdkError(Arc::new(sdk_error(
                StatusCode::FORBIDDEN,
                ErrorKind::Forbidden,
            ))),
        ));
        assert_eq!(categorize(&paginate), ErrorCode::Forbidden);

        let edit = TimelineError::EditError(TimelineEditError::RoomError(RoomEditError::Fetch(
            Box::new(sdk_error(StatusCode::BAD_GATEWAY, ErrorKind::Unknown)),
        )));
        assert_eq!(categorize(&edit), ErrorCode::Server);

        assert_eq!(
            categorize(&TimelineError::UnsupportedEvent),
            ErrorCode::Unknown
        );
    }

    #[test]
    fn categorizes_errors_held_outside_the_source_chain() {
        let leave = SpacesError::LeaveSpace(sdk_error(StatusCode::FORBIDDEN, ErrorKind::Forbidden));
        assert_eq!(categorize(&leave), ErrorCode::Forbidden);

        let discovery = ClientBuildError::AutoDiscovery(FromHttpResponseError::Server(
            UiaaResponse::MatrixError(api_error(StatusCode::NOT_FOUND, ErrorKind::NotFound)),
        ));
        assert_eq!(categorize(&discovery), ErrorCode::NotFound);

        let threads = ThreadListServiceError::Sdk(matrix_sdk::Error::Timeout);
        assert_eq!(categorize(&threads), ErrorCode::Timeout);

        let boxed = matrix_sdk::Error::UnknownError(Box::new(matrix_sdk::Error::Timeout));
        assert_eq!(categorize(&boxed), ErrorCode::Timeout);
    }

    #[test]
    fn categorizes_local_errors() {
        let Err(parse) = UserId::parse("not a user id") else {
            panic!("invalid user ID parsed");
        };
        assert_eq!(categorize(&parse), ErrorCode::Invalid);
        assert_eq!(
            categorize(&matrix_sdk::Error::Identifier(parse)),
            ErrorCode::Invalid
        );
        assert_eq!(
            categorize(&OAuthError::Discovery(OAuthDiscoveryError::NotSupported)),
            ErrorCode::Unsupported
        );
        let Err(json) = serde_json::from_str::<u32>("x") else {
            panic!("invalid JSON parsed");
        };
        assert_eq!(categorize(&json), ErrorCode::Unknown);
    }

    #[test]
    fn sdk_helper_keeps_context_and_details() {
        let error = HubError::sdk(
            "Failed to send message",
            &sdk_error(StatusCode::FORBIDDEN, ErrorKind::Forbidden),
        );
        assert_eq!(error.code, ErrorCode::Forbidden);
        assert_eq!(
            error.message,
            "Failed to send message: the server returned an error: [403 / M_FORBIDDEN] message"
        );
    }

    #[test]
    fn categorizes_send_queue_errors() {
        use matrix_sdk::send_queue::RoomSendQueueError;

        assert_eq!(
            HubError::sdk("Failed", &RoomSendQueueError::RoomNotJoined).code,
            ErrorCode::Forbidden
        );
        assert_eq!(
            HubError::sdk("Failed", &RoomSendQueueError::RoomDisappeared).code,
            ErrorCode::NotFound
        );
    }

    #[test]
    fn plain_strings_are_unknown() {
        assert_eq!(HubError::from("Room not found").code, ErrorCode::Unknown);
    }
}
