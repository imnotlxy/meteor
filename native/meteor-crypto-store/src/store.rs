//! `CryptoStore` over the file `matrix-sdk-sqlite` wrote: keys are the plain
//! bytes of what they name, as a BLOB, and values MessagePack with named
//! fields, or JSON where the SDK chose that.

use crate::{
    clock::{Clock, SystemClock},
    connections::Connections,
    error::{Result, StoreError},
    fence::{Fence, LOCK_KEY},
    hold::{HOLD_KEY, HoldSpan, LeaseHold},
    migrations,
};
use async_trait::async_trait;
use matrix_sdk_common::cross_process_lock::CrossProcessLockGeneration;
use matrix_sdk_crypto::{
    Account, DeviceData, GossipRequest, SecretInfo, TrackedUser, UserIdentityData,
    olm::{
        InboundGroupSession, OlmMessageHash, OutboundGroupSession, PickledInboundGroupSession,
        PrivateCrossSigningIdentity, SenderDataType, Session, StaticAccountData,
    },
    store::{
        CryptoStore,
        types::{
            BackupKeys, Changes, DehydratedDeviceKey, PendingChanges, RoomKeyCounts,
            RoomKeyWithheldEntry, RoomPendingKeyBundleDetails, RoomSettings,
            StoredRoomKeyBundleData,
        },
    },
    vodozemac::Curve25519PublicKey,
};
use ruma::{
    DeviceId, OwnedDeviceId, RoomId, TransactionId, UserId, events::secret::request::SecretName,
};
use rusqlite::{Connection, OptionalExtension, Row, Transaction, params};
use serde::{Serialize, de::DeserializeOwned};
use std::{
    collections::HashMap,
    fmt, fs,
    ops::Deref,
    path::Path,
    sync::{Arc, Mutex as StdMutex, MutexGuard, PoisonError, RwLock},
};
use tokio::{
    sync::{Mutex, OwnedMutexGuard},
    task,
};
use zeroize::Zeroizing;

/// The file in a store's folder.
pub const DATABASE_NAME: &str = "matrix-sdk-crypto.sqlite3";

const ACCOUNT_KEY: &str = "account";
const IDENTITY_KEY: &str = "identity";
const NEXT_BATCH_KEY: &str = "next_batch_token";
const RECOVERY_KEY: &str = "recovery_key_v1";
const BACKUP_VERSION_KEY: &str = "backup_version_v1";
const DEHYDRATED_PICKLE_KEY: &str = "dehydrated_device_pickle_key";

pub(crate) fn encode(value: &impl Serialize) -> Result<Vec<u8>> {
    Ok(rmp_serde::to_vec_named(value)?)
}

pub(crate) fn decode<T: DeserializeOwned>(value: &[u8]) -> Result<T> {
    Ok(rmp_serde::from_slice(value)?)
}

pub(crate) fn encode_json(value: &impl Serialize) -> Result<Vec<u8>> {
    Ok(serde_json::to_vec(value)?)
}

pub(crate) fn decode_json<T: DeserializeOwned>(value: &[u8]) -> Result<T> {
    Ok(serde_json::from_slice(value)?)
}

/// The `sent_out` column is what counts, a request's own field stays as it was
/// saved.
pub(crate) fn gossip_request(value: &[u8], sent_out: bool) -> Result<GossipRequest> {
    let mut request: GossipRequest = decode(value)?;
    request.sent_out = sent_out;
    Ok(request)
}

/// The `backed_up` column is what counts: marking sessions as backed up doesn't
/// touch their pickles.
fn inbound_session(value: &[u8], backed_up: bool) -> Result<InboundGroupSession> {
    let mut pickle: PickledInboundGroupSession = decode(value)?;
    pickle.backed_up = backed_up;
    InboundGroupSession::from_pickle(pickle).map_err(|_| StoreError::Unpickle)
}

fn inbound_session_of(row: &Row<'_>) -> Result<InboundGroupSession> {
    inbound_session(&row.get::<_, Vec<u8>>(0)?, row.get(1)?)
}

pub(crate) fn set_kv(connection: &Connection, key: &str, value: &[u8]) -> Result<()> {
    connection
        .prepare_cached(
            "INSERT INTO kv VALUES (?1, ?2) ON CONFLICT (key) DO UPDATE SET value = ?2",
        )?
        .execute(params![key, value])?;
    Ok(())
}

fn kv(connection: &Connection, key: &str) -> Result<Option<Vec<u8>>> {
    Ok(connection
        .prepare_cached("SELECT value FROM kv WHERE key = ?1")?
        .query_row([key], |row| row.get(0))
        .optional()?)
}

fn decoded_kv<T: DeserializeOwned>(connection: &Connection, key: &str) -> Result<Option<T>> {
    kv(connection, key)?.map(|value| decode(&value)).transpose()
}

