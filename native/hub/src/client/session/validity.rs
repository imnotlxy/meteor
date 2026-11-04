//! Decides whether a failure while restoring or refreshing the stored session
//! proves the session is gone for good, or is a transient problem (network,
//! server outage, busy disk) after which the session must be kept so the next
//! attempt can succeed. Only typed matches are used, never error messages.

use crate::error::find_in_chain;
use matrix_sdk::{
    ClientBuildError, HttpError, RefreshTokenError, StoreError,
    authentication::oauth::{
        OAuthError,
        error::{BasicErrorResponseType, RequestTokenError},
    },
    encryption::{CryptoStoreError, OlmError},
    ruma::api::error::ErrorKind,
};
use std::error::Error;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::client) enum SessionValidity {
    /// The server rejected the session or the local data can never be loaded
    /// again, so the stored session must be removed.
    Invalid,
    /// Retrying later may succeed; the stored session must be kept.
    Kept,
}

use SessionValidity::{Invalid, Kept};

/// `ClientBuilder::build` with a fixed homeserver URL and native sliding sync
/// makes no requests, so in practice only the local store can fail here.
pub(in crate::client) fn classify_build_error(error: &ClientBuildError) -> SessionValidity {
    match error {
        ClientBuildError::MissingHomeserver
        | ClientBuildError::InvalidServerName
        | ClientBuildError::Url(_) => Invalid,
        ClientBuildError::Http(error) => classify_http_error(error),
        ClientBuildError::SqliteStore(error) => classify_by_sqlite_cause(error),
        ClientBuildError::AutoDiscovery(_) | ClientBuildError::SlidingSyncVersion(_) => Kept,
    }
}

/// `Client::restore_session` only loads the local stores, but its error type
/// also covers requests in case the SDK starts making them.
pub(in crate::client) fn classify_restore_error(error: &matrix_sdk::Error) -> SessionValidity {
    match error {
        matrix_sdk::Error::Http(error) => classify_http_error(error),
        matrix_sdk::Error::Identifier(_)
        | matrix_sdk::Error::Url(_)
        | matrix_sdk::Error::SerdeJson(_) => Invalid,
        matrix_sdk::Error::StateStore(error) => classify_state_store_error(error),
        matrix_sdk::Error::CryptoStoreError(error) => classify_crypto_store_error(error),
        matrix_sdk::Error::OlmError(error) => match error.as_ref() {
            OlmError::Store(error) => classify_crypto_store_error(error),
            other => classify_by_sqlite_cause(other),
        },
        other => classify_by_sqlite_cause(other),
    }
}

/// A soft logout leaves the device intact and can be fixed by refreshing the
/// token, so only a hard `M_UNKNOWN_TOKEN` proves the session was revoked.
pub(in crate::client) fn classify_http_error(error: &HttpError) -> SessionValidity {
    match error.client_api_error_kind() {
        Some(ErrorKind::UnknownToken(data)) if !data.soft_logout => Invalid,
        _ => match error {
            HttpError::RefreshToken(error) => classify_refresh_error(error),
            HttpError::Cached(error) => classify_http_error(error),
            _ => Kept,
        },
    }
}

/// The refresh endpoint answers with `M_UNKNOWN_TOKEN` (Matrix auth) or
/// `invalid_grant` (OAuth 2.0) once the refresh token itself is revoked.
pub(in crate::client) fn classify_refresh_error(error: &RefreshTokenError) -> SessionValidity {
    match error {
        RefreshTokenError::RefreshTokenRequired => Invalid,
        RefreshTokenError::MatrixAuth(error) => match error.client_api_error_kind() {
            Some(ErrorKind::UnknownToken(_)) => Invalid,
            _ => Kept,
        },
        RefreshTokenError::OAuth(error) => match error.as_ref() {
            OAuthError::RefreshToken(RequestTokenError::ServerResponse(response))
                if *response.error() == BasicErrorResponseType::InvalidGrant =>
            {
                Invalid
            }
            _ => Kept,
        },
    }
}

fn classify_state_store_error(error: &StoreError) -> SessionValidity {
    match error {
        StoreError::Json(_)
        | StoreError::Identifier(_)
        | StoreError::Codec(_)
        | StoreError::UnsupportedDatabaseVersion(..) => Invalid,
        other => classify_by_sqlite_cause(other),
    }
}

fn classify_crypto_store_error(error: &CryptoStoreError) -> SessionValidity {
    match error {
        CryptoStoreError::MismatchedAccount { .. } => Invalid,
        other => classify_by_sqlite_cause(other),
    }
}

