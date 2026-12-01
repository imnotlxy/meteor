//! The crypto store as the machine of a process without the lease sees it:
//! everything there is to read, and nothing it saves reaching the file.
//!
//! Such a machine still saves as it decrypts. Lacking a key, it records a
//! request for it to other devices; with the key, it may find out more of who
//! sent it and save the room key once more, as it was when read. Saved over
//! what the holder of the lease wrote in between, that would take back a
//! ratchet, a backup flag or what is known of the sender. The holder learns
//! what there is to know of the sender itself when it takes in the event, and
//! a push that lacks a key leaves it to the app to ask for, see
//! `notify::wanted_keys`. So what the reader would save is only left out. The
//! machine counts it as saved, as the decryption it was part of would fail
//! otherwise.
//!
//! The wrapper is what makes this structural: all of the crypto library's
//! writes go through this trait, and the wrapper only compiles with an answer
//! of its own to every method that changes something, see
//! [`store_forwarding`](super::store_forwarding).

use super::{pause, store_forwarding::ForwardsReads};
use async_trait::async_trait;
use matrix_sdk_common::cross_process_lock::CrossProcessLockGeneration;
use matrix_sdk_crypto::{
    olm::InboundGroupSession,
    store::{
        CryptoStoreError, DynCryptoStore, Result,
        types::{Changes, PendingChanges},
    },
};
use ruma::{RoomId, TransactionId, UserId, events::secret::request::SecretName};
use std::{
    collections::BTreeSet,
    fmt,
    sync::{Arc, Mutex, PoisonError},
};

/// What a reader's machine saved that the store never got.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Unsaved {
    /// A request to the other devices for a room key the machine lacks.
    RoomKeyRequest,
    /// A room key, as when the machine found out more of its sender.
    RoomKey,
    /// The Olm account.
    Account,
    /// Any other of [`Changes`].
    OtherChanges,
    /// Which room keys are in which backup.
    BackupState,
    TrackedUsers,
    /// Requests for secrets and the secrets that came.
    Secrets,
    CustomValue,
    DehydratedDeviceKey,
}

/// A process without the lease asked for it through its reader.
#[derive(Debug, thiserror::Error)]
#[error("a reader of the crypto store does not take its lease")]
pub struct ReaderTakesNoLease;

/// See the module. Clones share what they left out.
#[derive(Clone)]
pub(crate) struct ReaderStore {
    store: Arc<DynCryptoStore>,
    unsaved: Arc<Mutex<BTreeSet<Unsaved>>>,
}

impl ReaderStore {
    pub(crate) fn over(store: Arc<DynCryptoStore>) -> Self {
        Self {
            store,
            unsaved: Arc::default(),
        }
    }

    pub(crate) fn unsaved(&self) -> BTreeSet<Unsaved> {
        self.unsaved
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    async fn leave_out(&self, unsaved: impl IntoIterator<Item = Unsaved>) -> Result<()> {
        pause::at("crypto.reader.save").await;
        self.unsaved
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .extend(unsaved);
        Ok(())
    }
}

impl fmt::Debug for ReaderStore {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("ReaderStore")
            .finish_non_exhaustive()
    }
}

fn kinds_of(mut changes: Changes) -> Vec<Unsaved> {
    let mut kinds = Vec::new();
    if !std::mem::take(&mut changes.key_requests).is_empty() {
        kinds.push(Unsaved::RoomKeyRequest);
    }
    if !std::mem::take(&mut changes.inbound_group_sessions).is_empty() {
        kinds.push(Unsaved::RoomKey);
    }
    if !changes.is_empty() {
        kinds.push(Unsaved::OtherChanges);
    }
    kinds
}

#[async_trait]
impl ForwardsReads for ReaderStore {
    fn wrapped(&self) -> &DynCryptoStore {
        &*self.store
    }

    async fn save_changes(&self, changes: Changes) -> Result<()> {
        self.leave_out(kinds_of(changes)).await
    }

    async fn save_pending_changes(&self, changes: PendingChanges) -> Result<()> {
        match changes.is_empty() {
            true => Ok(()),
            false => self.leave_out([Unsaved::Account]).await,
        }
    }

    async fn save_inbound_group_sessions(
        &self,
        _sessions: Vec<InboundGroupSession>,
        _backed_up_to_version: Option<&str>,
    ) -> Result<()> {
        self.leave_out([Unsaved::RoomKey]).await
    }

    async fn mark_inbound_group_sessions_as_backed_up(
        &self,
        _backup_version: &str,
        _room_and_session_ids: &[(&RoomId, &str)],
    ) -> Result<()> {
        self.leave_out([Unsaved::BackupState]).await
    }

    async fn reset_backup_state(&self) -> Result<()> {
        self.leave_out([Unsaved::BackupState]).await
    }

    async fn delete_dehydrated_device_pickle_key(&self) -> Result<()> {
        self.leave_out([Unsaved::DehydratedDeviceKey]).await
    }

    async fn save_tracked_users(&self, _users: &[(&UserId, bool)]) -> Result<()> {
        self.leave_out([Unsaved::TrackedUsers]).await
    }

    async fn delete_outgoing_secret_requests(&self, _request_id: &TransactionId) -> Result<()> {
        self.leave_out([Unsaved::Secrets]).await
    }

    async fn delete_secrets_from_inbox(&self, _secret_name: &SecretName) -> Result<()> {
        self.leave_out([Unsaved::Secrets]).await
    }

    async fn set_custom_value(&self, _key: &str, _value: Vec<u8>) -> Result<()> {
        self.leave_out([Unsaved::CustomValue]).await
    }

    async fn remove_custom_value(&self, _key: &str) -> Result<()> {
        self.leave_out([Unsaved::CustomValue]).await
    }

    async fn try_take_leased_lock(
        &self,
        _lease_duration_ms: u32,
        _key: &str,
        _holder: &str,
    ) -> Result<Option<CrossProcessLockGeneration>> {
        Err(CryptoStoreError::backend(ReaderTakesNoLease))
    }

    /// The store is the process's, which goes on using it.
    async fn close(&self) -> Result<()> {
        Ok(())
    }

    async fn reopen(&self) -> Result<()> {
        Ok(())
    }
}
