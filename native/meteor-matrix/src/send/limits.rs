//! What everything that goes into rooms has to go through together: the turn
//! at the room's key, and what the server asked to be left alone with, as a
//! request that waits out a limit by itself says nothing to the ones starting
//! next to it.

use crate::crypto::{CryptoError, pause};
use meteor_net::{NetError, Retry, RetryState};
use ruma::{OwnedRoomId, RoomId};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};
use tokio::{
    sync::{Mutex as AsyncMutex, OwnedMutexGuard},
    time::Instant,
};

/// The requests one limit of a server goes for. Servers limit by endpoint and
/// account, not by room.
#[derive(Clone, Copy, Debug, Hash, PartialEq, Eq)]
pub(super) enum LimitScope {
    Events,
    Redactions,
    ToDevice,
}

/// Shared by the queue and the machine's own messages of an account.
#[derive(Default)]
pub struct RoomGates {
    preparing: Mutex<HashMap<OwnedRoomId, Arc<AsyncMutex<()>>>>,
    limits: RateLimits,
}

impl RoomGates {
    /// Only one event of a room gets ready at a time: two could each find the
    /// key unshared, and the second would replace what the first just shared.
    pub(crate) async fn key_turn(&self, room_id: &RoomId) -> OwnedMutexGuard<()> {
        let turn = self
            .preparing
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(room_id.to_owned())
            .or_default()
            .clone();
        pause::at("send.key_turn").await;
        turn.lock_owned().await
    }

    #[cfg(test)]
    pub(super) fn limits(&self) -> &RateLimits {
        &self.limits
    }

    #[cfg(test)]
    pub(super) fn is_key_taken(&self, room_id: &RoomId) -> bool {
        let preparing = self
            .preparing
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        preparing
            .get(room_id)
            .is_some_and(|turn| turn.try_lock().is_err())
    }

    /// Sends what `attempt` sends until it gets through or it is no use.
    /// What the server limits holds up everything under the same limit, not
    /// only the request that ran into it. Any other trouble is that request's
    /// own, which waits for it alone.
    pub(super) async fn past_limits<T, E, F>(
        &self,
        scope: LimitScope,
        net_error: impl Fn(&E) -> Option<&NetError>,
        mut attempt: impl FnMut() -> F,
    ) -> Result<T, E>
    where
        F: Future<Output = Result<T, E>>,
    {
        let mut retries = RetryState::new(Retry::UntilCancelled);
        loop {
            let turn = self.limits.until_open(scope).await;
            let failure = match attempt().await {
                Ok(answer) => {
                    self.limits.went_through(scope);
                    return Ok(answer);
                }
                Err(failure) => failure,
            };
            let Some(error) = net_error(&failure) else {
                return Err(failure);
            };
            let is_rate_limit = error.is_rate_limit();
            match retries.delay_after(error) {
                // The limit closes before the turn passes on, so the next one
                // waits it out rather than going straight into it.
                Some(delay) if is_rate_limit => {
                    self.limits.close_for(scope, delay);
                    pause::at("send.limit.closed").await;
                }
                Some(delay) => {
                    drop(turn);
                    tokio::time::sleep(delay).await;
                }
                None => return Err(failure),
            }
        }
    }
}

pub(super) fn plain_net_error(error: &NetError) -> Option<&NetError> {
    Some(error)
}

pub(super) fn crypto_net_error(error: &CryptoError) -> Option<&NetError> {
    match error {
        CryptoError::Net(error) => Some(error),
        _ => None,
    }
}

/// What the server said about the requests of each scope. When a limit
/// ends, the requests it held back go one at a time until none is left
/// waiting: had they all gone at once, the server would let one through and
/// turn the rest away again, as often as there are requests left.
#[derive(Default)]
pub(super) struct RateLimits {
    scopes: Mutex<HashMap<LimitScope, Limit>>,
}

#[derive(Default)]
struct Limit {
    closed_until: Option<Instant>,
    one_at_a_time: bool,
    waiting: usize,
    turn: Arc<AsyncMutex<()>>,
}

/// Held while a request goes out one at a time.
pub(super) struct Turn {
    _held: Option<OwnedMutexGuard<()>>,
}

/// Counts a request as held back for as long as it waits, cancelled or not.
struct Waiting<'a> {
    limits: &'a RateLimits,
    scope: LimitScope,
}

impl Drop for Waiting<'_> {
    fn drop(&mut self) {
        self.limits.with(self.scope, |limit| limit.waiting -= 1);
    }
}

impl RateLimits {
    fn with<T>(&self, scope: LimitScope, change: impl FnOnce(&mut Limit) -> T) -> T {
        let mut scopes = self.scopes.lock().unwrap_or_else(PoisonError::into_inner);
        change(scopes.entry(scope).or_default())
    }

    pub(super) fn close_for(&self, scope: LimitScope, delay: Duration) {
        let until = Instant::now() + delay;
        self.with(scope, |limit| {
            limit.closed_until = Some(limit.closed_until.map_or(until, |latest| latest.max(until)));
            limit.one_at_a_time = true;
        });
    }

    pub(super) fn closed_until(&self, scope: LimitScope) -> Option<Instant> {
        self.with(scope, |limit| limit.closed_until)
            .filter(|until| *until > Instant::now())
    }

    /// When the limit ends or ended, for a test that may come too late to
    /// see it closed.
    #[cfg(test)]
    pub(super) fn last_closed_until(&self, scope: LimitScope) -> Option<Instant> {
        self.with(scope, |limit| limit.closed_until)
    }

    /// Returns when a request of `scope` may go, with the turn it has to keep
    /// until the server answered it if the requests go one at a time.
    pub(super) async fn until_open(&self, scope: LimitScope) -> Turn {
        self.with(scope, |limit| limit.waiting += 1);
        let _waiting = Waiting {
            limits: self,
            scope,
        };
        self.until_reopened(scope).await;
        let turn = self.with(scope, |limit| {
            limit.one_at_a_time.then(|| limit.turn.clone())
        });
        let Some(turn) = turn else {
            return Turn { _held: None };
        };
        let turn = turn.lock_owned().await;
        // The one before may have run into the limit again. Waiting that out
        // with the turn in hand keeps the order: had the turn been let go, the
        // request that ran into the limit would take it right back, as often
        // as the server turns it away, and hold up everyone behind it.
        self.until_reopened(scope).await;
        let one_at_a_time = self.with(scope, |limit| limit.one_at_a_time);
        Turn {
            _held: one_at_a_time.then_some(turn),
        }
    }

    async fn until_reopened(&self, scope: LimitScope) {
        while let Some(until) = self.closed_until(scope) {
            tokio::time::sleep_until(until).await;
        }
    }

    /// A request got through. Once none is waiting behind it, the requests of
    /// `scope` go together again.
    pub(super) fn went_through(&self, scope: LimitScope) {
        self.with(scope, |limit| {
            if limit.waiting == 0 {
                limit.one_at_a_time = false;
            }
        });
    }
}