/// The rows of a query, each made into a value.
fn collect<T>(
    connection: &Connection,
    sql: &str,
    params: impl rusqlite::Params,
    mut value_of: impl FnMut(&Row<'_>) -> Result<T>,
) -> Result<Vec<T>> {
    let mut statement = connection.prepare_cached(sql)?;
    let mut rows = statement.query(params)?;
    let mut values = Vec::new();
    while let Some(row) = rows.next()? {
        values.push(value_of(row)?);
    }
    Ok(values)
}

fn blob(row: &Row<'_>) -> Result<Vec<u8>> {
    Ok(row.get(0)?)
}

fn request_where(
    connection: &Connection,
    sql: &str,
    key: [Vec<u8>; 1],
) -> Result<Option<GossipRequest>> {
    let stored: Option<(Vec<u8>, bool)> = connection
        .prepare_cached(sql)?
        .query_row(key, |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?;
    stored
        .map(|(data, sent_out)| gossip_request(&data, sent_out))
        .transpose()
}

fn save_olm_and_rest(
    transaction: &Transaction<'_>,
    changes: Changes,
    prepared: Prepared,
) -> Result<()> {
    if let Some(identity) = &prepared.private_identity {
        set_kv(transaction, IDENTITY_KEY, &encode(identity)?)?;
    }
    if let Some(token) = &changes.next_batch_token {
        set_kv(transaction, NEXT_BATCH_KEY, &encode(token)?)?;
    }
    if let Some(key) = &changes.backup_decryption_key {
        set_kv(transaction, RECOVERY_KEY, &encode(key)?)?;
    }
    if let Some(version) = &changes.backup_version {
        set_kv(transaction, BACKUP_VERSION_KEY, &encode(version)?)?;
    }
    if let Some(key) = &changes.dehydrated_device_pickle_key {
        set_kv(transaction, DEHYDRATED_PICKLE_KEY, &encode(key)?)?;
    }

    let mut set_device = transaction.prepare_cached(
        "INSERT INTO device (user_id, device_id, data) VALUES (?1, ?2, ?3)
         ON CONFLICT (user_id, device_id) DO UPDATE SET data = ?3",
    )?;
    for device in changes.devices.new.iter().chain(&changes.devices.changed) {
        set_device.execute(params![
            device.user_id().as_bytes(),
            device.device_id().as_bytes(),
            encode(device)?
        ])?;
    }
    let mut delete_device =
        transaction.prepare_cached("DELETE FROM device WHERE user_id = ?1 AND device_id = ?2")?;
    for device in &changes.devices.deleted {
        delete_device.execute(params![
            device.user_id().as_bytes(),
            device.device_id().as_bytes()
        ])?;
    }

    let mut set_identity = transaction.prepare_cached(
        "INSERT INTO identity (user_id, data) VALUES (?1, ?2)
         ON CONFLICT (user_id) DO UPDATE SET data = ?2",
    )?;
    for identity in changes
        .identities
        .changed
        .iter()
        .chain(&changes.identities.new)
    {
        set_identity.execute(params![identity.user_id().as_bytes(), encode(identity)?])?;
    }

    let mut set_session = transaction.prepare_cached(
        "INSERT INTO session (session_id, sender_key, data) VALUES (?1, ?2, ?3)
         ON CONFLICT (session_id) DO UPDATE SET data = ?3",
    )?;
    for (session_id, sender_key, pickle) in &prepared.sessions {
        set_session.execute(params![
            session_id.as_bytes(),
            sender_key.as_bytes(),
            encode(pickle)?
        ])?;
    }

    let mut set_inbound = transaction.prepare_cached(
        "INSERT INTO inbound_group_session
             (session_id, room_id, data, backed_up, sender_key, sender_data_type)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT (session_id) DO UPDATE
         SET data = ?3, backed_up = ?4, sender_key = ?5, sender_data_type = ?6",
    )?;
    for (room_id, session_id, pickle, sender_key) in &prepared.inbound_sessions {
        set_inbound.execute(params![
            session_id.as_bytes(),
            room_id.as_bytes(),
            encode(pickle)?,
            pickle.backed_up,
            sender_key.as_bytes(),
            pickle.sender_data.to_type() as u8,
        ])?;
    }

    let mut set_outbound = transaction.prepare_cached(
        "INSERT INTO outbound_group_session (room_id, data) VALUES (?1, ?2)
         ON CONFLICT (room_id) DO UPDATE SET data = ?2",
    )?;
    for (room_id, pickle) in &prepared.outbound_sessions {
        set_outbound.execute(params![room_id.as_bytes(), encode_json(pickle)?])?;
    }

    let mut add_hash = transaction
        .prepare_cached("INSERT INTO olm_hash (data) VALUES (?1) ON CONFLICT DO NOTHING")?;
    for hash in &changes.message_hashes {
        add_hash.execute([rmp_serde::to_vec(hash)?])?;
    }

    // The first `ON CONFLICT` updates a request saved again, the second
    // replaces an older request for the same secret.
    let mut set_key_request = transaction.prepare_cached(
        "INSERT INTO key_requests (request_id, sent_out, data, info) VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT (request_id) DO UPDATE SET sent_out = ?2, data = ?3, info = ?4
         ON CONFLICT (info) DO UPDATE SET request_id = ?1, sent_out = ?2, data = ?3",
    )?;
    for request in &changes.key_requests {
        set_key_request.execute(params![
            request.request_id.as_bytes(),
            request.sent_out,
            encode(request)?,
            request.info.as_key().as_bytes(),
        ])?;
    }

    let mut set_withheld = transaction.prepare_cached(
        "INSERT INTO direct_withheld_info (session_id, room_id, data) VALUES (?1, ?2, ?3)
         ON CONFLICT (session_id) DO UPDATE SET room_id = ?2, data = ?3",
    )?;
    for (room_id, entries) in &changes.withheld_session_info {
        for (session_id, entry) in entries {
            set_withheld.execute(params![
                session_id.as_bytes(),
                room_id.as_bytes(),
                encode_json(entry)?
            ])?;
        }
    }

    let mut set_room_settings = transaction.prepare_cached(
        "INSERT INTO room_settings (room_id, data) VALUES (?1, ?2)
         ON CONFLICT (room_id) DO UPDATE SET data = ?2",
    )?;
    for (room_id, settings) in &changes.room_settings {
        set_room_settings.execute(params![room_id.as_bytes(), encode(settings)?])?;
    }

    // The same secret can come in many times.
    let mut set_secret = transaction.prepare_cached(
        "INSERT OR IGNORE INTO secrets_inbox (secret_name, secret) VALUES (?1, ?2)",
    )?;
    for secret in &changes.secrets {
        set_secret.execute(params![
            secret.secret_name.to_string().as_bytes(),
            encode_json(secret.secret.deref())?
        ])?;
    }

    let mut set_bundle = transaction.prepare_cached(
        "INSERT INTO received_room_key_bundle (room_id, sender_user_id, bundle_data)
         VALUES (?1, ?2, ?3)
         ON CONFLICT (room_id, sender_user_id) DO UPDATE SET bundle_data = ?3",
    )?;
    for bundle in &changes.received_room_key_bundles {
        set_bundle.execute(params![
            bundle.bundle_data.room_id.as_bytes(),
            bundle.sender_user.as_bytes(),
            encode(bundle)?
        ])?;
    }

    let mut set_downloaded = transaction.prepare_cached(
        "INSERT INTO room_key_backups_fully_downloaded (room_id) VALUES (?1)
         ON CONFLICT (room_id) DO NOTHING",
    )?;
    for room_id in &changes.room_key_backups_fully_downloaded {
        set_downloaded.execute([room_id.as_bytes()])?;
    }

    let mut set_pending_bundle = transaction.prepare_cached(
        "INSERT INTO rooms_pending_key_bundle (room_id, data) VALUES (?1, ?2)
         ON CONFLICT (room_id) DO UPDATE SET data = ?2",
    )?;
    let mut delete_pending_bundle =
        transaction.prepare_cached("DELETE FROM rooms_pending_key_bundle WHERE room_id = ?1")?;
    for (room_id, details) in &changes.rooms_pending_key_bundle {
        match details {
            Some(details) => {
                set_pending_bundle.execute(params![room_id.as_bytes(), encode(details)?])?;
            }
            None => {
                delete_pending_bundle.execute([room_id.as_bytes()])?;
            }
        }
    }
    Ok(())
}

/// What pickling gave for a `save_changes`, which takes awaiting the sessions'
/// locks and so happens outside of the transaction.
struct Prepared {
    private_identity: Option<matrix_sdk_crypto::olm::PickledCrossSigningIdentity>,
    sessions: Vec<(String, String, matrix_sdk_crypto::olm::PickledSession)>,
    inbound_sessions: Vec<(String, String, PickledInboundGroupSession, String)>,
    outbound_sessions: Vec<(String, matrix_sdk_crypto::olm::PickledOutboundGroupSession)>,
}

impl Prepared {
    async fn of(changes: &mut Changes) -> Self {
        let private_identity = match changes.private_identity.take() {
            Some(identity) => Some(identity.pickle().await),
            None => None,
        };
        let mut sessions = Vec::new();
        for session in std::mem::take(&mut changes.sessions) {
            let session_id = session.session_id().to_owned();
            let sender_key = session.sender_key().to_base64();
            sessions.push((session_id, sender_key, session.pickle().await));
        }
        let mut inbound_sessions = Vec::new();
        for session in std::mem::take(&mut changes.inbound_group_sessions) {
            let room_id = session.room_id().to_string();
            let session_id = session.session_id().to_owned();
            let sender_key = session.sender_key().to_base64();
            let pickle = session.pickle().await;
            inbound_sessions.push((room_id, session_id, pickle, sender_key));
        }
        let mut outbound_sessions = Vec::new();
        for session in std::mem::take(&mut changes.outbound_group_sessions) {
            let room_id = session.room_id().to_string();
            outbound_sessions.push((room_id, session.pickle().await));
        }
        Self {
            private_identity,
            sessions,
            inbound_sessions,
            outbound_sessions,
        }
    }
}

/// What a [`HeldSave`] keeps from the file until its commit: the saves from
/// the one with the token on, in their order, and the account as last saved.
#[derive(Default)]
struct Stash {
    changes: Vec<(Changes, Prepared)>,
    account: Option<matrix_sdk_crypto::olm::PickledAccount>,
}

impl Stash {
    fn is_empty(&self) -> bool {
        self.changes.is_empty() && self.account.is_none()
    }

    fn save(self, transaction: &Transaction<'_>) -> Result<()> {
        if let Some(account) = &self.account {
            set_kv(transaction, ACCOUNT_KEY, &encode(account)?)?;
        }
        for (changes, prepared) in self.changes {
            save_olm_and_rest(transaction, changes, prepared)?;
        }
        Ok(())
    }
}

struct Inner {
    connections: Connections,
    fence: Arc<Fence>,
    clock: Arc<dyn Clock>,
    static_account: RwLock<Option<StaticAccountData>>,
    /// Pickling happens before the transaction, so saves taking turns is what
    /// keeps an older pickle from going over a newer one.
    saving: Mutex<()>,
    /// There while a [`HeldSave`] is out.
    stash: StdMutex<Option<Stash>>,
    held_saves: Arc<Mutex<()>>,
}

/// A sync's save that waits for something of the caller's to be saved with
/// it, see [`OlmStore::hold_token_save`].
#[must_use = "a save that is held and never committed is lost"]
pub struct HeldSave {
    store: OlmStore,
    _turn: OwnedMutexGuard<()>,
}

impl fmt::Debug for HeldSave {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("HeldSave").finish_non_exhaustive()
    }
}

impl HeldSave {
    /// Saves what was held, and with it what `edit` makes of the custom value
    /// under `key`, in one transaction: all of it reaches the file or nothing
    /// does. `edit` is given the value as that transaction finds it, and
    /// `None` stands for no value on either side.
    ///
    /// After a failure the machine is ahead of the store, as it is after any
    /// commit the lease refused, so the turn counts as lost.
    pub async fn commit_with(
        self,
        key: &str,
        edit: impl FnOnce(Option<Vec<u8>>) -> Result<Option<Vec<u8>>> + Send + 'static,
    ) -> Result<()> {
        let saving = self.store.0.saving.lock().await;
        let stash = self.store.stash().take().unwrap_or_default();
        let held_something = !stash.is_empty();
        let key = key.to_owned();
        let saved = self
            .store
            .write(move |transaction| {
                stash.save(transaction)?;
                let stored = kv(transaction, &key)?;
                let edited = edit(stored.clone())?;
                if edited == stored {
                    return Ok(());
                }
                match edited {
                    Some(value) => set_kv(transaction, &key, &value)?,
                    None => {
                        transaction.execute("DELETE FROM kv WHERE key = ?1", [&key])?;
                    }
                }
                Ok(())
            })
            .await;
        drop(saving);
        if saved.is_err() && held_something {
            self.store.0.fence.save_abandoned();
        }
        saved
    }
}

impl Drop for HeldSave {
    fn drop(&mut self) {
        let abandoned = self.store.stash().take();
        if abandoned.is_some_and(|stash| !stash.is_empty()) {
            self.store.0.fence.save_abandoned();
        }
    }
}

/// What `OlmMachine` keeps of an account, in the file of the crypto store.
/// Clones share the store.
#[derive(Clone)]
pub struct OlmStore(Arc<Inner>);

impl fmt::Debug for OlmStore {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("OlmStore").finish_non_exhaustive()
    }
}

