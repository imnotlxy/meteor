//! Errors returned to Dart: a machine-readable [`ErrorCode`] that the UI turns
//! into a localized sentence, plus the raw English message, which Dart only
//! shows when the user opted into "Show more error messages".

use matrix_sdk::{
    ClientBuildError, HttpError, RefreshTokenError, RumaApiError,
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
    /// The homeserver turned down the account password a request carried.
    IncorrectPassword,
    /// A login was turned down because the server deactivated the account.
    UserDeactivated,
    /// A login was turned down because the server locked the account.
    UserLocked,
    /// The user turned a login down in the browser.
    LoginCancelled,
    /// A login signed in to an account the app is already signed in to.
    AccountExists,
    /// The homeserver issued a refresh token for a password login, which
    /// Meteor does not support.
    RefreshTokensRequired,
    /// The account's session can't start again; only a new login brings the
    /// account back.
    NeedsSignIn,
    /// A login meant to bring an account back ended up in another one.
    WrongAccount,
    /// Another room folder already goes by the name a save asked for.
    FolderExists,
    /// An image cannot be sent without its metadata, such as the place it was
    /// taken at, unless the user chooses to send the original.
    MetadataNotRemovable,
    /// The room address a request asked for belongs to another room.
    AddressInUse,
    /// What the user entered cannot be a server name or homeserver URL.
    InvalidServerAddress,
    /// The name of the server does not resolve.
    ServerNotFound,
    /// A server answered at the address, but not as a Matrix homeserver.
    NotMatrixServer,
    /// The homeserver answers, yet its sync requests keep failing.
    SyncKeepsFailing,
    Unknown,
}

impl ErrorCode {
    #[cfg(test)]
    pub(crate) const ALL: [Self; 26] = [
        Self::Network,
        Self::Timeout,
        Self::RateLimited,
        Self::Forbidden,
        Self::SessionEnded,
        Self::NotFound,
        Self::TooLarge,
        Self::Unsupported,
        Self::Server,
        Self::Invalid,
        Self::IncorrectPassword,
        Self::UserDeactivated,
        Self::UserLocked,
        Self::LoginCancelled,
        Self::AccountExists,
        Self::RefreshTokensRequired,
        Self::NeedsSignIn,
        Self::WrongAccount,
        Self::FolderExists,
        Self::MetadataNotRemovable,
        Self::AddressInUse,
        Self::InvalidServerAddress,
        Self::ServerNotFound,
        Self::NotMatrixServer,
        Self::SyncKeepsFailing,
        Self::Unknown,
    ];

    /// The name Dart's `HubErrorCode` knows the code by.
    pub fn wire_name(self) -> String {
        match serde_json::to_value(self) {
            Ok(serde_json::Value::String(name)) => name,
            other => unreachable!("a unit variant serializes to its name, not {other:?}"),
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

    /// Like [`HubError::sdk`], for a request that checks whether an address
    /// is a Matrix homeserver; see [`categorize_server_address`].
    pub fn server_address<E: StdError + 'static>(context: &str, error: &E) -> Self {
        Self::new(
            categorize_server_address(error),
            format!("{context}: {}", crate::client::describe_error(error)),
        )
    }
}

impl fmt::Display for HubError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.message)
    }
}

