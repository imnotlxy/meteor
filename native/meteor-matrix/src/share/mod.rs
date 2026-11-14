//! Sharing into a room from a process beside the app: the share extension of
//! iOS and macOS, which lists the accounts and their rooms and sends what was
//! shared by itself, whether or not the app runs.
//!
//! Like a push, it holds no account: it reads the account's files, has a
//! connection of its own, and takes the crypto store's lease one step of a
//! message at a time, the longest of them one attempt at sending room keys
//! to the other devices. Between the steps, and while it uploads or waits to
//! try again, the app and the notification process go on next to it. What it
//! sends reaches the app as any message does, with its next sync.
//!
//! It asks the server for the rooms to choose from itself, see [`list`], and
//! for nothing else: no to-device messages and no encryption news, which
//! are the app's and the notification process's to take in.

mod list;
mod scratch;
mod send;
#[cfg(test)]
mod tests;

pub use send::{Progress, ShareRequest, SharedFile};

use crate::accounts::{
    account_summary,
    layout::{self, AccountDir},
    legacy_layout,
};
use crate::crypto::{CryptoDriver, CryptoError, CryptoStoreAccess, Holder};
use crate::media::AvatarReach;
use crate::notify::{cached_avatar, crypto_store_of, settings_of};
use crate::rooms::RoomRules;
use crate::send::draft_wording;
use crate::{import, runtime::STATE_DATABASE};
use list::RefreshError;
use meteor_dto::{
    AccountSummaryData, ErrorCode, HubError, HubResult, ShareAccountsData, ShareRoomsData,
    ShareRoomsState,
};
use meteor_net::{AccountTasks, Net, ProcessRole};
use meteor_store::{ReadStore, StoreError, SyncConnection};
use ruma::{OwnedTransactionId, OwnedUserId};
use scratch::Scratch;
use std::{
    collections::{HashMap, HashSet},
    fs::File,
    future::Future,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tokio::sync::{Mutex as AsyncMutex, OnceCell, RwLock};
use tokio_util::sync::CancellationToken;

/// One account as this process has it open.
struct Session {
    /// Keeps the app from moving the account's directory away.
    _layout: File,
    dir: AccountDir,
    user_id: OwnedUserId,
    net: Net,
    /// What `net` runs beside its requests, like the refresh of its tokens.
    tasks: AccountTasks,
    access: CryptoStoreAccess,
    driver: OnceCell<CryptoDriver>,
    /// The transactions that are through, so that trying a share again sends
    /// only what is missing.
    delivered: Mutex<HashSet<OwnedTransactionId>>,
}

type Sessions = HashMap<(PathBuf, String), Arc<Session>>;

/// The accounts a share process has open and what is under way on them. The
/// process has one, which [`Shares::close`] lets go of all at once.
#[derive(Default)]
pub struct Shares {
    sessions: AsyncMutex<Sessions>,
    /// Held shared by all that uses a session, so that [`Shares::close`]
    /// waits for it.
    under_way: RwLock<()>,
    /// Cancelled for as long as [`Shares::close`] waits, and new after it.
    closing: Mutex<CancellationToken>,
    cancels: Mutex<HashMap<String, CancellationToken>>,
}

fn needs_sign_in() -> HubError {
    HubError::new(ErrorCode::NeedsSignIn, "The account is not signed in")
}

fn cancelled() -> HubError {
    HubError::new(ErrorCode::Cancelled, "The share was cancelled")
}

fn failure(error: impl std::fmt::Display) -> HubError {
    HubError::new(ErrorCode::Unknown, error.to_string())
}

async fn blocking<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> HubResult<T> {
    tokio::task::spawn_blocking(work).await.map_err(failure)
}

/// The directory of a signed-in account, under the hold that keeps it where
/// it is.
async fn account_dir(app_dir: &Path, account_id: &str) -> HubResult<(File, AccountDir)> {
    let (app_dir, account_id) = (app_dir.to_path_buf(), account_id.to_owned());
    let found = blocking(move || -> std::io::Result<(File, Option<AccountDir>)> {
        let held = layout::hold_layout(&app_dir)?;
        let dir = legacy_layout::account_for_push(&app_dir, Some(&account_id));
        Ok((held, dir))
    });
    let (held, dir) = found.await?.map_err(failure)?;
    let dir = dir.ok_or_else(needs_sign_in)?;
    if dir.waits_for_sign_in(&dir.card()) {
        return Err(needs_sign_in());
    }
    Ok((held, dir))
}

impl Session {
    async fn open(app_dir: &Path, account_id: &str, cancel: &CancellationToken) -> HubResult<Self> {
        let (held, dir) = account_dir(app_dir, account_id).await?;
        let stored = dir.session_store().read().ok_or_else(needs_sign_in)?;
        let opened = crypto_store_of(&dir, &stored, Holder::Share, cancel).await;
        let access = match opened {
            Ok(access) => access,
            Err(_) if cancel.is_cancelled() => return Err(cancelled()),
            Err(error) => return Err(failure(error)),
        };
        let user_id = stored.session.meta().user_id.clone();
        let tasks = AccountTasks::new();
        let net = Net::restore(
            stored,
            dir.session_store(),
            ProcessRole::Background,
            Arc::new(access.refresh_lock()),
            tasks.clone(),
        );
        match net {
            Ok(net) => Ok(Self {
                _layout: held,
                dir,
                user_id,
                net,
                tasks,
                access,
                driver: OnceCell::new(),
                delivered: Mutex::default(),
            }),
            Err(error) => {
                access.close().await;
                Err(send::net_failure(&error))
            }
        }
    }

    /// Waits for the lease the first time, see [`CryptoStoreAccess::driver`].
    async fn driver(&self) -> Result<&CryptoDriver, CryptoError> {
        self.driver.get_or_try_init(|| self.access.driver()).await
    }

    fn delivered(&self) -> std::sync::MutexGuard<'_, HashSet<OwnedTransactionId>> {
        self.delivered
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    fn has_delivered(&self, transaction: &OwnedTransactionId) -> bool {
        self.delivered().contains(transaction)
    }

    fn set_delivered(&self, transaction: OwnedTransactionId) {
        self.delivered().insert(transaction);
    }

    /// Nothing of the session goes on after this: a refresh of its tokens
    /// under way is dropped like the end of an account drops it, for the
    /// next process to repeat.
    async fn close(&self) {
        self.net.close_to_requests();
        self.tasks.end().await;
        match self.driver.get() {
            Some(driver) => driver.close().await,
            None => self.access.close().await,
        }
    }
}

impl Shares {
    fn cancels(&self) -> MutexGuard<'_, HashMap<String, CancellationToken>> {
        self.cancels.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn closing(&self) -> MutexGuard<'_, CancellationToken> {
        self.closing.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Runs `work` on sessions [`Shares::close`] waits for, until it is done
    /// or the sessions close, which gives `None`.
    async fn until_closed<T>(&self, work: impl Future<Output = T>) -> Option<T> {
        let _under_way = self.under_way.read().await;
        let closing = self.closing().clone();
        closing.run_until_cancelled(work).await
    }

    async fn session(
        &self,
        app_dir: &Path,
        account_id: &str,
        cancel: &CancellationToken,
    ) -> HubResult<Arc<Session>> {
        let key = (app_dir.to_path_buf(), account_id.to_owned());
        let mut sessions = self.sessions.lock().await;
        if let Some(open) = sessions.get(&key) {
            return Ok(open.clone());
        }
        let opened = Arc::new(Session::open(app_dir, account_id, cancel).await?);
        sessions.insert(key, opened.clone());
        Ok(opened)
    }
}

/// The accounts to share as, the one the app shows first.
pub async fn accounts(app_dir: &Path) -> HubResult<ShareAccountsData> {
    let app_dir = app_dir.to_path_buf();
    let listed = blocking(move || -> std::io::Result<Vec<AccountSummaryData>> {
        let _held = layout::hold_layout(&app_dir)?;
        let foreground = layout::main_account_dir(&app_dir);
        let mut accounts: Vec<_> = layout::signed_in_account_dirs(&app_dir)
            .into_iter()
            .filter_map(|(dir, card)| account_summary(&dir, card, Some(&foreground), None))
            .collect();
        accounts.sort_by_key(|account| !account.is_active);
        Ok(accounts)
    });
    let accounts = listed.await?.map_err(failure)?;
    Ok(ShareAccountsData { accounts })
}

/// The app's own list, if it has one this process can read: not while data
/// of an earlier build waits for the app to import it, nor from a store the
/// app has still to upgrade, nor before its first sync, when no rooms does
/// not mean an account without rooms.
async fn rooms_of_app(
    dir: &AccountDir,
    user_id: OwnedUserId,
    rules: RoomRules,
) -> HubResult<Option<Vec<meteor_dto::RoomSummaryData>>> {
    if import::is_pending(dir).map_err(failure)? {
        return Ok(None);
    }
    let reader = match ReadStore::open(dir.native().join(STATE_DATABASE)).await {
        Ok(reader) => reader,
        Err(StoreError::Missing | StoreError::OlderSchema { .. }) => return Ok(None),
        Err(error) => return Err(failure(error)),
    };
    reader
        .read(move |tx| {
            let rooms = list::summaries(tx, &user_id, &rules)?;
            if rooms.is_empty() && tx.sync_pos(SyncConnection::Rooms)?.is_none() {
                return Ok(None);
            }
            Ok(Some(rooms))
        })
        .await
        .map_err(failure)
}

/// The rooms of an account as they were last stored, without asking anyone:
/// by an earlier share if one got the whole list, else by the app.
/// [`Shares::refresh_rooms`] brings what the server has now.
pub async fn rooms(app_dir: &Path, account_id: &str) -> HubResult<ShareRoomsData> {
    let (_held, dir) = account_dir(app_dir, account_id).await?;
    let stored = dir.session_store().read().ok_or_else(needs_sign_in)?;
    let user_id: OwnedUserId = stored.session.meta().user_id.clone();
    let rules = || {
        RoomRules::new(
            settings_of(Some(app_dir)).hide_unknown_events(),
            draft_wording,
        )
    };
    let own = list::stored(&dir.native(), user_id.clone(), rules()).await;
    let rooms = match own.map_err(failure)? {
        Some(rooms) => Some(rooms),
        None => rooms_of_app(&dir, user_id, rules()).await?,
    };
    Ok(match rooms {
        Some(rooms) => ShareRoomsData {
            state: ShareRoomsState::Stored,
            rooms,
        },
        None => ShareRoomsData {
            state: ShareRoomsState::NotFetched,
            rooms: Vec::new(),
        },
    })
}

impl Shares {
    /// Asks the server for the account's rooms and returns the list as it is
    /// now, for an account the app never synced as for any other. Fails
    /// without the server; what [`rooms`] gives stays as it was then.
    /// [`Shares::close`] ends it with [`ErrorCode::Cancelled`].
    pub async fn refresh_rooms(
        &self,
        app_dir: &Path,
        account_id: &str,
    ) -> HubResult<ShareRoomsData> {
        let _under_way = self.under_way.read().await;
        let cancel = self.closing().child_token();
        let session = self.session(app_dir, account_id, &cancel).await?;
        let rules = RoomRules::new(
            settings_of(Some(app_dir)).hide_unknown_events(),
            draft_wording,
        );
        match session.refresh_rooms(rules, &cancel).await {
            Ok(rooms) => Ok(ShareRoomsData {
                state: ShareRoomsState::Stored,
                rooms,
            }),
            Err(RefreshError::Cancelled) => Err(cancelled()),
            Err(RefreshError::Net(error)) => Err(send::net_failure(&error)),
            Err(RefreshError::RoomsUnchecked) => Err(HubError::new(
                ErrorCode::Network,
                "The server did not tell which rooms are joined",
            )),
            Err(RefreshError::Store(error)) => Err(failure(error)),
        }
    }

    /// The file of an avatar's thumbnail, `None` if it can't be had.
    pub async fn avatar(
        &self,
        app_dir: &Path,
        account_id: &str,
        url: &str,
    ) -> HubResult<Option<PathBuf>> {
        let fetching = async {
            let session = self
                .session(app_dir, account_id, &CancellationToken::new())
                .await?;
            let reach = AvatarReach::beside_the_app();
            Ok(cached_avatar(&session.net, app_dir, url, reach).await)
        };
        self.until_closed(fetching).await.unwrap_or(Ok(None))
    }

    /// Sends what was shared and returns once all of it is through, or with
    /// what stopped it. Messages that went out before that stay sent, and
    /// calling this again with the same `share_id` sends the rest.
    /// [`Shares::cancel`] ends it with [`ErrorCode::Cancelled`], and so does
    /// [`Shares::close`]. Either way nothing staged stays behind.
    pub async fn send(
        &self,
        app_dir: &Path,
        request: ShareRequest,
        progress: Progress,
    ) -> HubResult<()> {
        let _under_way = self.under_way.read().await;
        let cancel = self.closing().child_token();
        self.cancels()
            .insert(request.share_id.clone(), cancel.clone());
        let sent = self.send_until(app_dir, &request, progress, &cancel).await;
        self.cancels().remove(&request.share_id);
        sent
    }

    async fn send_until(
        &self,
        app_dir: &Path,
        request: &ShareRequest,
        progress: Progress,
        cancel: &CancellationToken,
    ) -> HubResult<()> {
        let session = self.session(app_dir, &request.account_id, cancel).await?;
        let scratch = Scratch::open(app_dir).await.map_err(failure)?;
        let delivering = session.deliver(&scratch, request, progress);
        let delivered = cancel.run_until_cancelled(delivering).await;
        scratch.remove().await;
        delivered.unwrap_or_else(|| Err(cancelled()))
    }

    /// Stops the share of this id, if one is under way.
    pub fn cancel(&self, share_id: &str) {
        if let Some(cancel) = self.cancels().get(share_id) {
            cancel.cancel();
        }
    }

    /// Stops what is under way and lets go of every account. The process can
    /// end after this without leaving a lease behind, and without anything of
    /// it still talking to the server or writing.
    pub async fn close(&self) {
        self.closing().cancel();
        let _none_under_way = self.under_way.write().await;
        let sessions = std::mem::take(&mut *self.sessions.lock().await);
        for session in sessions.into_values() {
            session.close().await;
        }
        *self.closing() = CancellationToken::new();
    }
}
