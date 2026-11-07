//! When a failed request goes out again, and how soon.
//!
//! No count or sum of waiting ever ends a request: what can't be told from the
//! answer isn't known to be hopeless. A request is either tried once, with a
//! typed failure for whoever is looking at it, or it belongs to something with
//! a lifetime of its own, which ends it by dropping the future.

use crate::error::{NetError, RefreshError, TransportErrorKind};
use http::StatusCode;
use ruma::api::error::ErrorKind;
use std::{fmt, sync::Arc, time::Duration};
use tokio::sync::Notify;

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
    /// As [`Self::UntilCancelled`], and a lost connection or an attempt that
    /// timed out is tried again too: for what someone is looking at, whose
    /// owner drops it once the answer no longer matters, and for what can
    /// safely happen twice. Offline this goes on until then.
    WhileWanted,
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

    /// For a query that only ends with its answer or with the person looking
    /// at it moving on, which drops the future.
    pub fn while_wanted() -> Self {
        Self {
            retry: Retry::WhileWanted,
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

/// Someone following one request from outside: what they are told of its
/// failures, and how they ask for the next attempt. Clones follow the same
/// request.
#[derive(Clone)]
pub struct RetryWatch(Arc<WatchState>);

struct WatchState {
    on_failure: Box<dyn Fn(&NetError) + Send + Sync>,
    next_attempt_wanted: Notify,
}

impl RetryWatch {
    /// `on_failure` hears of every failure that another attempt follows.
    pub fn new(on_failure: impl Fn(&NetError) + Send + Sync + 'static) -> Self {
        Self(Arc::new(WatchState {
            on_failure: Box::new(on_failure),
            next_attempt_wanted: Notify::new(),
        }))
    }

    /// Ends a wait that is ours to shorten; pressed during an attempt, it
    /// ends the wait after that one. What the server asked for stands.
    pub fn try_now(&self) {
        self.0.next_attempt_wanted.notify_one();
    }

    /// Tells `on_failure` of `failure`.
    pub fn report(&self, failure: &NetError) {
        (self.0.on_failure)(failure);
    }

    /// Returns once [`Self::try_now`] was called.
    pub async fn next_attempt_wanted(&self) {
        self.0.next_attempt_wanted.notified().await;
    }
}

impl Default for RetryWatch {
    fn default() -> Self {
        Self::new(|_| {})
    }
}

impl fmt::Debug for RetryWatch {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("RetryWatch")
    }
}

/// The wait before a request goes out again.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RetryWait {
    pub delay: Duration,
    pub ends_early: EarlyEnd,
}

/// What may cut a [`RetryWait`] short.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EarlyEnd {
    /// The server said how long or to slow down, which is not ours to shorten.
    Nothing,
    /// Only someone asking for the next attempt.
    WhenAsked,
    /// That, or another request of this connection succeeding.
    WhenAskedOrRecovered,
}

/// The retries of one request.
#[derive(Debug)]
pub struct RetryState {
    policy: Retry,
    backoff: Duration,
    woken_by_recovery: bool,
    /// The server was fine for others and still failed this request, so
    /// their success says nothing about it. Without this, a busy account
    /// would send a failing request again with every answer it gets.
    fails_on_its_own: bool,
}

impl RetryState {
    pub fn new(policy: Retry) -> Self {
        Self {
            policy,
            backoff: FIRST_BACKOFF,
            woken_by_recovery: false,
            fails_on_its_own: false,
        }
    }

    /// How long to wait before sending the request again, or `None` to give
    /// up with `error`.
    pub fn wait_after(&mut self, error: &NetError) -> Option<RetryWait> {
        let waits = match self.policy {
            Retry::Once => false,
            Retry::UntilCancelled => is_waited_out(error),
            Retry::RateLimits => is_rate_limit(error),
            Retry::WhileWanted => is_waited_out(error) || is_lost_connection(error),
        };
        if !waits {
            return None;
        }
        self.fails_on_its_own |= self.woken_by_recovery && !is_lost_connection(error);
        self.woken_by_recovery = false;
        let ends_early = if error.retry_after().is_some() || is_rate_limit(error) {
            EarlyEnd::Nothing
        } else if self.fails_on_its_own {
            EarlyEnd::WhenAsked
        } else {
            EarlyEnd::WhenAskedOrRecovered
        };
        let delay = error.retry_after().unwrap_or(self.backoff);
        self.backoff = (self.backoff * 2).min(LONGEST_BACKOFF);
        Some(RetryWait { delay, ends_early })
    }

    /// [`Self::wait_after`] for a caller that sits out the whole wait.
    pub fn delay_after(&mut self, error: &NetError) -> Option<Duration> {
        self.wait_after(error).map(|wait| wait.delay)
    }

    /// The wait ended because another request succeeded.
    pub fn woken_by_recovery(&mut self) {
        self.woken_by_recovery = true;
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

fn is_lost_connection(error: &NetError) -> bool {
    match error {
        NetError::Transport(failure) => failure.kind != TransportErrorKind::TlsRefused,
        NetError::Refresh(RefreshError::Failed(failure)) => is_lost_connection(failure),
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