impl OlmStore {
    /// Opens the store in `dir` for `holder`, the name it takes leases under,
    /// creating it or bringing it up to date.
    pub async fn open(dir: impl AsRef<Path>, holder: &str) -> Result<Self> {
        Self::open_with_clock(dir, holder, Arc::new(SystemClock)).await
    }

    /// [`Self::open`] for a test of what the clocks do to leases and holds.
    pub async fn open_with_clock(
        dir: impl AsRef<Path>,
        holder: &str,
        clock: Arc<dyn Clock>,
    ) -> Result<Self> {
        let dir = dir.as_ref().to_owned();
        let path = dir.join(DATABASE_NAME);
        let creating = task::spawn_blocking(move || fs::create_dir_all(dir)).await;
        creating
            .map_err(|_| StoreError::Panicked)?
            .map_err(StoreError::CreateDir)?;

        let connections = Connections::open(path).await?;
        migrations::run(&connections).await?;
        connections
            .on_writer(|writer| {
                if let Err(error) = writer.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);") {
                    eprintln!("meteor: moving the crypto log into the store failed: {error}");
                }
                // Has SQLite look at all tables rather than those this
                // connection used, which are none. After the checkpoint, so
                // that what it writes doesn't hold up opening with a sync of
                // the whole file.
                writer.execute_batch("PRAGMA optimize = 0x10002;")?;
                Ok(())
            })
            .await?;
        Ok(Self(Arc::new(Inner {
            connections,
            fence: Arc::new(Fence::new(holder)),
            clock,
            static_account: RwLock::default(),
            saving: Mutex::default(),
            stash: StdMutex::default(),
            held_saves: Arc::default(),
        })))
    }

    /// The turn this store's holder has on it.
    pub fn fence(&self) -> Arc<Fence> {
        self.0.fence.clone()
    }

    /// What this store's holder keeps the lease with between its guards.
    pub fn lease_hold(&self) -> LeaseHold {
        LeaseHold::new(self.clone(), self.0.fence.holder())
    }

    pub(crate) fn clock(&self) -> &dyn Clock {
        &*self.0.clock
    }

    fn stash(&self) -> MutexGuard<'_, Option<Stash>> {
        self.0.stash.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Has the next save that carries a to-device token wait, with every save
    /// that follows it and the account, until [`HeldSave::commit_with`] writes
    /// them along with something of the caller's. That is how what a sync
    /// brought for someone else is kept in the transaction that acknowledges
    /// the sync: the machine saves by itself, with no place for anything of
    /// ours.
    ///
    /// Saves before that one are written as they come: a new Olm session is
    /// saved ahead of the events it decrypts, and read back from the file.
    /// Nothing that is held shows to a read before the commit, so this is for
    /// the one call into the machine that takes a sync in, committed right
    /// after it. One hold is out at a time, the next waits for it.
    pub async fn hold_token_save(&self) -> HeldSave {
        let turn = self.0.held_saves.clone().lock_owned().await;
        *self.stash() = Some(Stash::default());
        HeldSave {
            store: self.clone(),
            _turn: turn,
        }
    }

    pub fn get_static_account(&self) -> Option<StaticAccountData> {
        self.0
            .static_account
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    fn remember_account(&self, account: &Account) {
        *self
            .0
            .static_account
            .write()
            .unwrap_or_else(PoisonError::into_inner) = Some(account.static_data().clone());
    }

    pub(crate) async fn read<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Connection) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        self.0.connections.read(work).await
    }

    /// One value by a query's key, decoded with `decode_value`.
    async fn one<T: Send + 'static>(
        &self,
        sql: &'static str,
        key: impl rusqlite::Params + Send + 'static,
        decode_value: fn(&[u8]) -> Result<T>,
    ) -> Result<Option<T>> {
        self.read(move |connection| {
            let stored: Option<Vec<u8>> = connection
                .prepare_cached(sql)?
                .query_row(key, |row| row.get(0))
                .optional()?;
            stored.map(|data| decode_value(&data)).transpose()
        })
        .await
    }

    /// The only way anything but a lease and the end of a hold on it reaches
    /// the file. A transaction that changes nothing has nothing to be refused.
    pub(crate) async fn write<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Transaction<'_>) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let fence = self.0.fence.clone();
        self.0
            .connections
            .write(move |transaction| {
                let changes_before = transaction.total_changes();
                let value = work(transaction)?;
                let changed = transaction.total_changes() != changes_before;
                if changed && !fence.allows_commit(transaction)? {
                    return Err(StoreError::LeaseLost);
                }
                Ok(value)
            })
            .await
    }

    pub(crate) async fn write_unfenced<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Transaction<'_>) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        self.0.connections.write(work).await
    }
}

