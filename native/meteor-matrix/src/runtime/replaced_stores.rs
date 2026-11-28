//! What accounts a new login of their user replaced leave to it. Their crypto
//! stores move into the new account, see [`AccountDir::take_stores_of`], and
//! may hold the only copy of the keys of everything they could read: without
//! a backup or another device, nothing else brings those keys to the new
//! device. The drafts of their composers go along in the same directory, as
//! the rest of the replaced account does not stay. Each store goes once all of
//! it is in the new account, and stays for the next start of the account if
//! that fails.
//!
//! The keys go in as an import, which is what the SDK offers for keys from
//! elsewhere: what they decrypt shows that this device can't vouch for its
//! sender, as with keys from the backup. Like any key arriving, they reach the
//! timelines through the machine's stream of received keys, which decrypt what
//! is stored and tell [`crate::crypto::Security::events_decrypted`].

use super::{STATE_DATABASE, Session};
use crate::accounts::layout::{self, AccountDir};
use crate::crypto::{CryptoDriver, CryptoError};
use crate::ops::KeyedLocks;
use matrix_sdk_crypto::{
    olm::{ExportedRoomKey, InboundGroupSession},
    store::CryptoStore,
};
use meteor_crypto_store::{OlmStore, StoreError as OlmStoreError};
use meteor_dto::HubError;
use meteor_store::{DraftKind, DraftRow, ReadStore, StoreError};
use ruma::{OwnedEventId, OwnedRoomId};
use std::{
    io,
    path::{Path, PathBuf},
    sync::LazyLock,
};

/// How many keys go in under one guard, which the notification process waits
/// for.
const KEYS_PER_GUARD: usize = 500;

/// One taker per account at a time: a second one would open a store the
/// first is removing, and bring back what it removed.
static TAKERS: LazyLock<KeyedLocks<PathBuf>> = LazyLock::new(KeyedLocks::default);

/// In the crypto store's directory, so that the drafts move along with it.
const KEPT_DRAFTS_FILE: &str = "kept-drafts.json";

