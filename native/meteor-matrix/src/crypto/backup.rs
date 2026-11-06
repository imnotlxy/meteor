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

use super::{security::Security, security_error::SecurityError};
use matrix_sdk_crypto::{
    GossipRequest, OlmMachine, SecretInfo,
    backups::MegolmV1BackupKey,
    olm::ExportedRoomKey,
    store::{
        CryptoStore, CryptoStoreError,
        types::{BackupDecryptionKey, Changes},
    },
    types::{
        RoomKeyBackupInfo,
        events::room::encrypted::{EncryptedEvent, RoomEventEncryptionScheme},
        requests::KeysBackupRequest,
    },
};
use meteor_dto::KeyBackupStateData;
use meteor_net::NetError;
use ruma::{
    CanonicalJsonValue, OwnedRoomId, RoomId, TransactionId,
    api::{
        client::backup::{
            add_backup_keys, create_backup_version, delete_backup_version,
            get_backup_keys_for_room, get_backup_keys_for_session, get_latest_backup_info,
        },
        error::ErrorKind,
    },
    events::secret::request::SecretName,
    serde::Raw,
};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    sync::{Mutex as StdMutex, PoisonError},
    time::Duration,
};
use tokio::sync::{Mutex, Notify, mpsc, watch};

/// A key usually comes along with its event, a moment behind it. Not a matter
/// of correctness: asking too early costs one request for nothing.
const UNDECRYPTABLE_GRACE: Duration = Duration::from_millis(100);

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

type RoomKeyId = (OwnedRoomId, String);

/// A key and the message index it has to reach back to.
pub(super) type WantedKey = (RoomKeyId, u32);

pub(super) fn wanted_key_of(room_id: &RoomId, event: &Raw<EncryptedEvent>) -> Option<WantedKey> {
    let event = event.deserialize().ok()?;
    let RoomEventEncryptionScheme::MegolmV1AesSha2(content) = event.content.scheme else {
        return None;
    };
    let key = (room_id.to_owned(), content.session_id);
    Some((key, content.ciphertext.message_index()))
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
    /// The version a new backup key last made the room keys worth fetching for.
    announced_version: StdMutex<Option<String>>,
    wanted_keys: mpsc::UnboundedSender<WantedKey>,
    wanted_keys_receiver: StdMutex<Option<mpsc::UnboundedReceiver<WantedKey>>>,
    /// The keys asked for under the current backup. Fetching one again would
    /// bring the same answer until the backup changes.
    asked_keys: StdMutex<HashSet<RoomKeyId>>,
}

impl Default for BackupSide {
    fn default() -> Self {
        let (wanted_keys, receiver) = mpsc::unbounded_channel();
        Self {
            modifying: Mutex::default(),
            phase: watch::Sender::new(BackupPhase::Unknown),
            existence: StdMutex::default(),
            check_due: Mutex::default(),
            upload_wake: Notify::new(),
            uploading: Mutex::default(),
            announced_version: StdMutex::default(),
            wanted_keys,
            wanted_keys_receiver: StdMutex::new(Some(receiver)),
            asked_keys: StdMutex::default(),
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
        ) {
            *locked(&self.backup.announced_version) = None;
            locked(&self.backup.asked_keys).clear();
        }
    }

    pub fn backup_phases(&self) -> watch::Receiver<BackupPhase> {
        self.backup.phase.subscribe()
    }

    pub async fn backup_is_enabled(&self) -> bool {
        self.driver.machine().backup_machine().enabled().await
    }

