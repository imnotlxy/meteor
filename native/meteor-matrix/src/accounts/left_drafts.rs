//! What the composers of an account had not stored yet when it left the
//! front. Dart only learns that an account has gone once it is gone, as when
//! the server ends its session, and the debounce of its composers may still
//! hold back what was typed last. Dart then hands that over here, and it goes
//! into the account's store like any draft: a new login of its user takes it
//! along with the rest of the drafts, see `runtime::keep_drafts_of`.

use super::{AccountManager, AccountOpenError, layout::AccountDir};
use crate::error::OpError;
use crate::runtime::STATE_DATABASE;
use crate::send::{LeftDraft, save_drafts};
use meteor_dto::{AccountId, ErrorCode};
use meteor_store::Store;

impl AccountManager {
    /// Stores `drafts` in the account `account_id`, whether it still runs,
    /// as one left behind on a desktop does, or has ended. An account that
    /// is gone, such as one signed out, took its drafts with it.
    pub async fn keep_left_drafts(
        &self,
        account_id: &str,
        drafts: Vec<LeftDraft>,
    ) -> Result<(), OpError> {
        // Behind `moves`, so that a new login of the same user, which takes
        // the account's drafts and then removes it, finds these among them.
        let _moves = self.moves.lock().await;
        if let Some(account) = self.account(&AccountId::new(account_id.to_owned())) {
            let Some(session) = account.session() else {
                return Err(OpError::new(
                    ErrorCode::SessionEnded,
                    "The account has no session to keep the drafts in",
                ));
            };
            return session.send.save_drafts(drafts).await;
        }
        let Some(dir) = self
            .app_dir()
            .into_iter()
            .flat_map(super::layout::signed_in_account_dirs)
            .map(|(dir, _)| dir)
            .find(|dir| dir.id() == Some(account_id))
        else {
            return Ok(());
        };
        self.call_off_background_start(&dir).await;
        store_in_closed_account(&dir, drafts).await
    }
}

fn failure(error: impl std::fmt::Display) -> OpError {
    OpError::new(ErrorCode::Unknown, error.to_string())
}

async fn store_in_closed_account(dir: &AccountDir, drafts: Vec<LeftDraft>) -> Result<(), OpError> {
    let locking = dir.clone();
    let lock = tokio::task::spawn_blocking(move || locking.lock())
        .await
        .map_err(failure)?
        .map_err(|error| failure(AccountOpenError::from(error)))?;
    let database = dir.native().join(STATE_DATABASE);
    // An account without a state database never had drafts to show, and
    // creating one here would make it look like it did.
    let exists = tokio::task::spawn_blocking(move || database.is_file().then_some(database))
        .await
        .map_err(failure)?;
    let Some(database) = exists else {
        return Ok(());
    };
    let store = Store::open(database).await.map_err(failure)?;
    let saved = save_drafts(&store, drafts).await;
    // Closed before the lock goes, so that whoever opens the account next
    // finds no connection of this one left.
    let closed = store.close().await;
    drop(lock);
    saved?;
    closed.map_err(failure)
}
