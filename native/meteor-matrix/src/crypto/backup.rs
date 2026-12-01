//! Server-side key backup: creating one, uploading room keys into it, taking
//! keys back out, and how a verified device without the backup key gets it.
//!
//! Other devices may create or delete the backup at any time and nothing tells
//! this one but the recovery state, so every change of that state, and the
//! first one of a session, looks at the server again and asks the other devices
//! while this device is verified and the server holds a backup it can't open,
//! which a key kept from a replaced backup doesn't change.
//! A check that fails stays due until sync recovers or the user looks at the
//! status, since the recovery state may never change again.
//!
//! A device that creates a backup also pushes its key to the verified devices
//! (MSC4385). Asking stays necessary for devices that do not push and for
//! devices that were offline or unverified then. Both may deliver the key,
//! which is ignored the second time.

use super::{
    backup_stream::{BackedUpSessions, Chunks, read_sessions},
    driver::CryptoError,
    pause,
    security::Security,
    security_error::SecurityError,
};
use crate::media::{IDLE_TIMEOUT, NO_TIMEOUT};
use bytes::Bytes;
use matrix_sdk_crypto::{
    GossipRequest, OlmMachine, RoomKeyImportResult, SecretInfo,
    backups::MegolmV1BackupKey,
    olm::ExportedRoomKey,
    store::{
        CryptoStore, CryptoStoreError,
        types::{BackupDecryptionKey, Changes},
    },
    types::{RoomKeyBackupInfo, requests::KeysBackupRequest},
};
use meteor_crypto_store::StoreError as OlmStoreError;
use meteor_dto::KeyBackupStateData;
use meteor_net::{NetError, Retry};
use ruma::{
    CanonicalJsonValue, RoomId, TransactionId,
    api::{
        client::backup::{
            add_backup_keys, create_backup_version, delete_backup_version,
            get_backup_keys_for_session, get_latest_backup_info,
        },
        error::ErrorKind,
    },
    events::secret::request::SecretName,
    serde::Raw,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{
        Arc, Mutex as StdMutex, PoisonError,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::sync::{Mutex, Notify, mpsc, watch};
use url::Url;

/// Where the account's backup stands for this device.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum BackupPhase {
    #[default]
    Unknown,
    Creating,
    Enabling,
    Enabled,
    Disabling,
}

/// Not `BackupMachine::sign_backup`, which waits for the store while holding
/// the identity. That deadlocks with a secret request being taken in, as that
/// asks for the identity with the store held, and a device asks right after a
/// verification. `OlmMachine::sign` never holds both.
async fn sign_backup_info(
    machine: &OlmMachine,
    info: &mut RoomKeyBackupInfo,
) -> Result<(), SecurityError> {
    let RoomKeyBackupInfo::MegolmBackupV1Curve25519AesSha2(data) = info else {
        return Ok(());
    };
    let mut unsigned = serde_json::to_value(&*data)?;
    if let Some(fields) = unsigned.as_object_mut() {
        fields.remove("signatures");
        fields.remove("unsigned");
    }
    let signable = CanonicalJsonValue::try_from(unsigned)?.to_string();
    data.signatures = machine.sign(&signable).await?;
    Ok(())
}

/// What the server last said about the existence of a backup.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum Existence {
    #[default]
    NotAsked,
    Known(bool),
    /// The last question failed, and an older answer may be long out of date.
    Unconfirmed,
}

/// The backup side of [`Security`].
pub(super) struct BackupSide {
    /// Held by whatever changes which backup this device uses.
    modifying: Mutex<()>,
    phase: watch::Sender<BackupPhase>,
    existence: StdMutex<Existence>,
    /// Whether the last check failed and has to run again. Locked for the
    /// length of a check, so that two checks cannot both ask.
    check_due: Mutex<bool>,
    upload_wake: Notify,
    uploading: Mutex<()>,
    /// Whether the store was asked for its index of the room keys to back up
    /// and needs no asking again, see [`Security::index_room_keys_to_back_up`].
    room_keys_indexed: AtomicBool,
    /// The version a new backup key last made the room keys worth fetching for.
    announced_version: StdMutex<Option<String>>,
}

