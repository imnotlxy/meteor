//! Everything that can go wrong talking to a homeserver, as types.
//!
//! Every decision about a failure reads the variants below. The text of an
//! error is only ever shown or logged: a server's wording and a library's
//! messages change without notice, so nothing here or in any caller may look
//! at them.

use http::StatusCode;
use meteor_dto::{ErrorCode, HubError};
use oauth2::basic::BasicErrorResponseType;
use ruma::api::{
    client::uiaa::{UiaaInfo, UiaaResponse},
    error::{
        DeserializationError, Error as ApiError, ErrorKind, FromHttpResponseError, IntoHttpError,
        RetryAfter,
    },
};
use std::{
    error::Error as StdError,
    fmt, io,
    sync::Arc,
    time::{Duration, SystemTime},
};

/// A failed request or login step. Cheap to clone, as every caller waiting on
/// one shared token refresh gets the same failure.
#[derive(Clone, Debug, thiserror::Error)]
#[non_exhaustive]
pub enum NetError {
    /// The request could not be put together; nothing was sent.
    #[error("the request could not be built: {0}")]
    Request(Arc<IntoHttpError>),
    /// No answer from the server.
    #[error(transparent)]
    Transport(#[from] TransportError),
    /// The server answered with a Matrix error.
    #[error("the server returned an error: {0}")]
    Api(ApiError),
    /// The server wants to be left alone for now, whatever its body says.
    #[error("the server asks to wait: {}", .0.status)]
    Throttled(Throttled),
    /// A request with a body was redirected. Its body may hold a password or a
    /// token, which only the server it was meant for gets to see.
    #[error("the server redirected a request that does not follow redirects: {status}")]
    Redirected { status: StatusCode },
    /// The server wants user-interactive authentication first.
    #[error("the server requires further authentication")]
    Uiaa(Box<UiaaInfo>),
    /// The answer is not what the endpoint answers with.
    #[error("the server's answer could not be read: {0}")]
    UnreadableAnswer(Arc<DeserializationError>),
    /// The request needs an access token and there is no session.
    #[error("not signed in")]
    NotSignedIn,
    /// The access token was rejected and could not be replaced.
    #[error(transparent)]
    Refresh(#[from] RefreshError),
    /// An OAuth 2.0 step failed.
    #[error(transparent)]
    OAuth(#[from] OAuthError),
    /// `meteor_session.json` could not be read or written, which says nothing
    /// about the session itself.
    #[error("the stored session could not be accessed: {0}")]
    Storage(Arc<io::Error>),
    /// What the user entered cannot be a server name or homeserver URL.
    #[error("not a server name or homeserver URL")]
    InvalidServerAddress,
}

/// An answer asking to come back later. This is read off the HTTP answer, as
/// what stands in front of a homeserver limits requests in its own words: an
/// HTML page, or a Matrix error of no particular kind.
#[derive(Clone, Debug)]
pub struct Throttled {
    pub status: StatusCode,
    /// The answer's `Retry-After` header.
    pub retry_after: Option<RetryAfter>,
    /// What the body adds, if it is a Matrix error.
    pub matrix: Option<ApiError>,
}

impl Throttled {
    /// A 429 always is one, and a server error when it says how long to wait.
    pub(crate) fn in_answer(status: StatusCode, headers: &http::HeaderMap) -> Option<Self> {
        let retry_after = headers
            .get(http::header::RETRY_AFTER)
            .and_then(|value| RetryAfter::try_from(value).ok());
        let waiting_helps = status == StatusCode::TOO_MANY_REQUESTS
            || (status.is_server_error() && retry_after.is_some());
        waiting_helps.then_some(Self {
            status,
            retry_after,
            matrix: None,
        })
    }

    /// The whole failure, given what the body of the answer turned out as.
    pub(crate) fn with_body(self, failure: NetError) -> NetError {
        let matrix = match failure {
            NetError::Api(error) => Some(error),
            _ => None,
        };
        NetError::Throttled(Self { matrix, ..self })
    }
}

/// A request that got no answer.
#[derive(Clone, Debug, thiserror::Error)]
#[error("{source}")]
pub struct TransportError {
    pub kind: TransportErrorKind,
    #[source]
    source: Arc<reqwest::Error>,
}

/// What became of a request that got no answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TransportErrorKind {
    Timeout,
    Network,
    /// The two ends can't agree on TLS: a certificate that isn't trusted, or
    /// nothing in common to speak. The same attempt gets the same refusal.
    TlsRefused,
}

impl From<reqwest::Error> for TransportError {
    fn from(error: reqwest::Error) -> Self {
        let kind = if is_tls_refusal(&error) {
            TransportErrorKind::TlsRefused
        } else if error.is_timeout() {
            TransportErrorKind::Timeout
        } else {
            TransportErrorKind::Network
        };
        Self {
            kind,
            source: Arc::new(error),
        }
    }
}

/// A connection broken off during the handshake is an `io::Error` of its own
/// and no refusal.
fn is_tls_refusal(error: &(dyn StdError + 'static)) -> bool {
    let mut cause = Some(error);
    while let Some(error) = cause {
        if let Some(tls) = error.downcast_ref::<rustls::Error>() {
            return matches!(
                tls,
                rustls::Error::InvalidCertificate(_)
                    | rustls::Error::InvalidCertRevocationList(_)
                    | rustls::Error::NoCertificatesPresented
                    | rustls::Error::PeerIncompatible(_)
            );
        }
        // `io::Error::source` skips the error it wraps.
        cause = match error
            .downcast_ref::<io::Error>()
            .and_then(io::Error::get_ref)
        {
            Some(wrapped) => Some(wrapped as &(dyn StdError + 'static)),
            None => error.source(),
        };
    }
    false
}

impl From<reqwest::Error> for NetError {
    fn from(error: reqwest::Error) -> Self {
        Self::Transport(error.into())
    }
}

impl From<io::Error> for NetError {
    fn from(error: io::Error) -> Self {
        Self::Storage(Arc::new(error))
    }
}

impl From<IntoHttpError> for NetError {
    fn from(error: IntoHttpError) -> Self {
        match error {
            IntoHttpError::Authentication(_) => Self::NotSignedIn,
            other => Self::Request(Arc::new(other)),
        }
    }
}

/// Why rejected tokens could not be replaced.
#[derive(Clone, Debug, thiserror::Error)]
#[non_exhaustive]
pub enum RefreshError {
    /// The session has no refresh token to spend.
    #[error("the session has no refresh token")]
    NoRefreshToken,
    /// The server turned the refresh token itself down.
    #[error("the server rejected the refresh token: {0}")]
    Rejected(RefreshRejection),
    /// Trying again later may work.
    #[error("refreshing the access token failed: {0}")]
    Failed(Box<NetError>),
}

/// The server's words for a refresh token it no longer accepts.
#[derive(Clone, Debug, thiserror::Error)]
pub enum RefreshRejection {
    #[error("{0}")]
    Matrix(ApiError),
    #[error("{0}")]
    OAuth(OAuthTokenError),
}

/// An OAuth 2.0 step that failed.
#[derive(Clone, Debug, thiserror::Error)]
#[non_exhaustive]
pub enum OAuthError {
    /// The homeserver has no authorization server, or the authorization
    /// server does not register clients dynamically.
    #[error("the server does not support OAuth 2.0 login")]
    NotSupported,
    /// The authorization server does not say that it registers users who are
    /// sent to it for a new account.
    #[error("the server does not offer to create accounts")]
    RegistrationNotOffered,
    /// The authorization server's metadata could not be fetched.
    #[error("the authorization server metadata could not be fetched: {0}")]
    Metadata(Box<NetError>),
    /// The metadata names endpoints that cannot be used.
    #[error("the authorization server metadata is invalid: {0}")]
    InvalidMetadata(String),
    /// Registering the client failed.
    #[error("client registration failed: {0}")]
    Registration(OAuthTokenError),
    /// The user turned the login down at the authorization server.
    #[error("the authorization was cancelled")]
    Cancelled,
    /// The browser came back with something that is no answer to this login.
    #[error("the redirect is not an answer to this login")]
    InvalidRedirect,
    /// The authorization server refused the login with `error`.
    #[error("the authorization failed: {error}")]
    Denied {
        error: String,
        description: Option<String>,
    },
    /// Exchanging the authorization code failed.
    #[error("exchanging the authorization code failed: {0}")]
    CodeExchange(OAuthTokenError),
    /// Asking for a device code failed.
    #[error("asking for a device code failed: {0}")]
    DeviceAuthorization(OAuthTokenError),
    /// Nobody approved the device code for as long as the server kept it.
    #[error("the device code expired")]
    DeviceCodeExpired,
    /// Refreshing the access token failed.
    #[error("refreshing the OAuth token failed: {0}")]
    Refresh(OAuthTokenError),
    /// Revoking the session's token failed.
    #[error("revoking the token failed: {0}")]
    Revocation(OAuthTokenError),
}

/// A failed request to an OAuth 2.0 endpoint.
#[derive(Clone, Debug, thiserror::Error)]
#[non_exhaustive]
pub enum OAuthTokenError {
    /// The endpoint answered with a standard OAuth 2.0 error.
    #[error("{kind:?}: {description}")]
    Server {
        kind: BasicErrorResponseType,
        description: String,
    },
    /// No answer from the endpoint.
    #[error(transparent)]
    Transport(#[from] TransportError),
    /// An answer that is no OAuth 2.0 response.
    #[error("{0}")]
    Unreadable(String),
}

impl OAuthTokenError {
    fn code(&self) -> ErrorCode {
        match self {
            Self::Server { .. } | Self::Unreadable(_) => ErrorCode::Unknown,
            Self::Transport(error) => transport_code(error.kind),
        }
    }
}

impl NetError {
    /// The most specific [`ErrorCode`] the failure stands for.
    pub fn code(&self) -> ErrorCode {
        match self {
            Self::Request(_) => ErrorCode::Invalid,
            Self::Transport(error) => transport_code(error.kind),
            Self::Api(error) => api_code(error),
            Self::Throttled(throttled) => status_code(throttled.status),
            Self::Redirected { .. } => ErrorCode::Unknown,
            Self::Uiaa(info) => match &info.auth_error {
                Some(error) => kind_code(&error.kind).unwrap_or(ErrorCode::Unknown),
                None => ErrorCode::Forbidden,
            },
            Self::UnreadableAnswer(_) => ErrorCode::Unknown,
            Self::NotSignedIn => ErrorCode::Forbidden,
            Self::Refresh(error) => match error {
                RefreshError::NoRefreshToken => ErrorCode::Forbidden,
                RefreshError::Rejected(RefreshRejection::Matrix(error)) => api_code(error),
                RefreshError::Rejected(RefreshRejection::OAuth(error)) => error.code(),
                RefreshError::Failed(error) => error.code(),
            },
            Self::OAuth(error) => match error {
                OAuthError::NotSupported => ErrorCode::Unsupported,
                OAuthError::Cancelled => ErrorCode::LoginCancelled,
                OAuthError::InvalidRedirect => ErrorCode::Invalid,
                OAuthError::Metadata(error) => error.code(),
                OAuthError::DeviceCodeExpired => ErrorCode::Timeout,
                OAuthError::Registration(error)
                | OAuthError::DeviceAuthorization(error)
                | OAuthError::CodeExchange(error)
                | OAuthError::Refresh(error)
                | OAuthError::Revocation(error) => error.code(),
                OAuthError::InvalidMetadata(_)
                | OAuthError::Denied { .. }
                | OAuthError::RegistrationNotOffered => ErrorCode::Unknown,
            },
            Self::Storage(error) => io_code(error),
            Self::InvalidServerAddress => ErrorCode::InvalidServerAddress,
        }
    }

    /// Like [`Self::code`], for the answer to a login request. Only there does
    /// a refusal mean that the credentials were wrong; anything else the
    /// server refuses, such as a login on a server over its user limit, stays
    /// `Forbidden`.
    pub fn login_code(&self) -> ErrorCode {
        match self.api_kind() {
            Some(ErrorKind::Forbidden | ErrorKind::Unauthorized) => ErrorCode::IncorrectPassword,
            Some(ErrorKind::UserDeactivated) => ErrorCode::UserDeactivated,
            Some(ErrorKind::UserLocked) => ErrorCode::UserLocked,
            _ => self.code(),
        }
    }

    /// Like [`Self::code`], for a request to an address that may not be a
    /// Matrix homeserver at all: what would be a rejected request on a
    /// homeserver then means that something else answers there.
    pub fn server_address_code(&self) -> ErrorCode {
        if matches!(self, Self::UnreadableAnswer(_)) {
            return ErrorCode::NotMatrixServer;
        }
        match self.code() {
            ErrorCode::NotFound
            | ErrorCode::Invalid
            | ErrorCode::Forbidden
            | ErrorCode::Unsupported => ErrorCode::NotMatrixServer,
            code => code,
        }
    }

    /// Whether sending the same request again can help.
    pub fn is_transient(&self) -> bool {
        !matches!(self, Self::UnreadableAnswer(_))
            && matches!(
                self.code(),
                ErrorCode::Network
                    | ErrorCode::Timeout
                    | ErrorCode::RateLimited
                    | ErrorCode::Server
            )
    }

    /// The Matrix error code of a server's answer.
    pub fn api_kind(&self) -> Option<&ErrorKind> {
        match self {
            Self::Api(error) => error.error_kind(),
            Self::Throttled(throttled) => throttled.matrix.as_ref()?.error_kind(),
            _ => None,
        }
    }

    /// The status of a server's answer.
    pub fn status(&self) -> Option<StatusCode> {
        match self {
            Self::Api(error) => Some(error.status_code),
            Self::Throttled(throttled) => Some(throttled.status),
            Self::Redirected { status } => Some(*status),
            Self::Uiaa(_) => Some(StatusCode::UNAUTHORIZED),
            _ => None,
        }
    }

    /// The challenge the server answered with.
    pub fn uiaa(&self) -> Option<&UiaaInfo> {
        match self {
            Self::Uiaa(info) => Some(info),
            _ => None,
        }
    }

    /// `"{context}: {full chain}"` with the failure's [`Self::code`].
    pub fn to_hub(&self, context: &str) -> HubError {
        self.hub_with_code(context, self.code())
    }

    /// [`Self::to_hub`] with the code of [`Self::login_code`].
    pub fn to_hub_login(&self, context: &str) -> HubError {
        self.hub_with_code(context, self.login_code())
    }

    /// [`Self::to_hub`] with the code of [`Self::server_address_code`].
    pub fn to_hub_server_address(&self, context: &str) -> HubError {
        self.hub_with_code(context, self.server_address_code())
    }

    pub(crate) fn hub_with_code(&self, context: &str, code: ErrorCode) -> HubError {
        HubError::new(code, format!("{context}: {}", describe_error(self)))
    }

    /// Whether the server rejected the access token.
    pub fn is_unknown_token(&self) -> bool {
        matches!(self.api_kind(), Some(ErrorKind::UnknownToken(_)))
    }

    /// How long the server asks to wait, if it said. The header counts for
    /// more than the body: it is what the outermost server in the way said.
    pub fn retry_after(&self) -> Option<Duration> {
        if let Self::Refresh(RefreshError::Failed(failure)) = self {
            return failure.retry_after();
        }
        let header = match self {
            Self::Throttled(throttled) => throttled.retry_after,
            _ => None,
        };
        let asked = header.or_else(|| match self.api_kind() {
            Some(ErrorKind::LimitExceeded(data)) => data.retry_after,
            _ => None,
        })?;
        match asked {
            RetryAfter::Delay(delay) => Some(delay),
            RetryAfter::DateTime(at) => at.duration_since(SystemTime::now()).ok(),
        }
    }
}

/// Whether a failure proves that the session is gone for good. Only that may
/// remove a stored session: everything else can pass.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SessionValidity {
    /// The server rejected the session, so the stored session must go.
    Invalid,
    /// Trying later may succeed, so the stored session must stay.
    Kept,
}

impl NetError {
    /// The server turned the request away for want of a session: no refresh
    /// helped, or it was never told of one.
    pub fn is_signed_out(&self) -> bool {
        self.session_validity() == SessionValidity::Invalid
            || matches!(self.api_kind(), Some(ErrorKind::MissingToken))
    }

    /// A soft logout leaves the device intact and can be fixed by refreshing
    /// the token, so only a hard `M_UNKNOWN_TOKEN` proves the session revoked,
    /// or the refresh token itself being turned down.
    pub fn session_validity(&self) -> SessionValidity {
        match self {
            Self::Refresh(RefreshError::NoRefreshToken | RefreshError::Rejected(_)) => {
                SessionValidity::Invalid
            }
            _ => match self.api_kind() {
                Some(ErrorKind::UnknownToken(data)) if !data.soft_logout => {
                    SessionValidity::Invalid
                }
                _ => SessionValidity::Kept,
            },
        }
    }
}

fn transport_code(kind: TransportErrorKind) -> ErrorCode {
    match kind {
        TransportErrorKind::Timeout => ErrorCode::Timeout,
        TransportErrorKind::Network | TransportErrorKind::TlsRefused => ErrorCode::Network,
    }
}

fn api_code(error: &ApiError) -> ErrorCode {
    error
        .error_kind()
        .and_then(kind_code)
        .unwrap_or_else(|| status_code(error.status_code))
}

fn kind_code(kind: &ErrorKind) -> Option<ErrorCode> {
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

fn status_code(status: StatusCode) -> ErrorCode {
    match status.as_u16() {
        401 | 403 => ErrorCode::Forbidden,
        404 => ErrorCode::NotFound,
        408 | 504 => ErrorCode::Timeout,
        413 => ErrorCode::TooLarge,
        429 => ErrorCode::RateLimited,
        500..=599 => ErrorCode::Server,
        400..=499 => ErrorCode::Invalid,
        _ => ErrorCode::Unknown,
    }
}

fn io_code(error: &io::Error) -> ErrorCode {
    use io::ErrorKind as Kind;
    match error.kind() {
        Kind::TimedOut => ErrorCode::Timeout,
        Kind::ConnectionRefused
        | Kind::ConnectionReset
        | Kind::ConnectionAborted
        | Kind::NotConnected
        | Kind::BrokenPipe => ErrorCode::Network,
        _ => ErrorCode::Unknown,
    }
}

/// The error and every error behind it on one line, outermost first, for logs
/// and the message of a [`HubError`].
pub fn describe_error(error: &(dyn StdError + 'static)) -> String {
    let mut description = error.to_string();
    let mut current = error.source();
    while let Some(cause) = current {
        let cause_text = cause.to_string();
        if !description.contains(&cause_text) {
            description.push_str(": ");
            description.push_str(&cause_text);
        }
        current = cause.source();
    }
    description
}

/// What an endpoint's error type turns into. Implemented for the two error
/// types the client-server API has.
pub trait EndpointFailure: ruma::api::EndpointError + fmt::Debug {
    fn into_net_error(self) -> NetError;
}

impl EndpointFailure for ApiError {
    fn into_net_error(self) -> NetError {
        NetError::Api(self)
    }
}

impl EndpointFailure for UiaaResponse {
    fn into_net_error(self) -> NetError {
        match self {
            Self::AuthResponse(info) => NetError::Uiaa(Box::new(info)),
            Self::MatrixError(error) => NetError::Api(error),
        }
    }
}

pub(crate) fn response_failure<E: EndpointFailure>(error: FromHttpResponseError<E>) -> NetError {
    match error {
        FromHttpResponseError::Deserialization(error) => {
            NetError::UnreadableAnswer(Arc::new(error))
        }
        FromHttpResponseError::Server(error) => error.into_net_error(),
        // Non-exhaustive for downstream crates: nothing this client could
        // read in a failure of a kind added later.
        other => NetError::Request(Arc::new(IntoHttpError::authentication(format!(
            "unknown failure {other:?}"
        )))),
    }
}

#[cfg(test)]
#[path = "error_tests.rs"]
mod tests;
