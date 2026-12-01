//! An [`AccountManager`] with accounts that run, for the tests of the FFI
//! shell: everything but the [`AccountRuntime`] is the app's.

use super::events::DartEvents;
use futures_util::future::BoxFuture;
use meteor_dto::{AccountUnreadData, SyncState, SyncStatusData};
use meteor_matrix::accounts::{Account, AccountManager, AccountRuntime, SyncPolicy};
use meteor_matrix::error::OpError;
use meteor_net::testing::{ScratchDir, scratch_dir};
use serde_json::json;
use std::sync::Arc;
use tokio::sync::Semaphore;

/// Gives [`Fixture::ran`] a permit for every account it runs.
struct StartsAnything(Arc<Semaphore>);

impl AccountRuntime for StartsAnything {
    fn restore<'a>(&'a self, _account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), OpError>> {
        Box::pin(std::future::ready(Ok(())))
    }

    fn run<'a>(&'a self, account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), OpError>> {
        account.publish_sync_state(SyncStatusData::without_error(SyncState::Idle));
        self.0.add_permits(1);
        Box::pin(std::future::ready(Ok(())))
    }

    fn caught_up<'a>(&'a self, _account: &'a Arc<Account>) -> BoxFuture<'a, ()> {
        Box::pin(std::future::pending())
    }

    fn wind_down<'a>(
        &'a self,
        _account: &'a Arc<Account>,
    ) -> BoxFuture<'a, Option<AccountUnreadData>> {
        Box::pin(std::future::pending())
    }
}

pub(super) struct Fixture {
    pub(super) app_dir: ScratchDir,
    pub(super) manager: Arc<AccountManager>,
    ran: Arc<Semaphore>,
}

impl Fixture {
    /// Returns once `a` and `b` both run, the one behind coming up on its own.
    pub(super) async fn until_both_run(&self) {
        assert!(self.ran.acquire_many(2).await.is_ok());
    }
}

/// A data directory with accounts `a` and `b`, both of which run under
/// `policy` once it is configured, `a` in front.
pub(super) fn two_accounts(name: &str, policy: SyncPolicy) -> Fixture {
    let app_dir = scratch_dir(name);
    for (added_at, id) in ["a", "b"].iter().enumerate() {
        let dir = app_dir.join("accounts").join(id);
        let session = json!({
            "homeserver_url": "https://example.org/",
            "session": {"Matrix": {
                "user_id": format!("@{id}:example.org"),
                "device_id": "DEVICE",
                "access_token": "token",
            }},
        });
        let written = std::fs::create_dir_all(&dir)
            .and_then(|()| std::fs::write(dir.join("meteor_session.json"), session.to_string()))
            .and_then(|()| {
                let card = json!({"addedAt": added_at});
                std::fs::write(dir.join("meteor_account.json"), card.to_string())
            });
        assert!(written.is_ok(), "{written:?}");
    }
    let ran = Arc::new(Semaphore::new(0));
    let runtime = Arc::new(StartsAnything(ran.clone()));
    let manager = AccountManager::new(Arc::new(DartEvents), runtime, policy);
    Fixture {
        app_dir,
        manager,
        ran,
    }
}