fn owned_bytes(value: impl AsRef<[u8]>) -> [Vec<u8>; 1] {
    [value.as_ref().to_vec()]
}

#[async_trait]
impl CryptoStore for OlmStore {
    type Error = StoreError;

    async fn load_account(&self) -> Result<Option<Account>> {
        let pickle = self
            .read(|connection| decoded_kv(connection, ACCOUNT_KEY))
            .await?;
        let Some(pickle) = pickle else {
            return Ok(None);
        };
        let account = Account::from_pickle(pickle).map_err(|_| StoreError::Unpickle)?;
        self.remember_account(&account);
        Ok(Some(account))
    }

    async fn load_identity(&self) -> Result<Option<PrivateCrossSigningIdentity>> {
        let pickle = self
            .read(|connection| decoded_kv(connection, IDENTITY_KEY))
            .await?;
        pickle
            .map(|pickle| {
                PrivateCrossSigningIdentity::from_pickle(pickle).map_err(|_| StoreError::Unpickle)
            })
            .transpose()
    }

    async fn save_pending_changes(&self, changes: PendingChanges) -> Result<()> {
        let _saving = self.0.saving.lock().await;
        let Some(account) = changes.account else {
            return Ok(());
        };
        self.remember_account(&account);
        let pickle = account.pickle();
        let pickle = match self.stash().as_mut() {
            Some(stash) if !stash.changes.is_empty() => {
                stash.account = Some(pickle);
                return Ok(());
            }
            _ => pickle,
        };
        self.write(move |transaction| set_kv(transaction, ACCOUNT_KEY, &encode(&pickle)?))
            .await
    }