/// Finds the most specific category by downcasting the error and every error
/// behind it to known types. Anything unrecognized is `Unknown`.
pub fn categorize(error: &(dyn StdError + 'static)) -> ErrorCode {
    find_in_chain(error, own_category).unwrap_or(ErrorCode::Unknown)
}

/// Whether sending the same request again can help, which is what the send
/// queue asks of an attachment's upload: its own answer is private to the SDK.
pub fn is_transient(error: &(dyn StdError + 'static)) -> bool {
    find_in_chain(error, unreadable_answer).is_none()
        && matches!(
            categorize(error),
            ErrorCode::Network | ErrorCode::Timeout | ErrorCode::RateLimited | ErrorCode::Server
        )
}

/// Like [`categorize`], for a request to an address that may not be a Matrix
/// homeserver at all: what would be a rejected request on a homeserver then
/// means that something else answers there.
pub fn categorize_server_address(error: &(dyn StdError + 'static)) -> ErrorCode {
    if find_in_chain(error, unreadable_answer).is_some() {
        return ErrorCode::NotMatrixServer;
    }
    match categorize(error) {
        ErrorCode::NotFound
        | ErrorCode::Invalid
        | ErrorCode::Forbidden
        | ErrorCode::Unsupported => ErrorCode::NotMatrixServer,
        code => code,
    }
}

/// Like [`categorize`], for the answer to a login request. Only there does a
/// refusal mean that the credentials were wrong; anything else the server
/// refuses, such as a login on a server over its user limit, stays `Forbidden`.
pub fn categorize_login(error: &matrix_sdk::Error) -> ErrorCode {
    match error.client_api_error_kind() {
        Some(ErrorKind::Forbidden | ErrorKind::Unauthorized) => ErrorCode::IncorrectPassword,
        Some(ErrorKind::UserDeactivated) => ErrorCode::UserDeactivated,
        Some(ErrorKind::UserLocked) => ErrorCode::UserLocked,
        _ => categorize(error),
    }
}

fn unreadable_answer(error: &(dyn StdError + 'static)) -> Option<()> {
    match error.downcast_ref::<FromHttpResponseError<RumaApiError>>() {
        Some(FromHttpResponseError::Deserialization(_)) => Some(()),
        _ => None,
    }
}

/// Calls `visit` on `error` and then on each error behind it, outermost
/// first, until it returns `Some`.
///
/// `#[error(transparent)]` variants forward `source()` to the wrapped error's
/// own source, and some variants hold an error without exposing it as a
/// source at all, so the errors that wrapper enums hold are followed
/// explicitly, and `source()` only for the others.
pub fn find_in_chain<'a, T>(
    error: &'a (dyn StdError + 'static),
    mut visit: impl FnMut(&'a (dyn StdError + 'static)) -> Option<T>,
) -> Option<T> {
    let mut current = Some(error);
    while let Some(error) = current {
        if let Some(found) = visit(error) {
            return Some(found);
        }
        current = held_error(error).or_else(|| error.source());
    }
    None
}

/// Hands `$error`, downcast to the first matching type, to that type's arm
/// and returns what the arm evaluates to.
macro_rules! dispatch {
    ($error:expr, $($error_type:ty => |$typed:ident| $handle:expr),+ $(,)?) => {
        $(
            if let Some($typed) = $error.downcast_ref::<$error_type>() {
                return $handle;
            }
        )+
    };
}

/// The category `error` itself stands for, regardless of what it wraps.
fn own_category(error: &(dyn StdError + 'static)) -> Option<ErrorCode> {
    dispatch! {
        error,
        matrix_sdk::Error => |error| match error {
            matrix_sdk::Error::Timeout => Some(ErrorCode::Timeout),
            matrix_sdk::Error::AuthenticationRequired => Some(ErrorCode::Forbidden),
            _ => None,
        },
        FromHttpResponseError<UiaaResponse> => |error| Some(categorize_response(error)),
        matrix_sdk::reqwest::Error => |error| Some(categorize_reqwest(error)),
        Box<matrix_sdk::reqwest::Error> => |error| Some(categorize_reqwest(error)),
        ApiError => |error| Some(categorize_api(error)),
        std::io::Error => |error| categorize_io(error),
        tokio::time::error::Elapsed => |_elapsed| Some(ErrorCode::Timeout),
        IdParseError => |_parse| Some(ErrorCode::Invalid),
        ClientBuildError => |error| match error {
            ClientBuildError::InvalidServerName => Some(ErrorCode::Invalid),
            _ => None,
        },
        RefreshTokenError => |error| match error {
            RefreshTokenError::MatrixAuth(_) | RefreshTokenError::OAuth(_) => None,
            _ => Some(ErrorCode::Forbidden),
        },
        OAuthDiscoveryError => |error| match error {
            OAuthDiscoveryError::NotSupported => Some(ErrorCode::Unsupported),
            _ => None,
        },
        OAuthClientRegistrationError => |error| match error {
            OAuthClientRegistrationError::NotSupported => Some(ErrorCode::Unsupported),
            _ => None,
        },
        OAuthAuthorizationCodeError => |error| match error {
            OAuthAuthorizationCodeError::Cancelled => Some(ErrorCode::LoginCancelled),
            _ => None,
        },
        MediaError => |error| match error {
            MediaError::MediaTooLargeToUpload { .. } => Some(ErrorCode::TooLarge),
            _ => None,
        },
        TimelineError => |error| match error {
            TimelineError::EventNotInTimeline(_) => Some(ErrorCode::NotFound),
            TimelineError::UnsupportedEvent => Some(ErrorCode::Unsupported),
            TimelineError::InvalidAttachmentData | TimelineError::InvalidAttachmentFileName => {
                Some(ErrorCode::Invalid)
            }
            _ => None,
        },
        TimelineRedactError => |error| match error {
            TimelineRedactError::ItemNotFound(_) => Some(ErrorCode::NotFound),
            _ => None,
        },
        RoomSendQueueError => |error| match error {
            RoomSendQueueError::RoomNotJoined => Some(ErrorCode::Forbidden),
            RoomSendQueueError::RoomDisappeared => Some(ErrorCode::NotFound),
            _ => None,
        },
    }
    None
}

type Held<'a> = Option<&'a (dyn StdError + 'static)>;

/// The error a wrapper enum's variant holds, which its `source()` may skip.
fn held_error<'a>(error: &'a (dyn StdError + 'static)) -> Held<'a> {
    dispatch! {
        error,
        matrix_sdk::Error => |error| held_by_sdk(error),
        Arc<matrix_sdk::Error> => |error| Some(error.as_ref() as &(dyn StdError + 'static)),
        HttpError => |error| held_by_http(error),
        Arc<HttpError> => |error| Some(error.as_ref() as &(dyn StdError + 'static)),
        ClientBuildError => |error| match error {
            ClientBuildError::AutoDiscovery(error) => Some(error as &(dyn StdError + 'static)),
            ClientBuildError::Http(error) => Some(error),
            _ => None,
        },
        RefreshTokenError => |error| match error {
            RefreshTokenError::MatrixAuth(error) => Some(&**error as &(dyn StdError + 'static)),
            RefreshTokenError::OAuth(error) => Some(&**error),
            _ => None,
        },
        OAuthError => |error| match error {
            OAuthError::Discovery(error) => Some(error as &(dyn StdError + 'static)),
            OAuthError::ClientRegistration(error) => Some(error),
            OAuthError::AuthorizationCode(error) => Some(error),
            OAuthError::RefreshToken(error) => Some(error),
            OAuthError::Logout(error) => Some(error),
            _ => None,
        },
        OAuthDiscoveryError => |error| match error {
            OAuthDiscoveryError::Http(error) => Some(error as &(dyn StdError + 'static)),
            OAuthDiscoveryError::Oidc(error) => Some(error),
            _ => None,
        },
        OAuthClientRegistrationError => |error| match error {
            OAuthClientRegistrationError::OAuth(error) => Some(error as &(dyn StdError + 'static)),
            _ => None,
        },
        OAuthAuthorizationCodeError => |error| match error {
            OAuthAuthorizationCodeError::RequestToken(error) => {
                Some(error as &(dyn StdError + 'static))
            }
            _ => None,
        },
        OAuthTokenRevocationError => |error| match error {
            OAuthTokenRevocationError::Revoke(error) => Some(error as &(dyn StdError + 'static)),
            _ => None,
        },
        RecoveryError => |error| match error {
            RecoveryError::Sdk(error) => Some(error as &(dyn StdError + 'static)),
            RecoveryError::SecretStorage(error) => Some(error),
            _ => None,
        },
        SecretStorageError => |error| match error {
            SecretStorageError::Sdk(error) => Some(error as &(dyn StdError + 'static)),
            SecretStorageError::Storage(error) => Some(error),
            _ => None,
        },
        CryptoStoreError => |error| match error {
            CryptoStoreError::Io(error) => Some(error as &(dyn StdError + 'static)),
            _ => None,
        },
        RequestVerificationError => |error| match error {
            RequestVerificationError::Sdk(error) => Some(error as &(dyn StdError + 'static)),
            _ => None,
        },
        EventCacheError => |error| match error {
            EventCacheError::PaginationError(error) => Some(&**error as &(dyn StdError + 'static)),
            EventCacheError::InitialPaginationError(error) => Some(error),
            _ => None,
        },
        PaginatorError => |error| match error {
            PaginatorError::SdkError(error) => Some(&**error as &(dyn StdError + 'static)),
            _ => None,
        },
        ReplyError => |error| match error {
            ReplyError::Fetch(error) => Some(&**error as &(dyn StdError + 'static)),
            _ => None,
        },
        RoomEditError => |error| match error {
            RoomEditError::Fetch(error) => Some(&**error as &(dyn StdError + 'static)),
            _ => None,
        },
        TimelineError => |error| match error {
            TimelineError::EventCacheError(error) => Some(error as &(dyn StdError + 'static)),
            TimelineError::PaginationError(error) => Some(error),
            TimelineError::EditError(error) => Some(error),
            TimelineError::ReplyError(error) => Some(error),
            TimelineError::RedactError(error) => Some(error),
            TimelineError::SendQueueError(error) => Some(error),
            _ => None,
        },
        TimelineEditError => |error| match error {
            TimelineEditError::RoomError(error) => Some(error as &(dyn StdError + 'static)),
            _ => None,
        },
        TimelineRedactError => |error| match error {
            TimelineRedactError::HttpError(error) => Some(error as &(dyn StdError + 'static)),
            _ => None,
        },
        TimelinePaginationError => |error| match error {
            TimelinePaginationError::Pagination(error) => Some(error as &(dyn StdError + 'static)),
            TimelinePaginationError::EventCache(error) => Some(error),
            _ => None,
        },
        SpacesError => |error| match error {
            SpacesError::UpdateRelationship(error)
            | SpacesError::UpdateInverseRelationship(error)
            | SpacesError::LeaveSpace(error)
            | SpacesError::LoadRoomMembers(error) => Some(error as &(dyn StdError + 'static)),
            _ => None,
        },
        ThreadListServiceError => |error| match error {
            ThreadListServiceError::Sdk(error) => Some(error as &(dyn StdError + 'static)),
        },
    }
    None
}

fn held_by_sdk(error: &matrix_sdk::Error) -> Held<'_> {
    use matrix_sdk::Error as Sdk;
    match error {
        Sdk::Http(error) => Some(&**error),
        Sdk::Io(error) => Some(error),
        Sdk::Identifier(error) => Some(error),
        Sdk::CryptoStoreError(error) => Some(&**error),
        Sdk::OAuth(error) => Some(&**error),
        Sdk::EventCache(error) => Some(&**error),
        Sdk::Media(error) => Some(error),
        Sdk::ReplyError(error) => Some(error),
        Sdk::UnknownError(error) => Some(&**error),
        _ => None,
    }
}

fn held_by_http(error: &HttpError) -> Held<'_> {
    match error {
        HttpError::Reqwest(error) => Some(error),
        HttpError::Api(error) => Some(&**error),
        HttpError::RefreshToken(error) => Some(error),
        HttpError::Cached(error) => Some(&**error),
        _ => None,
    }
}

fn categorize_response(error: &FromHttpResponseError<UiaaResponse>) -> ErrorCode {
    match error {
        FromHttpResponseError::Server(UiaaResponse::MatrixError(error)) => categorize_api(error),
        // A challenge that names no error asks for authentication not given.
        FromHttpResponseError::Server(UiaaResponse::AuthResponse(info)) => info
            .auth_error
            .as_ref()
            .and_then(|error| categorize_kind(&error.kind))
            .unwrap_or(ErrorCode::Forbidden),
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
    error
        .error_kind()
        .and_then(categorize_kind)
        .unwrap_or_else(|| categorize_status(error.status_code.as_u16()))
}

fn categorize_kind(kind: &ErrorKind) -> Option<ErrorCode> {
    match kind {
        ErrorKind::LimitExceeded(_) => Some(ErrorCode::RateLimited),
        ErrorKind::Forbidden | ErrorKind::UnknownToken(_) | ErrorKind::MissingToken => {
            Some(ErrorCode::Forbidden)
        }
        ErrorKind::NotFound => Some(ErrorCode::NotFound),
        ErrorKind::TooLarge => Some(ErrorCode::TooLarge),
        ErrorKind::Unrecognized => Some(ErrorCode::Unsupported),
        ErrorKind::RoomInUse => Some(ErrorCode::AddressInUse),
        _ => None,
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
            let error = sdk_error(status, kind);
            assert_eq!(categorize(&error), expected, "{error}");
        }
    }

    #[test]
    fn only_what_a_second_try_can_fix_is_transient() {
        let is_transient_status = |status, kind| super::is_transient(&sdk_error(status, kind));
        assert!(is_transient_status(
            StatusCode::INTERNAL_SERVER_ERROR,
            ErrorKind::Unknown
        ));
        assert!(is_transient_status(
            StatusCode::TOO_MANY_REQUESTS,
            ErrorKind::LimitExceeded(LimitExceededErrorData::new())
        ));
        assert!(!is_transient_status(
            StatusCode::FORBIDDEN,
            ErrorKind::Forbidden
        ));
        assert!(!is_transient_status(
            StatusCode::PAYLOAD_TOO_LARGE,
            ErrorKind::TooLarge
        ));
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
            ErrorCode::Unsupported
        );

        let gone = TimelineError::RedactError(TimelineRedactError::ItemNotFound(
            matrix_sdk_ui::timeline::TimelineEventItemId::TransactionId("txn".into()),
        ));
        assert_eq!(categorize(&gone), ErrorCode::NotFound);
    }

    #[test]
    fn categorizes_sdk_errors_shared_behind_an_arc() {
        assert_eq!(
            categorize(&Arc::new(matrix_sdk::Error::Timeout)),
            ErrorCode::Timeout
        );
        assert_eq!(
            categorize(&Arc::new(matrix_sdk::Error::AuthenticationRequired)),
            ErrorCode::Forbidden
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

    /// The names `HubErrorCode` in `lib/services/native/hub.dart` parses.
    #[test]
    fn wire_names_match_dart() {
        let names = ErrorCode::ALL.map(ErrorCode::wire_name);
        assert_eq!(
            names,
            [
                "network",
                "timeout",
                "rateLimited",
                "forbidden",
                "sessionEnded",
                "notFound",
                "tooLarge",
                "unsupported",
                "server",
                "invalid",
                "incorrectPassword",
                "userDeactivated",
                "userLocked",
                "loginCancelled",
                "accountExists",
                "refreshTokensRequired",
                "needsSignIn",
                "wrongAccount",
                "folderExists",
                "metadataNotRemovable",
                "addressInUse",
                "invalidServerAddress",
                "serverNotFound",
                "notMatrixServer",
                "syncKeepsFailing",
                "unknown",
            ]
        );
    }

    #[test]
    fn follows_errors_that_wrappers_hold_outside_their_source() {
        let error = TimelineError::RedactError(TimelineRedactError::HttpError(http_error(
            StatusCode::NOT_FOUND,
            ErrorKind::NotFound,
        )));
        let found = super::find_in_chain(&error, |cause| cause.downcast_ref::<HttpError>());
        assert!(found.is_some(), "{error:?}");
    }
}