/// The SQLite store's own error types are private, but their source chain
/// ends in the typed `libsqlite3_sys::Error`. Corruption is permanent, while
/// a busy, full or read-only database may recover.
fn classify_by_sqlite_cause(error: &(dyn Error + 'static)) -> SessionValidity {
    let corrupt = find_in_chain(error, |cause| {
        cause
            .downcast_ref::<libsqlite3_sys::Error>()
            .filter(|sqlite| {
                matches!(
                    sqlite.code,
                    libsqlite3_sys::ErrorCode::DatabaseCorrupt
                        | libsqlite3_sys::ErrorCode::NotADatabase
                )
            })
    });
    if corrupt.is_some() { Invalid } else { Kept }
}

#[cfg(test)]
mod tests {
    use super::{
        Invalid, Kept, classify_build_error, classify_http_error, classify_refresh_error,
        classify_restore_error,
    };
    use matrix_sdk::{
        ClientBuildError, HttpError, RefreshTokenError, RumaApiError, StoreError,
        authentication::oauth::{
            OAuthError,
            error::{BasicErrorResponseType, RequestTokenError, StandardErrorResponse},
        },
        encryption::CryptoStoreError,
        reqwest::StatusCode,
        ruma::{
            api::error::{
                Error as ApiError, ErrorBody, ErrorKind, FromHttpResponseError, StandardErrorBody,
                UnknownTokenErrorData,
            },
            owned_device_id, owned_user_id,
        },
    };
    use std::{fmt, sync::Arc};

    fn server_error(status: StatusCode, kind: ErrorKind) -> HttpError {
        let api_error = ApiError::new(
            status,
            ErrorBody::Standard(StandardErrorBody::new(kind, "message".to_owned())),
        );
        HttpError::from(FromHttpResponseError::Server(RumaApiError::MatrixError(
            api_error,
        )))
    }

    fn unknown_token(soft_logout: bool) -> HttpError {
        let mut data = UnknownTokenErrorData::new();
        data.soft_logout = soft_logout;
        server_error(StatusCode::UNAUTHORIZED, ErrorKind::UnknownToken(data))
    }

    /// Stands in for the SQLite store's private error types, which expose the
    /// SQLite error only through their source chain.
    #[derive(Debug)]
    struct BackendError(libsqlite3_sys::Error);

    impl fmt::Display for BackendError {
        fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
            formatter.write_str("backend")
        }
    }

    impl std::error::Error for BackendError {
        fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
            Some(&self.0)
        }
    }

    fn sqlite_state_store_error(code: i32) -> matrix_sdk::Error {
        StoreError::Backend(Box::new(BackendError(libsqlite3_sys::Error::new(code)))).into()
    }

    #[test]
    fn only_a_hard_unknown_token_revokes_the_session() {
        assert_eq!(classify_http_error(&unknown_token(false)), Invalid);
        assert_eq!(classify_http_error(&unknown_token(true)), Kept);
        assert_eq!(
            classify_restore_error(&matrix_sdk::Error::from(unknown_token(false))),
            Invalid
        );
        assert_eq!(
            classify_build_error(&ClientBuildError::Http(unknown_token(false))),
            Invalid
        );
        assert_eq!(
            classify_http_error(&HttpError::Cached(Arc::new(unknown_token(false)))),
            Invalid
        );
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
            let error = server_error(status, kind);
            assert_eq!(classify_http_error(&error), Kept, "{status}");
            assert_eq!(
                classify_build_error(&ClientBuildError::Http(error)),
                Kept,
                "{status}"
            );
        }
        let Err(json_error) = serde_json::from_str::<()>("{") else {
            panic!("invalid JSON must fail to parse");
        };
        let unparsable_response = HttpError::Api(Box::new(FromHttpResponseError::Deserialization(
            json_error.into(),
        )));
        assert_eq!(classify_http_error(&unparsable_response), Kept);
    }

    #[test]
    fn an_unusable_stored_homeserver_invalidates_the_session() {
        assert_eq!(
            classify_build_error(&ClientBuildError::Url(url::ParseError::EmptyHost)),
            Invalid
        );
        assert_eq!(
            classify_build_error(&ClientBuildError::MissingHomeserver),
            Invalid
        );
    }

    #[test]
    fn only_corrupt_stores_invalidate_the_session() {
        assert_eq!(
            classify_restore_error(&sqlite_state_store_error(libsqlite3_sys::SQLITE_CORRUPT)),
            Invalid
        );
        assert_eq!(
            classify_restore_error(&sqlite_state_store_error(libsqlite3_sys::SQLITE_BUSY)),
            Kept
        );
        assert_eq!(
            classify_restore_error(&sqlite_state_store_error(libsqlite3_sys::SQLITE_FULL)),
            Kept
        );
        assert_eq!(
            classify_restore_error(&StoreError::UnsupportedDatabaseVersion(9, 1).into()),
            Invalid
        );
    }

    #[test]
    fn a_store_of_another_account_invalidates_the_session() {
        let mismatched = CryptoStoreError::MismatchedAccount {
            expected: (owned_user_id!("@a:localhost"), owned_device_id!("A")),
            got: (owned_user_id!("@b:localhost"), owned_device_id!("B")),
        };
        assert_eq!(classify_restore_error(&mismatched.into()), Invalid);
        assert_eq!(
            classify_restore_error(&CryptoStoreError::AccountUnset.into()),
            Kept
        );
    }

    #[test]
    fn a_revoked_refresh_token_invalidates_the_session() {
        assert_eq!(
            classify_refresh_error(&RefreshTokenError::RefreshTokenRequired),
            Invalid
        );
        assert_eq!(
            classify_refresh_error(&RefreshTokenError::MatrixAuth(Arc::new(unknown_token(
                true
            )))),
            Invalid
        );
        assert_eq!(
            classify_refresh_error(&RefreshTokenError::MatrixAuth(Arc::new(server_error(
                StatusCode::SERVICE_UNAVAILABLE,
                ErrorKind::Unknown
            )))),
            Kept
        );
        let oauth_error = |kind| {
            RefreshTokenError::OAuth(Arc::new(OAuthError::RefreshToken(
                RequestTokenError::ServerResponse(StandardErrorResponse::new(kind, None, None)),
            )))
        };
        assert_eq!(
            classify_refresh_error(&oauth_error(BasicErrorResponseType::InvalidGrant)),
            Invalid
        );
        assert_eq!(
            classify_refresh_error(&oauth_error(BasicErrorResponseType::InvalidRequest)),
            Kept
        );
        assert_eq!(
            classify_http_error(&HttpError::RefreshToken(
                RefreshTokenError::RefreshTokenRequired
            )),
            Invalid
        );
    }
}