    /// The one automatic trigger for fetching room keys: a backup this device
    /// can open for the first time holds keys it may lack. The same key coming
    /// by once more changes nothing.
    fn announce_backup(&self, version: Option<String>) {
        let mut announced = locked(&self.backup.announced_version);
        if version.is_none() || *announced != version {
            *announced = version;
            drop(announced);
            locked(&self.backup.asked_keys).clear();
            self.more_events_may_decrypt();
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
        self.announce_backup(Some(version));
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
        let guard = self.driver.guard().await?;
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
    pub(super) async fn enable_backup_with_key(&self, key: &str) -> Result<bool, SecurityError> {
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

    /// Fetches a room key of the backup. `false` means that this device has
    /// no access to a backup, so that asking could not have worked.
    pub async fn download_room_key(
        &self,
        room_id: &RoomId,
        session_id: &str,
    ) -> Result<bool, SecurityError> {
        let keys = self.driver.machine().store().load_backup_keys().await?;
        let (Some(decryption_key), Some(version)) = (keys.decryption_key, keys.backup_version)
        else {
            return Ok(false);
        };
        let request = get_backup_keys_for_session::v3::Request::new(
            version.clone(),
            room_id.to_owned(),
            session_id.to_owned(),
        );
        let key_data = self.net.send(request).await?.key_data;
        let sessions = BTreeMap::from([(session_id.to_owned(), key_data)]);
        self.import_backed_up_keys(room_id, sessions, decryption_key, &version)
            .await?;
        Ok(true)
    }

    /// Fetches all keys of a room and tells how many were new to this device.
    /// `None` means that it has no access to a backup, as `false` does for
    /// [`Self::download_room_key`].
    pub async fn download_room_keys(&self, room_id: &str) -> Result<Option<usize>, SecurityError> {
        let room_id = <&RoomId>::try_from(room_id)?;
        let keys = self.driver.machine().store().load_backup_keys().await?;
        let (Some(decryption_key), Some(version)) = (keys.decryption_key, keys.backup_version)
        else {
            return Ok(None);
        };
        let request =
            get_backup_keys_for_room::v3::Request::new(version.clone(), room_id.to_owned());
        let sessions = self.net.send(request).await?.sessions;
        let imported = self
            .import_backed_up_keys(room_id, sessions, decryption_key, &version)
            .await?;
        Ok(Some(imported))
    }

    /// One unreadable key costs that key, not the others.
    async fn import_backed_up_keys(
        &self,
        room_id: &RoomId,
        sessions: BTreeMap<String, Raw<ruma::api::client::backup::KeyBackupData>>,
        decryption_key: BackupDecryptionKey,
        version: &str,
    ) -> Result<usize, SecurityError> {
        let keys: Vec<ExportedRoomKey> = sessions
            .into_iter()
            .filter_map(|(session_id, key)| {
                let key = key.deserialize().ok()?;
                let key = decryption_key.decrypt_session_data(key.session_data).ok()?;
                Some(ExportedRoomKey::from_backed_up_room_key(
                    room_id.to_owned(),
                    session_id,
                    key,
                ))
            })
            .collect();
        let guard = self.driver.guard().await?;
        let imported = guard
            .store()
            .import_room_keys(keys, Some(version), |_, _| {})
            .await?;
        Ok(imported.imported_count)
    }

    /// This event could not be decrypted for lack of its key.
    pub fn want_room_key(&self, room_id: &RoomId, event: &Raw<EncryptedEvent>) {
        if let Some(wanted) = wanted_key_of(room_id, event) {
            let _ = self.backup.wanted_keys.send(wanted);
        }
    }

    /// Fetches the keys of undecryptable events, one key at most once under
    /// the same backup.
    pub(super) async fn keep_fetching_wanted_keys(&self) {
        let receiver = locked(&self.backup.wanted_keys_receiver).take();
        let Some(mut wanted) = receiver else {
            return;
        };
        while let Some(first) = wanted.recv().await {
            tokio::time::sleep(UNDECRYPTABLE_GRACE).await;
            let mut keys = HashMap::from([first]);
            while let Ok((key, message_index)) = wanted.try_recv() {
                let earliest = keys.entry(key).or_insert(message_index);
                *earliest = message_index.min(*earliest);
            }
            for wanted_key in keys {
                if !locked(&self.backup.asked_keys).contains(&wanted_key.0) {
                    self.fetch_wanted_key(wanted_key).await;
                }
            }
        }
    }

    /// A session known here may start later than the message, and the backup
    /// hold an earlier copy of it.
    pub(super) async fn fetch_wanted_key(&self, (key, message_index): WantedKey) {
        let (room_id, session_id) = &key;
        let machine = self.driver.machine();
        let known = machine
            .store()
            .get_inbound_group_session(room_id, session_id)
            .await;
        drop(machine);
        if matches!(&known, Ok(Some(session)) if session.first_known_index() <= message_index) {
            return;
        }
        match self.download_room_key(room_id, session_id).await {
            Ok(true) => {
                locked(&self.backup.asked_keys).insert(key);
                self.more_events_may_decrypt();
            }
            // The next look comes with the next event of this key: the sender
            // may simply not have uploaded it yet.
            Ok(false) => {}
            Err(error)
                if error.net().and_then(NetError::api_kind) == Some(&ErrorKind::NotFound) => {}
            Err(error) => eprintln!("meteor: fetching a room key from the backup failed: {error}"),
        }
    }
}