    async fn save_changes(&self, mut changes: Changes) -> Result<()> {
        let _saving = self.0.saving.lock().await;
        let prepared = Prepared::of(&mut changes).await;
        let (changes, prepared) = match self.stash().as_mut() {
            Some(stash) if changes.next_batch_token.is_some() || !stash.changes.is_empty() => {
                stash.changes.push((changes, prepared));
                return Ok(());
            }
            _ => (changes, prepared),
        };
        self.write(move |transaction| save_olm_and_rest(transaction, changes, prepared))
            .await
    }

    async fn save_inbound_group_sessions(
        &self,
        sessions: Vec<InboundGroupSession>,
        _backed_up_to_version: Option<&str>,
    ) -> Result<()> {
        self.save_changes(Changes {
            inbound_group_sessions: sessions,
            ..Changes::default()
        })
        .await
    }

    async fn get_sessions(&self, sender_key: &str) -> Result<Option<Vec<Session>>> {
        let device_keys = self.get_own_device().await?.as_device_keys().clone();
        let sender_key = owned_bytes(sender_key);
        let sessions = self
            .read(move |connection| {
                collect(
                    connection,
                    "SELECT data FROM session WHERE sender_key = ?1",
                    sender_key,
                    |row| {
                        let pickle = decode(&blob(row)?)?;
                        Session::from_pickle(device_keys.clone(), pickle)
                            .map_err(|_| StoreError::Unpickle)
                    },
                )
            })
            .await?;
        Ok((!sessions.is_empty()).then_some(sessions))
    }

    async fn get_inbound_group_session(
        &self,
        room_id: &RoomId,
        session_id: &str,
    ) -> Result<Option<InboundGroupSession>> {
        let room_id = room_id.to_owned();
        let session_id = owned_bytes(session_id);
        self.read(move |connection| {
            let found: Option<(Vec<u8>, Vec<u8>, bool)> = connection
                .prepare_cached(
                    "SELECT room_id, data, backed_up FROM inbound_group_session
                     WHERE session_id = ?1",
                )?
                .query_row(session_id, |row| {
                    Ok((row.get(0)?, row.get(1)?, row.get(2)?))
                })
                .optional()?;
            found
                .filter(|(stored_room, ..)| stored_room == room_id.as_bytes())
                .map(|(_, data, backed_up)| inbound_session(&data, backed_up))
                .transpose()
        })
        .await
    }

