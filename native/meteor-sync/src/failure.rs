//! Why an exchange failed and what to do about it.

use http::StatusCode;
use ruma::api::error::{Error, ErrorKind, RetryAfter};
use serde::{Deserialize, Serialize};
use std::time::{Duration, SystemTime};

const BACKOFF_BASE: Duration = Duration::from_secs(1);
const BACKOFF_MAX: Duration = Duration::from_secs(10);

/// How an exchange failed, told apart by type alone.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum SyncFailure {
    /// `M_UNKNOWN_POS`: the server dropped this connection's position. The
    /// only failure that says anything about the position.
    UnknownPos,
    /// The access token is gone for good; a refresh already failed.
    InvalidSession,
    /// No answer came: DNS, connection, TLS or timeout.
    Transport,
    /// The server cannot answer for now.
    Unavailable { status: u16 },
    /// The server turned this request down, e.g. over a parameter or a
    /// feature it lacks, which sending it again does not change.
    Rejected {
        status: u16,
        errcode: Option<String>,
    },
    /// What came back is not a sync response. `detail` is for diagnostics
    /// and never to be matched on.
    Malformed { detail: String },
    #[serde(rename_all = "camelCase")]
    RateLimited { retry_after: Option<EarliestRetry> },
}

/// When the server allows the next request, in the form it said so. Turning
/// a date into a wait takes the clock of the runtime.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum EarliestRetry {
    After(Duration),
    At(SystemTime),
}

impl SyncFailure {
    /// The failure a Matrix error answer stands for.
    pub fn from_error(error: &Error) -> Self {
        let status = error.status_code;
        match error.error_kind() {
            Some(ErrorKind::UnknownPos) => Self::UnknownPos,
            Some(ErrorKind::UnknownToken { .. }) => Self::InvalidSession,
            Some(ErrorKind::LimitExceeded(limit)) => Self::RateLimited {
                retry_after: limit
                    .retry_after
                    .as_ref()
                    .map(|retry_after| match retry_after {
                        RetryAfter::Delay(delay) => EarliestRetry::After(*delay),
                        RetryAfter::DateTime(time) => EarliestRetry::At(*time),
                    }),
            },
            _ if status == StatusCode::TOO_MANY_REQUESTS => Self::RateLimited { retry_after: None },
            kind if status.is_client_error() && status != StatusCode::REQUEST_TIMEOUT => {
                Self::Rejected {
                    status: status.as_u16(),
                    errcode: kind.map(|kind| kind.errcode().to_string()),
                }
            }
            _ => Self::Unavailable {
                status: status.as_u16(),
            },
        }
    }
}

/// What the runtime does next for the connection that failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Recovery {
    /// Waits, then asks [`next_request`](crate::Connection::next_request).
    Retry(Backoff),
    /// The server turned the request down, so going on may change nothing.
    /// The position stays. The runtime decides from
    /// [`last_failure`](crate::Connection::last_failure) what to tell the
    /// user and whether to go on after the backoff.
    Rejected(Backoff),
    /// The position of this connection, and of no other, is gone: the runtime
    /// forgets the stored one and goes on with a new session.
    ResetConnection,
    /// Probes the server, reports the answer to
    /// [`on_reachable`](crate::Connection::on_reachable) and goes on.
    Offline,
    /// Hands over to the account lifecycle; this connection is done.
    SessionInvalid,
}

/// What to wait for before the next request. The runtime waits for the later
/// of the two, in a way that stopping sync can cut short.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Backoff {
    pub attempt: u32,
    /// Our own step of a short, bounded sequence. It only spares the server;
    /// nothing relies on it for correctness.
    pub delay: Duration,
    /// What the server demands, which is not ours to shorten.
    pub earliest: Option<EarliestRetry>,
}

impl Backoff {
    pub(crate) fn nth(attempt: u32, earliest: Option<EarliestRetry>) -> Self {
        let factor = 1u32.checked_shl(attempt).unwrap_or(u32::MAX);
        Self {
            attempt,
            delay: BACKOFF_BASE.saturating_mul(factor).min(BACKOFF_MAX),
            earliest,
        }
    }
}
