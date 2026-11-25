//! The rooms a share chooses from, for an account whatever the app has
//! stored of it: nothing yet, or something old.
//!
//! The app's store has one writer, the app, and its rooms connection one
//! owner. So a share keeps the list in a store of its own, filled through a
//! connection of its own name: the server tells the two apart, and neither
//! can skip or repeat what the other is owed, whether the app runs or not.
//! Each response is stored along with its position, and the next request
//! goes on from the position stored. One refresh runs at a time across all
//! processes, under a file lock the kernel takes back from a process that
//! dies, so two share sheets never ask from the same position.

use super::Session;
use crate::crypto::{pause, sync_failure};
use crate::rooms::{
    CheckOutcome, RoomRules, RoomsModel, account::AccountView, mark_rooms_left_elsewhere,
    room_summary,
};
use crate::runtime::ServerApi;
use meteor_dto::RoomSummaryData;
use meteor_net::{NetError, SendOptions};
use meteor_store::{
    MetaKey, ReadStore, ReadTx, Store, StoreError, SyncConnection, remove_database,
};
use meteor_sync::{Connection, Generation, Recovery, RequestInput};
use ruma::{MilliSecondsSinceUnixEpoch, OwnedUserId, UserId};
use std::{
    fs::{File, TryLockError},
    io,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

const DATABASE: &str = "share-rooms.sqlite3";
const TURN_LOCK: &str = "share-rooms.lock";

pub(super) enum RefreshError {
    /// The sessions closed while it ran.
    Cancelled,
    Net(NetError),
    Store(String),
    /// The server could not be asked which rooms are still the user's.
    RoomsUnchecked,
}

impl From<StoreError> for RefreshError {
    fn from(error: StoreError) -> Self {
        Self::Store(error.to_string())
    }
}

impl From<io::Error> for RefreshError {
    fn from(error: io::Error) -> Self {
        Self::Store(error.to_string())
    }
}

fn database(native: &Path) -> PathBuf {
    native.join(DATABASE)
}

/// The list is the server's to give again, so a store that is of no use any
/// more starts over. Under the turn, which nobody else writes it without.
async fn open_store(native: &Path) -> Result<Store, RefreshError> {
    let path = database(native);
    match Store::open(&path).await {
        Err(error) if error.needs_rebuild() => {
            remove_database(&path)?;
            Ok(Store::open(&path).await?)
        }
        opened => Ok(opened?),
    }
}

/// The turn to refresh the list of this account, across processes and
/// within this one. Blocks until it is free, which only the kernel can tell:
/// it hears of a release, and of the death of whoever held the lock.
async fn take_turn(native: &Path) -> io::Result<File> {
    let (directory, path) = (native.to_path_buf(), native.join(TURN_LOCK));
    let tried = tokio::task::spawn_blocking(move || -> io::Result<(File, bool)> {
        std::fs::create_dir_all(directory)?;
        let lock = File::options()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(path)?;
        match lock.try_lock() {
            Ok(()) => Ok((lock, true)),
            Err(TryLockError::WouldBlock) => Ok((lock, false)),
            Err(TryLockError::Error(error)) => Err(error),
        }
    });
    let (lock, taken) = tried.await.map_err(io::Error::other)??;
    if taken {
        return Ok(lock);
    }
    pause::at("share.list.turn.taken").await;
    let waiting = tokio::task::spawn_blocking(move || lock.lock().map(|()| lock));
    waiting.await.map_err(io::Error::other)?
}

/// The rooms of a store as the sheet lists them.
pub(super) fn summaries(
    tx: &ReadTx<'_>,
    user_id: &OwnedUserId,
    rules: &RoomRules,
) -> Result<Vec<RoomSummaryData>, StoreError> {
    let account = AccountView::read(tx, user_id)?;
    let mut rooms = Vec::new();
    for room in tx.rooms()? {
        rooms.extend(room_summary(tx, &room, rules, &account)?);
    }
    Ok(rooms)
}

/// The store of a share's own list, to read. `None` before a share made one.
pub(super) async fn reader(native: &Path) -> Result<Option<ReadStore>, StoreError> {
    match ReadStore::open(database(native)).await {
        Ok(reader) => Ok(Some(reader)),
        // One that is being made has no schema yet.
        Err(StoreError::Missing | StoreError::OlderSchema { .. }) => Ok(None),
        Err(error) => Err(error),
    }
}

/// The list a share stored, once one has had all of it: a refresh that was
/// cut short leaves the first rooms of the list, which are not the list.
pub(super) async fn stored(
    native: &Path,
    user_id: OwnedUserId,
    rules: RoomRules,
) -> Result<Option<Vec<RoomSummaryData>>, StoreError> {
    let Some(reader) = reader(native).await? else {
        return Ok(None);
    };
    reader
        .read(move |tx| {
            if tx.meta(MetaKey::ShareListWhole)?.is_none() {
                return Ok(None);
            }
            summaries(tx, &user_id, &rules).map(Some)
        })
        .await
}

impl Session {
    /// Brings the list up to what the server has now and returns it. Ends
    /// with the first request that fails: what came in before it stays
    /// stored with its position, for the next refresh to go on from.
    pub(super) async fn refresh_rooms(
        &self,
        rules: RoomRules,
        cancel: &CancellationToken,
    ) -> Result<Vec<RoomSummaryData>, RefreshError> {
        let native = self.dir.native();
        let turn = cancel.run_until_cancelled(take_turn(&native)).await;
        let _turn = turn.ok_or(RefreshError::Cancelled)??;
        let store = Arc::new(open_store(&native).await?);
        // Cut short where it waits for the server. The store is closed
        // either way, before the turn goes to the next one.
        let refreshing = self.refresh_in(&store, self.user_id.clone(), rules);
        let refreshed = cancel.run_until_cancelled(refreshing).await;
        if let Err(error) = store.close().await {
            eprintln!("meteor: closing the rooms of a share failed: {error}");
        }
        refreshed.unwrap_or(Err(RefreshError::Cancelled))
    }

    async fn refresh_in(
        &self,
        store: &Arc<Store>,
        user_id: OwnedUserId,
        rules: RoomRules,
    ) -> Result<Vec<RoomSummaryData>, RefreshError> {
        let rules = Arc::new(rules);
        let model = RoomsModel::open(store.clone(), user_id.clone(), rules.clone()).await?;
        self.catch_up(&model, &user_id).await?;
        // Continuwuity's list never says that a room was left elsewhere.
        if mark_rooms_left_elsewhere(&model, &ServerApi(self.net.clone())).await
            == CheckOutcome::Failed
        {
            return Err(RefreshError::RoomsUnchecked);
        }
        store
            .write_replayable(|tx| tx.set_meta(MetaKey::ShareListWhole, &[]))
            .await?;
        Ok(store
            .read(move |tx| summaries(tx, &user_id, &rules))
            .await?)
    }

    /// Asks for the list a window at a time until the answer covers all of
    /// it. No request waits for news, and none is tried twice.
    async fn catch_up(&self, model: &RoomsModel, user_id: &UserId) -> Result<(), RefreshError> {
        let store = model.store();
        let pos = store.read(|tx| tx.sync_pos(SyncConnection::Rooms)).await?;
        let mut connection = Connection::share_rooms(user_id, pos, Generation::default());
        while !connection.has_whole_list() {
            let outgoing = connection
                .next_request(RequestInput {
                    to_device_since: None,
                    quiet_for: Duration::ZERO,
                })
                .map_err(|busy| RefreshError::Store(format!("{busy:?}")))?;
            let continues = outgoing.request.pos.is_some();
            let options = SendOptions::default().with_timeout(outgoing.deadline);
            let answer = self.net.send_with(outgoing.request, options).await;
            let error = match answer {
                Ok(response) => {
                    let batch = connection
                        .on_response(outgoing.token, response)
                        .map_err(|stale| RefreshError::Store(stale.to_string()))?;
                    let batch = Arc::new(batch);
                    model
                        .apply(batch.clone(), MilliSecondsSinceUnixEpoch::now())
                        .await?;
                    connection
                        .commit(batch.id())
                        .map_err(|stale| RefreshError::Store(stale.to_string()))?;
                    continue;
                }
                Err(error) => error,
            };
            let recovery = connection
                .on_failure(outgoing.token, sync_failure(&error))
                .map_err(|stale| RefreshError::Store(stale.to_string()))?;
            // The server no longer knows the position: it sends everything
            // again from none, which the rows stored take in as they are.
            if recovery != Recovery::ResetConnection || !continues {
                return Err(RefreshError::Net(error));
            }
            store
                .write_replayable(|tx| tx.clear_sync_pos(SyncConnection::Rooms))
                .await?;
        }
        Ok(())
    }
}
