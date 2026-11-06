//! When a failed request goes out again, and how soon.
//!
//! No count or sum of waiting ever ends a request: what can't be told from the
//! answer isn't known to be hopeless. A request is either tried once, with a
//! typed failure for whoever is looking at it, or it belongs to something with
//! a lifetime of its own, which ends it by dropping the future.

use crate::error::{NetError, RefreshError};
use http::StatusCode;
use ruma::api::error::ErrorKind;
use std::time::Duration;

const FIRST_BACKOFF: Duration = Duration::from_millis(500);
const LONGEST_BACKOFF: Duration = Duration::from_secs(60);

/// How persistently a request is repeated.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Retry {
    /// The first failure goes to the caller, which
    /// [`NetError::is_transient`] tells from a final one.
    #[default]
    Once,
    /// Rate limits and server errors are waited out for as long as the future
    /// lives, as the server asks or else with a backoff. A dropped connection
    /// goes to the caller, so being offline doesn't loop.
    UntilCancelled,
    /// Only rate limits are waited out, for as long as the future lives: they
    /// alone say that the server did nothing, so this is for what must not
    /// happen twice, and for what a person is waiting on.
    RateLimits,
}

/// What sets one request apart from the usual ones.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SendOptions {
    pub retry: Retry,
    /// Instead of the default of 30 seconds. This bounds one attempt, to free
    /// its connection, and says nothing about the next one.
    pub timeout: Option<Duration>,
    /// Sends the access token to an endpoint that does not need one.
    pub force_auth: bool,
}

impl SendOptions {
    /// For work whose owner ends it by dropping the future.
    pub fn until_cancelled() -> Self {
        Self {
            retry: Retry::UntilCancelled,
            ..Self::default()
        }
    }

    /// For a request whose answer someone is waiting for. The owner ends it
    /// by dropping the future.
    pub fn waiting_out_rate_limits() -> Self {
        Self {
            retry: Retry::RateLimits,
            ..Self::default()
        }
    }

    pub fn with_timeout(self, timeout: Duration) -> Self {
        Self {
            timeout: Some(timeout),
            ..self
        }
    }

    pub fn with_forced_auth(self) -> Self {
        Self {
            force_auth: true,
            ..self
        }
    }
}

/// The retries of one request.
#[derive(Debug)]
pub struct RetryState {
    policy: Retry,
    backoff: Duration,
}

impl RetryState {
    pub fn new(policy: Retry) -> Self {
        Self {
            policy,
            backoff: FIRST_BACKOFF,
        }
    }

    /// How long to wait before sending the request again, or `None` to give
    /// up with `error`.
    pub fn delay_after(&mut self, error: &NetError) -> Option<Duration> {
        let waits = match self.policy {
            Retry::Once => false,
            Retry::UntilCancelled => is_waited_out(error),
            Retry::RateLimits => is_rate_limit(error),
        };
        if !waits {
            return None;
        }
        let delay = error.retry_after().unwrap_or(self.backoff);
        self.backoff = (self.backoff * 2).min(LONGEST_BACKOFF);
        Some(delay)
    }
}

impl NetError {
    /// Whether the server said to slow down, which goes for more than this
    /// one request.
    pub fn is_rate_limit(&self) -> bool {
        is_rate_limit(self)
    }
}

fn is_waited_out(error: &NetError) -> bool {
    match error {
        NetError::Throttled(_) => true,
        NetError::Api(api) => match api.error_kind() {
            Some(ErrorKind::LimitExceeded(_)) => true,
            Some(ErrorKind::Unrecognized) => false,
            _ => is_passing_status(api.status_code),
        },
        NetError::Refresh(RefreshError::Failed(failure)) => is_waited_out(failure),
        _ => false,
    }
}

fn is_rate_limit(error: &NetError) -> bool {
    match error {
        NetError::Throttled(throttled) => throttled.status == StatusCode::TOO_MANY_REQUESTS,
        NetError::Api(api) => matches!(api.error_kind(), Some(ErrorKind::LimitExceeded(_))),
        NetError::Refresh(RefreshError::Failed(failure)) => is_rate_limit(failure),
        _ => false,
    }
}

/// 520 is what a CDN in front of a homeserver says about an answer it could
/// not make sense of, which the next attempt gets too.
fn is_passing_status(status: StatusCode) -> bool {
    status.as_u16() != 520 && (status == StatusCode::TOO_MANY_REQUESTS || status.is_server_error())
}

#[cfg(test)]
#[path = "retry_tests.rs"]
mod tests;
