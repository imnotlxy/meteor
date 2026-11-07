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
            self.limits.until_open(scope).await;
            let failure = match attempt().await {
                Ok(answer) => return Ok(answer),
                Err(failure) => failure,
            };
            let Some(error) = net_error(&failure) else {
                return Err(failure);
            };
            let is_rate_limit = error.is_rate_limit();
            match retries.delay_after(error) {
                Some(delay) if is_rate_limit => self.limits.close_for(scope, delay),
                Some(delay) => tokio::time::sleep(delay).await,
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

#[derive(Default)]
pub(super) struct RateLimits {
    closed_until: Mutex<HashMap<LimitScope, Instant>>,
}

impl RateLimits {
    pub(super) fn close_for(&self, scope: LimitScope, delay: Duration) {
        let until = Instant::now() + delay;
        let mut closed = self
            .closed_until
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let latest = closed.entry(scope).or_insert(until);
        *latest = until.max(*latest);
    }

    pub(super) fn closed_until(&self, scope: LimitScope) -> Option<Instant> {
        let closed = self
            .closed_until
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        closed
            .get(&scope)
            .copied()
            .filter(|until| *until > Instant::now())
    }

    /// When the limit ends or ended, for a test that may come too late to
    /// see it closed.
    #[cfg(test)]
    pub(super) fn last_closed_until(&self, scope: LimitScope) -> Option<Instant> {
        let closed = self
            .closed_until
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        closed.get(&scope).copied()
    }

    pub(super) async fn until_open(&self, scope: LimitScope) {
        while let Some(until) = self.closed_until(scope) {
            tokio::time::sleep_until(until).await;
        }
    }
}