#[derive(Debug, thiserror::Error)]
enum TakeInError {
    #[error("{0}")]
    Io(#[from] io::Error),
    #[error("{0}")]
    OlmStore(#[from] OlmStoreError),
    #[error("{0}")]
    Read(#[from] matrix_sdk_crypto::store::CryptoStoreError),
    #[error("{0}")]
    Crypto(#[from] CryptoError),
    #[error("{0}")]
    Drafts(#[from] serde_json::Error),
    #[error("{0}")]
    Hub(String),
}

impl From<HubError> for TakeInError {
    fn from(error: HubError) -> Self {
        Self::Hub(error.message)
    }
}

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct KeptDraft {
    room_id: OwnedRoomId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    thread: Option<OwnedEventId>,
    edit: bool,
    body: String,
}

impl KeptDraft {
    fn of(row: DraftRow) -> Option<Self> {
        Some(Self {
            room_id: row.room_id,
            thread: row.thread,
            edit: row.kind == DraftKind::Edit,
            body: String::from_utf8(row.body).ok()?,
        })
    }

    fn into_row(self) -> DraftRow {
        DraftRow {
            room_id: self.room_id,
            thread: self.thread,
            kind: if self.edit {
                DraftKind::Edit
            } else {
                DraftKind::Message
            },
            body: self.body.into_bytes(),
        }
    }
}

/// Puts the drafts of `replaced`, an account that has ended, next to its
/// crypto store, which a new login of its user is about to take over. The
/// keys matter more than the drafts, so a failure here only loses the drafts.
pub(crate) async fn keep_drafts_of(replaced: &AccountDir) {
    if let Err(error) = write_kept_drafts(replaced).await {
        eprintln!("meteor: keeping the drafts of a replaced account failed: {error}");
    }
}

async fn write_kept_drafts(replaced: &AccountDir) -> Result<(), TakeInError> {
    let store_dir = replaced.store();
    if !store_dir.is_dir() {
        return Ok(());
    }
    let reader = match ReadStore::open(replaced.native().join(STATE_DATABASE)).await {
        Ok(reader) => reader,
        Err(StoreError::Missing) => return Ok(()),
        Err(error) => return Err(io::Error::other(error).into()),
    };
    let rows = reader
        .read(|tx| tx.drafts())
        .await
        .map_err(io::Error::other)?;
    let kept: Vec<KeptDraft> = rows.into_iter().filter_map(KeptDraft::of).collect();
    if kept.is_empty() {
        return Ok(());
    }
    let contents = serde_json::to_vec(&kept)?;
    let path = store_dir.join(KEPT_DRAFTS_FILE);
    tokio::task::spawn_blocking(move || layout::write_atomically(&path, &contents))
        .await
        .map_err(io::Error::other)??;
    Ok(())
}

/// Takes what `dir` kept of the accounts it replaced into `session`,
/// removing each store that is all in.
pub(super) async fn take_in(dir: &AccountDir, session: &Session) {
    let turn = TAKERS.of(dir.path());
    let _turn = turn.lock().await;
    let listing = dir.clone();
    let stores = tokio::task::spawn_blocking(move || listing.replaced_store_dirs())
        .await
        .map_err(io::Error::other)
        .and_then(|listed| listed);
    let stores = match stores {
        Ok(stores) => stores,
        Err(error) => {
            eprintln!("meteor: listing the replaced stores failed: {error}");
            return;
        }
    };
    for store in stores {
        if let Err(error) = take_in_store(&store, session).await {
            eprintln!(
                "meteor: taking in the replaced store {} failed: {error}",
                store.display()
            );
        }
    }
}

async fn take_in_store(store: &Path, session: &Session) -> Result<(), TakeInError> {
    let sessions = sessions_of(store).await?;
    for chunk in sessions.chunks(KEYS_PER_GUARD) {
        import(chunk, &session.crypto).await?;
    }
    if let Some(drafts) = kept_drafts(store).await? {
        session.send.take_in_drafts(drafts).await?;
    }
    let removing = store.to_owned();
    tokio::task::spawn_blocking(move || std::fs::remove_dir_all(removing))
        .await
        .map_err(io::Error::other)??;
    Ok(())
}

/// No other process opens a store that was replaced, and nothing here writes
/// to it beyond what opening does.
async fn sessions_of(store: &Path) -> Result<Vec<InboundGroupSession>, TakeInError> {
    let opened = OlmStore::open_alone(store).await?;
    let sessions = opened.get_inbound_group_sessions().await;
    // Closed before the directory goes: a connection left to close by itself
    // writes its log back some time later, wherever the file is by then.
    let closed = opened.close().await;
    let sessions = sessions?;
    closed?;
    Ok(sessions)
}

async fn import(
    sessions: &[InboundGroupSession],
    driver: &CryptoDriver,
) -> Result<(), TakeInError> {
    loop {
        let mut keys: Vec<ExportedRoomKey> = Vec::with_capacity(sessions.len());
        for session in sessions {
            keys.push(session.export().await);
        }
        let imported = {
            let guard = driver.guard().await?;
            guard
                .store()
                .import_exported_room_keys(keys, |_, _| {})
                .await
        };
        // A turn lost meanwhile saved nothing, and the machine that took the
        // keys is replaced: they go in again on the one that takes its place.
        if !driver.lost_turn() {
            imported?;
            return Ok(());
        }
        driver.outrun_settled().await;
    }
}

async fn kept_drafts(store: &Path) -> Result<Option<Vec<DraftRow>>, TakeInError> {
    let path: PathBuf = store.join(KEPT_DRAFTS_FILE);
    let read = tokio::task::spawn_blocking(move || std::fs::read(path))
        .await
        .map_err(io::Error::other)?;
    let bytes = match read {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    let kept: Vec<KeptDraft> = serde_json::from_slice(&bytes)?;
    Ok(Some(kept.into_iter().map(KeptDraft::into_row).collect()))
}

#[cfg(test)]
#[path = "replaced_stores_tests.rs"]
mod tests;