    async fn get_inbound_group_sessions(&self) -> Result<Vec<InboundGroupSession>> {
        self.read(|connection| {
            collect(
                connection,
                "SELECT data, backed_up FROM inbound_group_session",
                (),
                inbound_session_of,
            )
        })
        .await
    }

    async fn get_inbound_group_sessions_by_room_id(
        &self,
        room_id: &RoomId,
    ) -> Result<Vec<InboundGroupSession>> {
        let room_id = owned_bytes(room_id.as_bytes());
        self.read(move |connection| {
            collect(
                connection,
                "SELECT data, backed_up FROM inbound_group_session WHERE room_id = ?1",
                room_id,
                inbound_session_of,
            )
        })
        .await
    }

    async fn get_inbound_group_sessions_for_device_batch(
        &self,
        sender_key: Curve25519PublicKey,
        sender_data_type: SenderDataType,
        after_session_id: Option<String>,
        limit: usize,
    ) -> Result<Vec<InboundGroupSession>> {
        // The empty key sorts before all real ones.
        let after_session_id = after_session_id.unwrap_or_default();
        self.read(move |connection| {
            collect(
                connection,
                "SELECT data, backed_up FROM inbound_group_session
                 WHERE sender_key = ?1 AND sender_data_type = ?2 AND session_id > ?3
                 ORDER BY session_id
                 LIMIT ?4",
                params![
                    sender_key.to_base64().as_bytes(),
                    sender_data_type as u8,
                    after_session_id.as_bytes(),
                    limit,
                ],
                inbound_session_of,
            )
        })
        .await
    }

    async fn inbound_group_session_counts(
        &self,
        _backup_version: Option<&str>,
    ) -> Result<RoomKeyCounts> {
        self.read(|connection| {
            let total = connection
                .prepare_cached("SELECT count(*) FROM inbound_group_session")?
                .query_row((), |row| row.get(0))?;
            let backed_up = connection
                .prepare_cached(
                    "SELECT count(*) FROM inbound_group_session WHERE backed_up = TRUE",
                )?
                .query_row((), |row| row.get(0))?;
            Ok(RoomKeyCounts { total, backed_up })
        })
        .await
    }

    async fn inbound_group_sessions_for_backup(
        &self,
        _backup_version: &str,
        limit: usize,
    ) -> Result<Vec<InboundGroupSession>> {
        self.read(move |connection| {
            collect(
                connection,
                "SELECT data FROM inbound_group_session WHERE backed_up = FALSE LIMIT ?1",
                [limit],
                |row| inbound_session(&blob(row)?, false),
            )
        })
        .await
    }

    async fn mark_inbound_group_sessions_as_backed_up(
        &self,
        _backup_version: &str,
        session_ids: &[(&RoomId, &str)],
    ) -> Result<()> {
        let session_ids: Vec<String> = session_ids
            .iter()
            .map(|(_, session_id)| (*session_id).to_owned())
            .collect();
        self.write(move |transaction| {
            let mut mark = transaction.prepare_cached(
                "UPDATE inbound_group_session SET backed_up = TRUE WHERE session_id = ?1",
            )?;
            for session_id in &session_ids {
                mark.execute([session_id.as_bytes()])?;
            }
            Ok(())
        })
        .await
    }

    async fn reset_backup_state(&self) -> Result<()> {
        self.write(|transaction| {
            transaction.execute("UPDATE inbound_group_session SET backed_up = FALSE", ())?;
            Ok(())
        })
        .await
    }

    async fn load_backup_keys(&self) -> Result<BackupKeys> {
        self.read(|connection| {
            Ok(BackupKeys {
                backup_version: decoded_kv(connection, BACKUP_VERSION_KEY)?,
                decryption_key: decoded_kv(connection, RECOVERY_KEY)?,
            })
        })
        .await
    }

    async fn load_dehydrated_device_pickle_key(&self) -> Result<Option<DehydratedDeviceKey>> {
        self.read(|connection| decoded_kv(connection, DEHYDRATED_PICKLE_KEY))
            .await
    }

    async fn delete_dehydrated_device_pickle_key(&self) -> Result<()> {
        self.remove_custom_value(DEHYDRATED_PICKLE_KEY).await
    }

    async fn get_outbound_group_session(
        &self,
        room_id: &RoomId,
    ) -> Result<Option<OutboundGroupSession>> {
        let stored = self
            .one(
                "SELECT data FROM outbound_group_session WHERE room_id = ?1",
                owned_bytes(room_id.as_bytes()),
                |data| Ok(data.to_vec()),
            )
            .await?;
        let Some(stored) = stored else {
            return Ok(None);
        };
        let account = self.get_static_account().ok_or(StoreError::AccountUnset)?;
        OutboundGroupSession::from_pickle(
            account.device_id,
            account.identity_keys,
            decode_json(&stored)?,
        )
        .map(Some)
        .map_err(|_| StoreError::Unpickle)
    }

    async fn load_tracked_users(&self) -> Result<Vec<TrackedUser>> {
        self.read(|connection| {
            collect(connection, "SELECT data FROM tracked_user", (), |row| {
                decode(&blob(row)?)
            })
        })
        .await
    }

