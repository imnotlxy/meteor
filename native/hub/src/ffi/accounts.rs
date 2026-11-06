//! The app's one [`AccountManager`].

use super::events::DartEvents;
use futures_util::future::BoxFuture;
use meteor_dto::{ErrorCode, HubError};
use meteor_matrix::accounts::{Account, AccountManager, AccountRuntime, SyncPolicy};
use std::sync::{Arc, LazyLock};

/// `ForegroundOnly` everywhere until accounts can run in the background: Dart
/// tells their events apart, but nothing shows them yet.
static MANAGER: LazyLock<AccountManager> = LazyLock::new(|| {
    AccountManager::new(
        Arc::new(DartEvents),
        Arc::new(UnportedRuntime),
        SyncPolicy::ForegroundOnly,
    )
});

pub(super) fn manager() -> &'static AccountManager {
    &MANAGER
}

/// Nothing can restore an account until login and sync are ported, so every
/// account stays on the login page's list.
struct UnportedRuntime;

impl AccountRuntime for UnportedRuntime {
    fn restore<'a>(&'a self, _account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(std::future::ready(Err(HubError::new(
            ErrorCode::NotPorted,
            "Restoring an account is not ported",
        ))))
    }

    fn run<'a>(&'a self, _account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(std::future::ready(Ok(())))
    }
}
