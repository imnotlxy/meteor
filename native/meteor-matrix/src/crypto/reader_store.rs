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
//! writes go through this trait.

use super::pause;
use async_trait::async_trait;
use matrix_sdk_common::cross_process_lock::CrossProcessLockGeneration;
use matrix_sdk_crypto::{
    Account, DeviceData, GossipRequest, SecretInfo, UserIdentityData,
    olm::{
        InboundGroupSession, OlmMessageHash, OutboundGroupSession, PrivateCrossSigningIdentity,
        SenderDataType, Session,
    },
    store::{
        CryptoStore, CryptoStoreError, DynCryptoStore, Result,
        types::{
            BackupKeys, Changes, DehydratedDeviceKey, PendingChanges, RoomKeyCounts,
            RoomKeyWithheldEntry, RoomPendingKeyBundleDetails, RoomSettings,
            StoredRoomKeyBundleData, TrackedUser,
        },
    },
    vodozemac::Curve25519PublicKey,
};
use ruma::{
    DeviceId, OwnedDeviceId, RoomId, TransactionId, UserId, events::secret::request::SecretName,
};
use std::{
    collections::{BTreeSet, HashMap},
    fmt,
    sync::{Arc, Mutex, PoisonError},
};
use zeroize::Zeroizing;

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
impl CryptoStore for ReaderStore {
    type Error = CryptoStoreError;

    async fn load_account(&self) -> Result<Option<Account>> {
        self.store.load_account().await
    }

