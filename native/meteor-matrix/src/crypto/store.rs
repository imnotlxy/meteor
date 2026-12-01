//! The crypto store as `OlmMachine` sees it: `OlmStore` with crash
//! points around everything that commits Olm state.
//!
//! The wrapper is what makes the coverage structural. All of the crypto
//! library's writes go through this trait, so no call site can miss a point.
//! What it does not step in at goes on to the store, see
//! [`store_forwarding`](super::store_forwarding).

use super::{pause, store_forwarding::Forwards};
use async_trait::async_trait;
use matrix_sdk_crypto::{
    Account, UserIdentityData,
    store::{
        CryptoStoreError, DynCryptoStore, Result,
        types::{Changes, PendingChanges},
    },
};
use meteor_faults::crash_point;
use ruma::UserId;
use std::{fmt, sync::Arc};

/// Marks the commits of the store it wraps as places to crash at.
pub(crate) struct CrashPointStore(Arc<DynCryptoStore>);

impl CrashPointStore {
    pub(crate) fn wrapping(store: Arc<DynCryptoStore>) -> Self {
        Self(store)
    }
}

impl fmt::Debug for CrashPointStore {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(formatter)
    }
}

#[async_trait]
impl Forwards for CrashPointStore {
    fn wrapped(&self) -> &DynCryptoStore {
        &*self.0
    }

    async fn load_account(&self) -> Result<Option<Account>> {
        let account = self.0.load_account().await;
        pause::at("crypto.account.loaded").await;
        account
    }

    async fn save_changes(&self, changes: Changes) -> Result<()> {
        pause::at("crypto.save.changes").await;
        if pause::fails("crypto.save.changes") {
            return Err(CryptoStoreError::backend(std::io::Error::other(
                "a test had the write fail",
            )));
        }
        crash_point!("crypto.save.before");
        self.0.save_changes(changes).await?;
        crash_point!("crypto.save.after");
        Ok(())
    }

    async fn save_pending_changes(&self, changes: PendingChanges) -> Result<()> {
        crash_point!("crypto.account.save.before");
        self.0.save_pending_changes(changes).await?;
        crash_point!("crypto.account.save.after");
        Ok(())
    }

    async fn get_user_identity(&self, user_id: &UserId) -> Result<Option<UserIdentityData>> {
        pause::at("crypto.identity.read").await;
        self.0.get_user_identity(user_id).await
    }
}
