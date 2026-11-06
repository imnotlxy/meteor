//! What the server asked to be left alone with, for everything that would
//! run into the same limit: a request that waits out a limit by itself says
//! nothing to the ones starting next to it.

use std::{
    collections::HashMap,
    sync::{Mutex, PoisonError},
    time::Duration,
};
use tokio::time::Instant;

/// The requests one limit of a server goes for. Servers limit by endpoint and
/// account, not by room.
#[derive(Clone, Copy, Debug, Hash, PartialEq, Eq)]
pub(super) enum LimitScope {
    Events,
    Redactions,
    ToDevice,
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

    pub(super) async fn until_open(&self, scope: LimitScope) {
        while let Some(until) = self.closed_until(scope) {
            tokio::time::sleep_until(until).await;
        }
    }
}