    async fn load_identity(&self) -> Result<Option<PrivateCrossSigningIdentity>> {
        self.store.load_identity().await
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

    async fn get_sessions(&self, sender_key: &str) -> Result<Option<Vec<Session>>> {
        self.store.get_sessions(sender_key).await
    }

    async fn get_inbound_group_session(
        &self,
        room_id: &RoomId,
        session_id: &str,
    ) -> Result<Option<InboundGroupSession>> {
        self.store
            .get_inbound_group_session(room_id, session_id)
            .await
    }

    async fn get_inbound_group_sessions(&self) -> Result<Vec<InboundGroupSession>> {
        self.store.get_inbound_group_sessions().await
    }

    async fn get_inbound_group_sessions_by_room_id(
        &self,
        room_id: &RoomId,
    ) -> Result<Vec<InboundGroupSession>> {
        self.store
            .get_inbound_group_sessions_by_room_id(room_id)
            .await
    }

    async fn get_inbound_group_sessions_for_device_batch(
        &self,
        curve_key: Curve25519PublicKey,
        sender_data_type: SenderDataType,
        after_session_id: Option<String>,
        limit: usize,
    ) -> Result<Vec<InboundGroupSession>> {
        self.store
            .get_inbound_group_sessions_for_device_batch(
                curve_key,
                sender_data_type,
                after_session_id,
                limit,
            )
            .await
    }

    async fn inbound_group_session_counts(
        &self,
        backup_version: Option<&str>,
    ) -> Result<RoomKeyCounts> {
        self.store
            .inbound_group_session_counts(backup_version)
            .await
    }

    async fn inbound_group_sessions_for_backup(
        &self,
        backup_version: &str,
        limit: usize,
    ) -> Result<Vec<InboundGroupSession>> {
        self.store
            .inbound_group_sessions_for_backup(backup_version, limit)
            .await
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

    async fn load_backup_keys(&self) -> Result<BackupKeys> {
        self.store.load_backup_keys().await
    }

    async fn load_dehydrated_device_pickle_key(&self) -> Result<Option<DehydratedDeviceKey>> {
        self.store.load_dehydrated_device_pickle_key().await
    }

    async fn delete_dehydrated_device_pickle_key(&self) -> Result<(), Self::Error> {
        self.leave_out([Unsaved::DehydratedDeviceKey]).await
    }

    async fn get_outbound_group_session(
        &self,
        room_id: &RoomId,
    ) -> Result<Option<OutboundGroupSession>> {
        self.store.get_outbound_group_session(room_id).await
    }

    async fn load_tracked_users(&self) -> Result<Vec<TrackedUser>> {
        self.store.load_tracked_users().await
    }

    async fn save_tracked_users(&self, _users: &[(&UserId, bool)]) -> Result<()> {
        self.leave_out([Unsaved::TrackedUsers]).await
    }

    async fn get_device(
        &self,
        user_id: &UserId,
        device_id: &DeviceId,
    ) -> Result<Option<DeviceData>> {
        self.store.get_device(user_id, device_id).await
    }

    async fn get_user_devices(
        &self,
        user_id: &UserId,
    ) -> Result<HashMap<OwnedDeviceId, DeviceData>> {
        self.store.get_user_devices(user_id).await
    }

    async fn get_own_device(&self) -> Result<DeviceData> {
        self.store.get_own_device().await
    }

    async fn get_user_identity(&self, user_id: &UserId) -> Result<Option<UserIdentityData>> {
        self.store.get_user_identity(user_id).await
    }

    async fn is_message_known(&self, message_hash: &OlmMessageHash) -> Result<bool> {
        self.store.is_message_known(message_hash).await
    }

    async fn get_outgoing_secret_requests(
        &self,
        request_id: &TransactionId,
    ) -> Result<Option<GossipRequest>> {
        self.store.get_outgoing_secret_requests(request_id).await
    }

    async fn get_secret_request_by_info(
        &self,
        secret_info: &SecretInfo,
    ) -> Result<Option<GossipRequest>> {
        self.store.get_secret_request_by_info(secret_info).await
    }

    async fn get_unsent_secret_requests(&self) -> Result<Vec<GossipRequest>> {
        self.store.get_unsent_secret_requests().await
    }

    async fn delete_outgoing_secret_requests(&self, _request_id: &TransactionId) -> Result<()> {
        self.leave_out([Unsaved::Secrets]).await
    }

    async fn get_secrets_from_inbox(
        &self,
        secret_name: &SecretName,
    ) -> Result<Vec<Zeroizing<String>>> {
        self.store.get_secrets_from_inbox(secret_name).await
    }

    async fn delete_secrets_from_inbox(&self, _secret_name: &SecretName) -> Result<()> {
        self.leave_out([Unsaved::Secrets]).await
    }

    async fn get_withheld_info(
        &self,
        room_id: &RoomId,
        session_id: &str,
    ) -> Result<Option<RoomKeyWithheldEntry>, Self::Error> {
        self.store.get_withheld_info(room_id, session_id).await
    }

    async fn get_withheld_sessions_by_room_id(
        &self,
        room_id: &RoomId,
    ) -> Result<Vec<RoomKeyWithheldEntry>, Self::Error> {
        self.store.get_withheld_sessions_by_room_id(room_id).await
    }

    async fn get_room_settings(&self, room_id: &RoomId) -> Result<Option<RoomSettings>> {
        self.store.get_room_settings(room_id).await
    }

    async fn get_received_room_key_bundle_data(
        &self,
        room_id: &RoomId,
        user_id: &UserId,
    ) -> Result<Option<StoredRoomKeyBundleData>> {
        self.store
            .get_received_room_key_bundle_data(room_id, user_id)
            .await
    }

    async fn has_downloaded_all_room_keys(&self, room_id: &RoomId) -> Result<bool, Self::Error> {
        self.store.has_downloaded_all_room_keys(room_id).await
    }

    async fn get_pending_key_bundle_details_for_room(
        &self,
        room_id: &RoomId,
    ) -> Result<Option<RoomPendingKeyBundleDetails>, Self::Error> {
        self.store
            .get_pending_key_bundle_details_for_room(room_id)
            .await
    }

    async fn get_all_rooms_pending_key_bundles(
        &self,
    ) -> Result<Vec<RoomPendingKeyBundleDetails>, Self::Error> {
        self.store.get_all_rooms_pending_key_bundles().await
    }

    async fn get_custom_value(&self, key: &str) -> Result<Option<Vec<u8>>, Self::Error> {
        self.store.get_custom_value(key).await
    }

    async fn set_custom_value(&self, _key: &str, _value: Vec<u8>) -> Result<(), Self::Error> {
        self.leave_out([Unsaved::CustomValue]).await
    }

    async fn remove_custom_value(&self, _key: &str) -> Result<(), Self::Error> {
        self.leave_out([Unsaved::CustomValue]).await
    }

    async fn try_take_leased_lock(
        &self,
        _lease_duration_ms: u32,
        _key: &str,
        _holder: &str,
    ) -> Result<Option<CrossProcessLockGeneration>, Self::Error> {
        Err(CryptoStoreError::backend(ReaderTakesNoLease))
    }

    async fn next_batch_token(&self) -> Result<Option<String>, Self::Error> {
        self.store.next_batch_token().await
    }

    /// The store is the process's, which goes on using it.
    async fn close(&self) -> Result<(), Self::Error> {
        Ok(())
    }

    async fn reopen(&self) -> Result<(), Self::Error> {
        Ok(())
    }

    async fn get_size(&self) -> Result<Option<usize>, Self::Error> {
        self.store.get_size().await
    }
}