    async fn save_tracked_users(&self, tracked_users: &[(&UserId, bool)]) -> Result<()> {
        let users = tracked_users
            .iter()
            .map(|(user_id, dirty)| {
                let user = TrackedUser {
                    user_id: (*user_id).into(),
                    dirty: *dirty,
                };
                Ok((user_id.as_bytes().to_vec(), encode(&user)?))
            })
            .collect::<Result<Vec<_>>>()?;
        self.write(move |transaction| {
            let mut save = transaction.prepare_cached(
                "INSERT INTO tracked_user (user_id, data) VALUES (?1, ?2)
                 ON CONFLICT (user_id) DO UPDATE SET data = ?2",
            )?;
            for (user_id, data) in &users {
                save.execute(params![user_id, data])?;
            }
            Ok(())
        })
        .await
    }

    async fn get_device(
        &self,
        user_id: &UserId,
        device_id: &DeviceId,
    ) -> Result<Option<DeviceData>> {
        self.one(
            "SELECT data FROM device WHERE user_id = ?1 AND device_id = ?2",
            [user_id.as_bytes().to_vec(), device_id.as_bytes().to_vec()],
            decode,
        )
        .await
    }

    async fn get_user_devices(
        &self,
        user_id: &UserId,
    ) -> Result<HashMap<OwnedDeviceId, DeviceData>> {
        let user_id = owned_bytes(user_id.as_bytes());
        let devices = self
            .read(move |connection| {
                collect(
                    connection,
                    "SELECT data FROM device WHERE user_id = ?1",
                    user_id,
                    |row| decode::<DeviceData>(&blob(row)?),
                )
            })
            .await?;
        Ok(devices
            .into_iter()
            .map(|device| (device.device_id().to_owned(), device))
            .collect())
    }

    async fn get_own_device(&self) -> Result<DeviceData> {
        let account = self.get_static_account().ok_or(StoreError::AccountUnset)?;
        self.get_device(&account.user_id, &account.device_id)
            .await?
            .ok_or(StoreError::AccountUnset)
    }

    async fn get_user_identity(&self, user_id: &UserId) -> Result<Option<UserIdentityData>> {
        self.one(
            "SELECT data FROM identity WHERE user_id = ?1",
            owned_bytes(user_id.as_bytes()),
            decode,
        )
        .await
    }

    async fn is_message_known(&self, message_hash: &OlmMessageHash) -> Result<bool> {
        let hash = rmp_serde::to_vec(message_hash)?;
        self.read(move |connection| {
            Ok(connection
                .prepare_cached("SELECT EXISTS (SELECT 1 FROM olm_hash WHERE data = ?1)")?
                .query_row([hash], |row| row.get(0))?)
        })
        .await
    }

    async fn get_outgoing_secret_requests(
        &self,
        request_id: &TransactionId,
    ) -> Result<Option<GossipRequest>> {
        let request_id = owned_bytes(request_id.as_bytes());
        self.read(move |connection| {
            request_where(
                connection,
                "SELECT data, sent_out FROM key_requests WHERE request_id = ?1",
                request_id,
            )
        })
        .await
    }

    async fn get_secret_request_by_info(
        &self,
        key_info: &SecretInfo,
    ) -> Result<Option<GossipRequest>> {
        let info = owned_bytes(key_info.as_key());
        self.read(move |connection| {
            request_where(
                connection,
                "SELECT data, sent_out FROM key_requests WHERE info = ?1",
                info,
            )
        })
        .await
    }

    async fn get_unsent_secret_requests(&self) -> Result<Vec<GossipRequest>> {
        self.read(|connection| {
            collect(
                connection,
                "SELECT data FROM key_requests WHERE sent_out = FALSE",
                (),
                |row| gossip_request(&blob(row)?, false),
            )
        })
        .await
    }

    async fn delete_outgoing_secret_requests(&self, request_id: &TransactionId) -> Result<()> {
        let request_id = owned_bytes(request_id.as_bytes());
        self.write(move |transaction| {
            transaction.execute("DELETE FROM key_requests WHERE request_id = ?1", request_id)?;
            Ok(())
        })
        .await
    }

    async fn get_secrets_from_inbox(
        &self,
        secret_name: &SecretName,
    ) -> Result<Vec<Zeroizing<String>>> {
        let secret_name = owned_bytes(secret_name.to_string());
        self.read(move |connection| {
            collect(
                connection,
                "SELECT secret FROM secrets_inbox WHERE secret_name = ?1",
                secret_name,
                |row| decode_json::<String>(&blob(row)?).map(Zeroizing::new),
            )
        })
        .await
    }

    async fn delete_secrets_from_inbox(&self, secret_name: &SecretName) -> Result<()> {
        let secret_name = owned_bytes(secret_name.to_string());
        self.write(move |transaction| {
            transaction.execute(
                "DELETE FROM secrets_inbox WHERE secret_name = ?1",
                secret_name,
            )?;
            Ok(())
        })
        .await
    }

    async fn get_withheld_info(
        &self,
        room_id: &RoomId,
        session_id: &str,
    ) -> Result<Option<RoomKeyWithheldEntry>> {
        self.one(
            "SELECT data FROM direct_withheld_info WHERE session_id = ?1 AND room_id = ?2",
            [session_id.as_bytes().to_vec(), room_id.as_bytes().to_vec()],
            decode_json,
        )
        .await
    }