/// A few chunks or batches on their way, so that the network, the parser and
/// the store don't take turns waiting for each other.
const STREAM_BACKLOG: usize = 2;

/// What the backup held of a session.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BackedUpKey {
    /// The store holds a working session, from now or from before.
    Usable,
    /// No session came of it, which something else may change later.
    Unusable,
}

/// What came of a batch of keys of a room.
#[derive(Debug)]
pub struct ImportedKeys {
    /// Sessions the store holds now, whether this batch brought them or a
    /// better copy was there.
    pub usable: BTreeSet<String>,
    pub new_here: usize,
}

impl Default for BackupSide {
    fn default() -> Self {
        Self {
            modifying: Mutex::default(),
            phase: watch::Sender::new(BackupPhase::Unknown),
            existence: StdMutex::default(),
            check_due: Mutex::default(),
            upload_wake: Notify::new(),
            uploading: Mutex::default(),
            room_keys_indexed: AtomicBool::default(),
            announced_version: StdMutex::default(),
        }
    }
}

fn locked<T>(mutex: &StdMutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Security {
    fn set_backup_phase(&self, phase: BackupPhase) {
        let changed = self.backup.phase.send_if_modified(|current| {
            let changed = *current != phase;
            *current = phase;
            changed
        });
        if changed {
            self.status_changed();
            if matches!(phase, BackupPhase::Enabled | BackupPhase::Unknown) {
                self.recheck_recovery();
            }
        }
        if matches!(
            phase,
            BackupPhase::Unknown | BackupPhase::Creating | BackupPhase::Disabling
        ) && locked(&self.backup.announced_version).take().is_some()
        {
            self.key_downloads.backup_left();
        }
    }

    pub fn backup_phases(&self) -> watch::Receiver<BackupPhase> {
        self.backup.phase.subscribe()
    }

    pub async fn backup_is_enabled(&self) -> bool {
        self.driver.machine().backup_machine().enabled().await
    }

    /// A backup this device can open for the first time holds keys it may
    /// lack. The same key coming by once more changes nothing.
    fn announce_backup(&self, version: String) {
        let mut announced = locked(&self.backup.announced_version);
        if announced.as_ref() != Some(&version) {
            *announced = Some(version.clone());
            drop(announced);
            self.more_events_may_decrypt();
            self.key_downloads.backup_opened(version);
        }
    }

    async fn enabled_backup(
        &self,
        machine: &OlmMachine,
        key: MegolmV1BackupKey,
        version: String,
    ) -> Result<(), CryptoStoreError> {
        key.set_version(version.clone());
        machine.backup_machine().enable_backup_v1(key).await?;
        self.set_backup_phase(BackupPhase::Enabled);
        self.announce_backup(version);
        Ok(())
    }

    /// Makes a new backup, for this device and whichever it can tell.
    pub async fn create_backup(&self) -> Result<(), SecurityError> {
        *locked(&self.backup.existence) = Existence::NotAsked;
        let _modifying = self.backup.modifying.lock().await;
        self.set_backup_phase(BackupPhase::Creating);
        let created = self.create_backup_locked().await;
        if created.is_err() {
            self.set_backup_phase(BackupPhase::Unknown);
        }
        created
    }

    async fn create_backup_locked(&self) -> Result<(), SecurityError> {
        let decryption_key = BackupDecryptionKey::new();
        let mut info = decryption_key.to_backup_info();
        let guard = self.driver.guard().await?;
        // An unsigned backup is one other devices don't trust by itself, which
        // the recovery key still opens.
        if let Err(error) = sign_backup_info(&guard, &mut info).await {
            eprintln!("meteor: signing the new backup failed: {error}");
        }
        drop(guard);
        let request = create_backup_version::v3::Request::new(Raw::new(&info)?.cast());
        let version = self.net.send(request).await?.version;

        let guard = self.driver.guard().await?;
        guard.backup_machine().disable_backup().await?;
        let public_key = decryption_key.megolm_v1_public_key();
        guard
            .backup_machine()
            .save_decryption_key(Some(decryption_key), Some(version.clone()))
            .await?;
        self.enabled_backup(&guard, public_key, version).await?;
        drop(guard);
        *locked(&self.backup.existence) = Existence::Known(true);
        self.wake_backup_upload();

        self.push_backup_key().await
    }

    /// Hands the new key to the verified devices (MSC4385), which takes a
    /// session with each of them. Devices this misses ask by themselves.
    async fn push_backup_key(&self) -> Result<(), SecurityError> {
        let own_user = self.driver.machine().user_id().to_owned();
        self.outgoing
            .establish_sessions([&*own_user].into_iter())
            .await?;
        let guard = self.driver.guard_between_syncs().await?;
        if let Err(error) = guard
            .push_secret_to_verified_devices(SecretName::RecoveryKey)
            .await
        {
            eprintln!("meteor: pushing the backup key failed: {error}");
        }
        drop(guard);
        self.driver.wake_outgoing();
        Ok(())
    }

    /// Deletes every backup version on the server. A server may hold an older
    /// one behind the current one, which would then come back as current.
    pub(super) async fn disable_and_delete_backup(&self) -> Result<(), SecurityError> {
        let _modifying = self.backup.modifying.lock().await;
        self.set_backup_phase(BackupPhase::Disabling);
        let deleted = self.delete_all_versions().await;
        *locked(&self.backup.existence) = Existence::NotAsked;
        self.set_backup_phase(BackupPhase::Unknown);
        deleted
    }

    async fn delete_all_versions(&self) -> Result<(), SecurityError> {
        while let Some(current) = self.current_backup_version().await? {
            let request = delete_backup_version::v3::Request::new(current.version);
            match self.net.send(request).await {
                Ok(_) => {}
                Err(error) if error.api_kind() == Some(&ErrorKind::NotFound) => {}
                Err(error) => return Err(error.into()),
            }
        }
        let guard = self.driver.guard().await?;
        guard.backup_machine().disable_backup().await?;
        Ok(())
    }

    async fn current_backup_version(
        &self,
    ) -> Result<Option<get_latest_backup_info::v3::Response>, NetError> {
        match self
            .net
            .send(get_latest_backup_info::v3::Request::new())
            .await
        {
            Ok(response) => Ok(Some(response)),
            Err(error) if error.api_kind() == Some(&ErrorKind::NotFound) => Ok(None),
            Err(error) => Err(error),
        }
    }

    /// Starts using the backup `key` opens, if that is the one on the server.
    /// Tells whether this device now uses a backup.
    pub(crate) async fn enable_backup_with_key(&self, key: &str) -> Result<bool, SecurityError> {
        let _modifying = self.backup.modifying.lock().await;
        self.set_backup_phase(BackupPhase::Enabling);
        let enabled = self.enable_backup_locked(key).await;
        let phase = match enabled {
            Ok(true) => BackupPhase::Enabled,
            Ok(false) | Err(_) => BackupPhase::Unknown,
        };
        self.set_backup_phase(phase);
        enabled
    }

    async fn enable_backup_locked(&self, key: &str) -> Result<bool, SecurityError> {
        let decryption_key = BackupDecryptionKey::from_base64(key)
            .map_err(|_| SecurityError::InconsistentBackupKey)?;
        let Some(current) = self.current_backup_version().await? else {
            return Ok(false);
        };
        let info = current.algorithm.deserialize_as()?;
        let guard = self.driver.guard().await?;
        let backup_machine = guard.backup_machine();
        let stored = backup_machine.get_backup_keys().await?;
        if stored.backup_version.as_ref() == Some(&current.version)
            && backup_machine.enabled().await
        {
            return Ok(true);
        }
        if !decryption_key.backup_key_matches(&info) {
            return Err(SecurityError::InconsistentBackupKey);
        }
        backup_machine.disable_backup().await?;
        let public_key = decryption_key.megolm_v1_public_key();
        backup_machine
            .save_decryption_key(Some(decryption_key), Some(current.version.clone()))
            .await?;
        self.enabled_backup(&guard, public_key, current.version)
            .await?;
        drop(guard);
        self.wake_backup_upload();
        Ok(true)
    }

    /// Picks up the backup this device used last, or a key that came in while
    /// nothing looked. Takes no request for the former, as the app may be
    /// starting offline.
    pub(super) async fn resume_backup(&self) -> Result<(), SecurityError> {
        let guard = self.driver.guard().await?;
        let keys = guard.store().load_backup_keys().await?;
        if let (Some(key), Some(version)) = (keys.decryption_key, keys.backup_version) {
            self.enabled_backup(&guard, key.megolm_v1_public_key(), version)
                .await?;
            drop(guard);
            self.wake_backup_upload();
            return Ok(());
        }
        drop(guard);
        self.resume_backup_from_inbox().await
    }

    /// A key another device sent or pushed waits in the store's inbox. Only
    /// one that matches the backup on the server is taken in, and the rest
    /// goes: a stale key would never start to fit.
    pub(super) async fn resume_backup_from_inbox(&self) -> Result<(), SecurityError> {
        let secrets = self
            .driver
            .machine()
            .store()
            .get_secrets_from_inbox(&SecretName::RecoveryKey)
            .await?;
        for secret in secrets {
            match self.enable_backup_with_key(&secret).await {
                Ok(true) => break,
                Ok(false) | Err(SecurityError::InconsistentBackupKey) => {}
                Err(error) => return Err(error),
            }
        }
        let guard = self.driver.guard().await?;
        guard
            .store()
            .delete_secrets_from_inbox(&SecretName::RecoveryKey)
            .await?;
        Ok(())
    }

    /// Gets the room keys not backed up yet on their way.
    pub(crate) fn wake_backup_upload(&self) {
        self.backup.upload_wake.notify_one();
    }

    pub(super) async fn keep_uploading(&self) {
        loop {
            self.backup.upload_wake.notified().await;
            if let Err(error) = self.upload_room_keys().await {
                eprintln!("meteor: backing up room keys failed: {error}");
            }
        }
    }

    /// A failure leaves the keys to be picked up by the next wake, which
    /// comes with every round of the e2ee connection.
    pub async fn upload_room_keys(&self) -> Result<(), SecurityError> {
        let _uploading = self.backup.uploading.lock().await;
        self.index_room_keys_to_back_up().await;
        loop {
            let guard = self.driver.guard().await?;
            let Some((request_id, request)) = guard.backup_machine().backup().await? else {
                break;
            };
            drop(guard);
            self.send_backup_request(&request_id, request).await?;
        }
        Ok(())
    }

    /// Every look for room keys to back up reads all the room keys there are
    /// unless the store has its index of them, which a store from before
    /// that index lacks, and one that the SDK made a table anew in.
    ///
    /// Making it reads all of them once more, in one transaction that keeps
    /// every other write waiting, for about a second per million room keys.
    /// So it happens here: on the task of the one that gains from it, under
    /// the lease, with nobody waiting for the upload, and only with a backup
    /// in use. A turn that ended leaves it to the next wake, and anything
    /// else that fails to the next start, as the upload works without.
    async fn index_room_keys_to_back_up(&self) {
        let indexed = &self.backup.room_keys_indexed;
        if indexed.load(Ordering::Relaxed) || !self.backup_is_enabled().await {
            return;
        }
        let Ok(_guard) = self.driver.guard().await else {
            return;
        };
        match self.driver.olm_store().index_room_keys_to_back_up().await {
            Ok(()) => indexed.store(true, Ordering::Relaxed),
            Err(OlmStoreError::LeaseLost | OlmStoreError::LeaseNotTaken) => {}
            Err(error) => {
                eprintln!("meteor: indexing the room keys to back up failed: {error}");
                indexed.store(true, Ordering::Relaxed);
            }
        }
    }

    async fn send_backup_request(
        &self,
        request_id: &TransactionId,
        request: KeysBackupRequest,
    ) -> Result<(), SecurityError> {
        let upload = add_backup_keys::v3::Request::new(request.version, request.rooms);
        match self.net.send(upload).await {
            Ok(response) => {
                let guard = self.driver.guard().await?;
                guard.mark_request_as_sent(request_id, &response).await?;
                Ok(())
            }
            Err(error) => {
                if matches!(
                    error.api_kind(),
                    Some(ErrorKind::NotFound | ErrorKind::WrongRoomKeysVersion(_))
                ) {
                    self.forget_replaced_backup().await?;
                    self.run_backup_check().await;
                }
                Err(error.into())
            }
        }
    }

    /// Another device deleted or replaced the backup.
    async fn forget_replaced_backup(&self) -> Result<(), SecurityError> {
        let guard = self.driver.guard().await?;
        guard.backup_machine().disable_backup().await?;
        drop(guard);
        *locked(&self.backup.existence) = Existence::NotAsked;
        self.set_backup_phase(BackupPhase::Unknown);
        Ok(())
    }

    /// What the user sees of the backup, from what the last look at the server
    /// said so that reporting it costs no request.
    pub(super) async fn key_backup_state(&self) -> KeyBackupStateData {
        if self.backup_is_enabled().await {
            return KeyBackupStateData::Active;
        }
        let existence = *locked(&self.backup.existence);
        let exists = match existence {
            Existence::Known(exists) => Ok(exists),
            Existence::Unconfirmed => return KeyBackupStateData::Unknown,
            Existence::NotAsked => self.refresh_backup_existence().await,
        };
        match exists {
            Ok(true) => KeyBackupStateData::MissingKey,
            Ok(false) => KeyBackupStateData::NotSetUp,
            Err(_) => KeyBackupStateData::Unknown,
        }
    }

    pub(super) async fn refresh_backup_existence(&self) -> Result<bool, NetError> {
        self.look_at_backup().await.map(|current| current.is_some())
    }

    async fn look_at_backup(
        &self,
    ) -> Result<Option<get_latest_backup_info::v3::Response>, NetError> {
        let current = self.current_backup_version().await;
        *locked(&self.backup.existence) = match &current {
            Ok(current) => Existence::Known(current.is_some()),
            Err(_) => Existence::Unconfirmed,
        };
        current
    }

    /// Only a cross-signature tells whether the other devices will share
    /// secrets with this one, which trusts itself locally either way.
    async fn is_cross_signed(&self) -> Result<bool, CryptoStoreError> {
        let machine = self.driver.machine();
        let device = machine
            .get_device(machine.user_id(), machine.device_id(), None)
            .await?;
        Ok(device.is_some_and(|device| device.is_cross_signing_trusted()))
    }

    async fn check_backup_key(&self) -> Result<(), SecurityError> {
        let Some(current) = self.look_at_backup().await? else {
            return Ok(());
        };
        if self.backup_is_enabled().await || !self.is_cross_signed().await? {
            return Ok(());
        }
        match self.stored_key_of(&current).await? {
            Some(key) => self.enable_backup_with_key(&key).await.map(|_| ()),
            None => self.ask_for_backup_key().await,
        }
    }

    /// The stored key may belong to a backup replaced since, and then only
    /// keeps opening what that one holds.
    async fn stored_key_of(
        &self,
        current: &get_latest_backup_info::v3::Response,
    ) -> Result<Option<String>, SecurityError> {
        let keys = self.driver.machine().store().load_backup_keys().await?;
        let info = current.algorithm.deserialize_as::<RoomKeyBackupInfo>();
        Ok(keys
            .decryption_key
            .filter(|key| info.is_ok_and(|info| key.backup_key_matches(&info)))
            .map(|key| key.to_base64()))
    }

    /// Not left to `query_missing_secrets_from_other_sessions` alone, which
    /// takes any stored key for the current one and doesn't ask.
    async fn ask_for_backup_key(&self) -> Result<(), SecurityError> {
        let guard = self.driver.guard().await?;
        let mut asked = guard.query_missing_secrets_from_other_sessions().await?;
        let store = guard.store();
        let info = SecretInfo::SecretRequest(SecretName::RecoveryKey);
        let unsent = store.get_unsent_secret_requests().await?;
        if !unsent.iter().any(|request| request.info == info) {
            let request = GossipRequest {
                request_recipient: guard.user_id().to_owned(),
                request_id: TransactionId::new(),
                info,
                sent_out: false,
            };
            let changes = Changes {
                key_requests: vec![request],
                ..Default::default()
            };
            CryptoStore::save_changes(&**store, changes).await?;
            asked = true;
        }
        drop(guard);
        if asked {
            self.driver.wake_outgoing();
        }
        Ok(())
    }

    fn failed<T>(outcome: Result<T, impl std::fmt::Display>) -> bool {
        match outcome {
            Ok(_) => false,
            Err(error) => {
                eprintln!("meteor: checking the key backup failed: {error}");
                true
            }
        }
    }

    pub(super) async fn run_backup_check(&self) {
        let mut due = self.backup.check_due.lock().await;
        *due = Self::failed(self.check_backup_key().await);
    }

    /// Tells whether a check was due.
    pub(super) async fn run_backup_check_if_due(&self) -> bool {
        let mut due = self.backup.check_due.lock().await;
        let was_due = *due;
        if was_due {
            *due = Self::failed(self.check_backup_key().await);
        }
        was_due
    }

    /// For the user looking at the status. Asks the other devices only if an
    /// earlier attempt failed, since each request reaches all of them.
    pub(super) async fn refresh_key_backup(&self) {
        let mut due = self.backup.check_due.lock().await;
        *due = if *due {
            Self::failed(self.check_backup_key().await)
        } else {
            Self::failed(self.refresh_backup_existence().await)
        };
    }

    /// Fetches a room key of the backup. `None` means that this device has no
    /// access to a backup, so that asking could not have worked.
    pub async fn download_room_key(
        &self,
        room_id: &RoomId,
        session_id: &str,
    ) -> Result<Option<BackedUpKey>, SecurityError> {
        let Some((decryption_key, version)) = self.backup_access().await? else {
            return Ok(None);
        };
        let request = get_backup_keys_for_session::v3::Request::new(
            version.clone(),
            room_id.to_owned(),
            session_id.to_owned(),
        );
        let key_data = self.net.send(request).await?.key_data;
        let sessions = BackedUpSessions::from([(session_id.to_owned(), key_data)]);
        let imported = self
            .import_backed_up_keys(room_id, sessions, &decryption_key, &version)
            .await?;
        Ok(Some(if imported.usable.contains(session_id) {
            BackedUpKey::Usable
        } else {
            BackedUpKey::Unusable
        }))
    }

    /// Fetches all keys of a room and tells how many were new to this device.
    /// `None` means that it has no access to a backup, as it does for
    /// [`Self::download_room_key`].
    pub async fn download_room_keys(&self, room_id: &str) -> Result<Option<usize>, SecurityError> {
        let room_id = <&RoomId>::try_from(room_id)?;
        let mut new_here = 0;
        let downloaded = self
            .stream_room_keys(room_id, |imported| new_here += imported.new_here)
            .await?;
        Ok(downloaded.then_some(new_here))
    }

    /// Takes in all keys of a room as they arrive, and tells of each batch
    /// once it is stored. `false` means that this device has no access to a
    /// backup. What came before an error stays stored.
    pub(super) async fn stream_room_keys(
        &self,
        room_id: &RoomId,
        mut each_batch: impl FnMut(ImportedKeys),
    ) -> Result<bool, SecurityError> {
        let Some((decryption_key, version)) = self.backup_access().await? else {
            return Ok(false);
        };
        let url = self.room_keys_url(room_id, &version);
        let mut response = self
            .net
            .send_streamed(Retry::Once, |client, token| {
                let request = client.get(url.clone()).timeout(NO_TIMEOUT);
                match token {
                    Some(token) => request.bearer_auth(token),
                    None => request,
                }
            })
            .await?;

        let (chunk_sender, chunks) = mpsc::channel(STREAM_BACKLOG);
        let (batch_sender, mut batches) = mpsc::channel(STREAM_BACKLOG);
        let parsing =
            tokio::task::spawn_blocking(move || read_sessions(Chunks::new(chunks), &batch_sender));
        let receiving = async move {
            while let Some(chunk) = next_chunk(&mut response).await? {
                if chunk_sender.send(chunk).await.is_err() {
                    break;
                }
            }
            Ok::<(), SecurityError>(())
        };
        let importing = async move {
            while let Some(sessions) = batches.recv().await {
                let imported = self
                    .import_backed_up_keys(room_id, sessions, &decryption_key, &version)
                    .await?;
                each_batch(imported);
            }
            Ok::<(), SecurityError>(())
        };
        let (received, imported) = tokio::join!(receiving, importing);
        imported?;
        received?;
        parsing.await.map_err(|_| CryptoError::ShuttingDown)??;
        Ok(true)
    }

    async fn backup_access(
        &self,
    ) -> Result<Option<(Arc<BackupDecryptionKey>, String)>, SecurityError> {
        let keys = self.driver.machine().store().load_backup_keys().await?;
        Ok(keys
            .decryption_key
            .zip(keys.backup_version)
            .map(|(key, version)| (Arc::new(key), version)))
    }

    fn room_keys_url(&self, room_id: &RoomId, version: &str) -> Url {
        let mut url = self.net.homeserver().clone();
        if let Ok(mut path) = url.path_segments_mut() {
            path.pop_if_empty()
                .extend(["_matrix", "client", "v3", "room_keys", "keys"])
                .push(room_id.as_str());
        }
        url.query_pairs_mut().append_pair("version", version);
        url
    }

    /// One unreadable key costs that key, not the others. A write the store
    /// refused was of a turn another process ended: nothing of it is saved, so
    /// it is made again in the next turn, from what is here.
    ///
    /// `version` is the backup that was asked. If the device uses another one
    /// by the time the keys are saved, the store keeps them to be uploaded.
    async fn import_backed_up_keys(
        &self,
        room_id: &RoomId,
        sessions: BackedUpSessions,
        decryption_key: &Arc<BackupDecryptionKey>,
        version: &str,
    ) -> Result<ImportedKeys, SecurityError> {
        pause::at("crypto.backup.downloaded").await;
        let imported = loop {
            let keys = opened_keys(room_id, sessions.clone(), decryption_key.clone()).await?;
            let saved = self.save_room_keys(keys, version).await;
            if !self.driver.lost_turn() {
                break saved?;
            }
            self.driver.outrun_settled().await;
        };
        let new: BTreeSet<&String> = imported
            .keys
            .values()
            .flat_map(BTreeMap::values)
            .flatten()
            .collect();
        let machine = self.driver.machine();
        let store = machine.store();
        let mut usable = BTreeSet::new();
        for session_id in sessions.keys() {
            let stored = new.contains(session_id)
                || store
                    .get_inbound_group_session(room_id, session_id)
                    .await?
                    .is_some();
            if stored {
                usable.insert(session_id.clone());
            }
        }
        Ok(ImportedKeys {
            usable,
            new_here: imported.imported_count,
        })
    }

    async fn save_room_keys(
        &self,
        keys: Vec<ExportedRoomKey>,
        version: &str,
    ) -> Result<RoomKeyImportResult, SecurityError> {
        let guard = self.driver.guard().await?;
        pause::at("crypto.backup.import").await;
        Ok(guard
            .store()
            .import_room_keys(keys, Some(version), |_, _| {})
            .await?)
    }
}

/// Opening thousands of keys is no work for a task of the runtime.
async fn opened_keys(
    room_id: &RoomId,
    sessions: BackedUpSessions,
    decryption_key: Arc<BackupDecryptionKey>,
) -> Result<Vec<ExportedRoomKey>, SecurityError> {
    let room_id = room_id.to_owned();
    let opening = tokio::task::spawn_blocking(move || {
        sessions
            .into_iter()
            .filter_map(|(session_id, key)| {
                let key = key.deserialize().ok()?;
                let key = decryption_key.decrypt_session_data(key.session_data).ok()?;
                Some(ExportedRoomKey::from_backed_up_room_key(
                    room_id.clone(),
                    session_id,
                    key,
                ))
            })
            .collect()
    });
    Ok(opening.await.map_err(|_| CryptoError::ShuttingDown)?)
}

async fn next_chunk(response: &mut reqwest::Response) -> Result<Option<Bytes>, SecurityError> {
    let chunk = tokio::time::timeout(IDLE_TIMEOUT, response.chunk())
        .await
        .map_err(|_| SecurityError::BackupAnswerStalled)?;
    Ok(chunk.map_err(NetError::from).map_err(CryptoError::from)?)
}
