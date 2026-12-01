//! The sync runtime: what turns an account's files into a running account,
//! and keeps it running.
//!
//! [`Session`] is what a restore makes of the files, without touching the
//! network. [`MatrixRuntime::run`](crate::accounts::AccountRuntime::run) then
//! starts the account's tasks, of which the two sync connections are the heart:
//! `supervision` keeps a pair of them going whatever happens, and what the
//! user sees of that comes from [`status`].

mod members;
mod multi;
mod replaced_stores;
mod room_changes;
mod room_list;
mod rooms_sync;
mod sender_members;
mod server;
mod session;
#[cfg(test)]
pub(crate) use session::{
    CRYPTO_DRIVEN, OPENING_THE_ROOMS, OPENING_THE_STATE_STORE, SESSION_OPENED, STATE_STORE_OPENED,
    STATE_STORE_SETTLED,
};
mod status;
mod supervision;
#[cfg(test)]
pub(crate) mod testing;

pub(crate) use members::{
    MembersError, reload_members, reload_members_in_key_turn, settle_room_encryption,
};
pub(crate) use replaced_stores::keep_drafts_of;
pub use room_list::room_list_changed;
pub(crate) use server::ServerApi;
pub use session::Session;
pub(crate) use session::{STATE_DATABASE, SessionRole};
pub use supervision::SyncControl;
pub(crate) use supervision::{probe_backoff, refresh_ahead};

use crate::accounts::{Account, AccountRuntime};
use crate::error::OpError;
use futures_util::future::BoxFuture;
use meteor_dto::{AccountId, AccountUnreadData, ErrorCode};
use std::sync::Arc;

/// Told that the server ended the session of an account. Runs on one of the
/// account's tasks, and ending the account waits for those, so it only starts
/// the ending.
pub type OnSessionOver = Arc<dyn Fn(AccountId) + Send + Sync>;

/// The [`AccountRuntime`] of the app.
pub struct MatrixRuntime {
    on_session_over: OnSessionOver,
    sync_on_request: bool,
}

impl MatrixRuntime {
    pub fn new(on_session_over: OnSessionOver) -> Self {
        Self {
            on_session_over,
            sync_on_request: false,
        }
    }

    /// Accounts don't connect by themselves, for tests that need a device to
    /// exist without it hearing anything yet.
    #[must_use]
    pub fn with_sync_on_request(mut self) -> Self {
        self.sync_on_request = true;
        self
    }
}

impl AccountRuntime for MatrixRuntime {
    fn restore<'a>(&'a self, account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), OpError>> {
        Box::pin(async move {
            let session = Session::open(account, SessionRole::App).await?;
            account.attach_session(Arc::new(session));
            Ok(())
        })
    }

    fn run<'a>(&'a self, account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), OpError>> {
        Box::pin(async move {
            let session = account.session().ok_or_else(|| {
                OpError::new(ErrorCode::SessionEnded, "The account was not restored")
            })?;
            if self.sync_on_request {
                session.sync.hold_back();
            }
            supervision::start(account, session, self.on_session_over.clone());
            Ok(())
        })
    }

    fn caught_up<'a>(&'a self, account: &'a Arc<Account>) -> BoxFuture<'a, ()> {
        Box::pin(async move {
            match account.session() {
                Some(session) => {
                    session
                        .sync
                        .until_caught_up(session.crypto.catch_up(), &session.timelines)
                        .await;
                    // An account that never comes to the front has no other
                    // chance to show its name and avatar in the switcher.
                    let caught_up = *session.sync.subscribe_to_caught_up().borrow();
                    session.account.own_profile.settled_for(caught_up).await;
                }
                // Only the end of the account leaves it without one.
                None => std::future::pending().await,
            }
        })
    }

    fn wind_down<'a>(
        &'a self,
        account: &'a Arc<Account>,
    ) -> BoxFuture<'a, Option<AccountUnreadData>> {
        Box::pin(async move {
            let session = account.session()?;
            session.sync.stop_syncing().await;
            session.timelines.settled().await;
            session.account.own_profile.until_noticed().await;
            if session.sync.has_whole_list() {
                Some(multi::total_of(&session.rooms.snapshot().rows))
            } else {
                session.sync.start_syncing();
                None
            }
        })
    }
}