    async fn get_withheld_sessions_by_room_id(
        &self,
        room_id: &RoomId,
    ) -> Result<Vec<RoomKeyWithheldEntry>> {
        let room_id = owned_bytes(room_id.as_bytes());
        self.read(move |connection| {
            collect(
                connection,
                "SELECT data FROM direct_withheld_info WHERE room_id = ?1",
                room_id,
                |row| decode_json(&blob(row)?),
            )
        })
        .await
    }

    async fn get_room_settings(&self, room_id: &RoomId) -> Result<Option<RoomSettings>> {
        self.one(
            "SELECT data FROM room_settings WHERE room_id = ?1",
            owned_bytes(room_id.as_bytes()),
            decode,
        )
        .await
    }

    async fn get_received_room_key_bundle_data(
        &self,
        room_id: &RoomId,
        user_id: &UserId,
    ) -> Result<Option<StoredRoomKeyBundleData>> {
        self.one(
            "SELECT bundle_data FROM received_room_key_bundle
             WHERE room_id = ?1 AND sender_user_id = ?2",
            [room_id.as_bytes().to_vec(), user_id.as_bytes().to_vec()],
            decode,
        )
        .await
    }

    async fn has_downloaded_all_room_keys(&self, room_id: &RoomId) -> Result<bool> {
        let room_id = owned_bytes(room_id.as_bytes());
        self.read(move |connection| {
            Ok(connection
                .prepare_cached(
                    "SELECT EXISTS (
                         SELECT 1 FROM room_key_backups_fully_downloaded WHERE room_id = ?1
                     )",
                )?
                .query_row(room_id, |row| row.get(0))?)
        })
        .await
    }

    async fn get_pending_key_bundle_details_for_room(
        &self,
        room_id: &RoomId,
    ) -> Result<Option<RoomPendingKeyBundleDetails>> {
        self.one(
            "SELECT data FROM rooms_pending_key_bundle WHERE room_id = ?1",
            owned_bytes(room_id.as_bytes()),
            decode,
        )
        .await
    }

    async fn get_all_rooms_pending_key_bundles(&self) -> Result<Vec<RoomPendingKeyBundleDetails>> {
        self.read(|connection| {
            collect(
                connection,
                "SELECT data FROM rooms_pending_key_bundle",
                (),
                |row| decode(&blob(row)?),
            )
        })
        .await
    }

    async fn get_custom_value(&self, key: &str) -> Result<Option<Vec<u8>>> {
        let key = key.to_owned();
        self.read(move |connection| kv(connection, &key)).await
    }

    async fn set_custom_value(&self, key: &str, value: Vec<u8>) -> Result<()> {
        let key = key.to_owned();
        self.write(move |transaction| set_kv(transaction, &key, &value))
            .await
    }

    async fn remove_custom_value(&self, key: &str) -> Result<()> {
        let key = key.to_owned();
        self.write(move |transaction| {
            transaction.execute("DELETE FROM kv WHERE key = ?1", [key])?;
            Ok(())
        })
        .await
    }

    /// Outside of the fence: it is how a process that lost its turn gets a
    /// new one. The lease on the store is not to be had while another holder
    /// keeps a hold on it, see [`crate::hold`]. See
    /// <https://sqlite.org/lang_upsert.html> for `excluded`.
    async fn try_take_leased_lock(
        &self,
        lease_duration_ms: u32,
        key: &str,
        holder: &str,
    ) -> Result<Option<CrossProcessLockGeneration>> {
        let key = key.to_owned();
        let holder = holder.to_owned();
        let now = self.clock().wall();
        let expiration = now + u64::from(lease_duration_ms);
        let hold_until = HoldSpan::at(self.clock());
        self.write_unfenced(move |transaction| {
            Ok(transaction
                .prepare_cached(
                    "INSERT INTO lease_locks (key, holder, expiration)
                     VALUES (?1, ?2, ?3)
                     ON CONFLICT (key) DO UPDATE SET
                         holder = excluded.holder,
                         expiration = excluded.expiration,
                         generation = CASE holder
                             WHEN excluded.holder THEN generation
                             ELSE generation + 1
                         END
                     WHERE (holder = excluded.holder OR expiration < ?4)
                         AND NOT EXISTS (
                             SELECT 1 FROM lease_locks AS hold
                             WHERE ?1 = ?5 AND hold.key = ?6 AND hold.holder != ?2
                                 AND hold.expiration BETWEEN ?7 AND ?8
                         )
                     RETURNING generation",
                )?
                .query_row(
                    params![
                        key,
                        holder,
                        expiration,
                        now,
                        LOCK_KEY,
                        HOLD_KEY,
                        hold_until.earliest,
                        hold_until.latest
                    ],
                    |row| row.get(0),
                )
                .optional()?)
        })
        .await
    }

    async fn next_batch_token(&self) -> Result<Option<String>> {
        let token = self
            .read(|connection| decoded_kv::<Option<String>>(connection, NEXT_BATCH_KEY))
            .await?;
        Ok(token.flatten())
    }

    async fn close(&self) -> Result<()> {
        self.0.connections.close().await;
        Ok(())
    }

    async fn reopen(&self) -> Result<()> {
        self.0.connections.reopen().await
    }

    async fn get_size(&self) -> Result<Option<usize>> {
        self.read(|connection| {
            let page_size: usize =
                connection.query_row("PRAGMA page_size", (), |row| row.get(0))?;
            let pages: usize = connection.query_row("PRAGMA page_count", (), |row| row.get(0))?;
            Ok(Some(page_size * pages))
        })
        .await
    }
}
