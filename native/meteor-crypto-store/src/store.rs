//! `CryptoStore` over the file `matrix-sdk-sqlite` wrote: keys are the plain
//! bytes of what they name, as a BLOB, and values MessagePack with named
//! fields, or JSON where the SDK chose that.

use crate::{
    clock::{Clock, SystemClock},
    connections::{Commit, Connections},
    error::{Result, StoreError},
    fence::{Fence, LOCK_KEY},
    hold::{HOLD_KEY, HoldSpan, LeaseHold},
    migrations, pause,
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
    DeviceId, OwnedDeviceId, OwnedRoomId, RoomId, TransactionId, UserId,
    events::secret::request::SecretName,
};
use rusqlite::{Connection, OptionalExtension, Row, Transaction, params};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::{
    collections::HashMap,
    fmt, fs,
    ops::Deref,
    path::Path,
    sync::{
        Arc, Mutex as StdMutex, MutexGuard, PoisonError, RwLock,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio::{
    sync::{Mutex, OwnedRwLockReadGuard, OwnedRwLockWriteGuard, RwLock as TurnLock},
    task,
};
use zeroize::Zeroizing;

/// The file in a store's folder.
pub const DATABASE_NAME: &str = "matrix-sdk-crypto.sqlite3";
/// The holder name of a store opened alone, which takes no lease.
const ALONE: &str = "alone";

const ACCOUNT_KEY: &str = "account";
const IDENTITY_KEY: &str = "identity";
const NEXT_BATCH_KEY: &str = "next_batch_token";
const RECOVERY_KEY: &str = "recovery_key_v1";
const BACKUP_VERSION_KEY: &str = "backup_version_v1";
const DEHYDRATED_PICKLE_KEY: &str = "dehydrated_device_pickle_key";

/// Has to name `backed_up = FALSE` the way [`ROOM_KEYS_TO_BACK_UP_INDEX`]
/// does, which is what lets SQLite read that index instead of every room key.
pub(crate) const ROOM_KEYS_TO_BACK_UP: &str =
    "SELECT room_id, data FROM inbound_group_session WHERE backed_up = FALSE";

/// The room keys that are yet to be backed up, which are none most of the
/// time and are found by reading every room key without it.
pub(crate) const ROOM_KEYS_TO_BACK_UP_INDEX: &str = "inbound_group_session_not_backed_up_idx";

const INDEX_ROOM_KEYS_TO_BACK_UP: &str = "
    CREATE INDEX \"inbound_group_session_not_backed_up_idx\"
        ON \"inbound_group_session\" (\"backed_up\")
        WHERE \"backed_up\" = FALSE;
";

fn room_keys_to_back_up_are_indexed(connection: &Connection) -> Result<bool> {
    Ok(connection
        .prepare_cached(
            "SELECT EXISTS (
                 SELECT 1 FROM sqlite_master
                 WHERE type = 'index' AND name = ?1 AND tbl_name = 'inbound_group_session'
             )",
        )?
        .query_row([ROOM_KEYS_TO_BACK_UP_INDEX], |row| row.get(0))?)
}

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
/// touch their pickles. It tells of the backup whose version the store holds
/// and of no other, so whatever names another version sets it for no session,
/// and it is gone from all of them once the store holds another version.
/// A session saved without a version may be a copy read under a backup
/// replaced since, so that save sets it for no session the file already has.
fn inbound_session(value: &[u8], backed_up: bool) -> Result<InboundGroupSession> {
    let mut pickle: PickledInboundGroupSession = decode(value)?;
    pickle.backed_up = backed_up;
    InboundGroupSession::from_pickle(pickle).map_err(|_| StoreError::Unpickle)
}

/// The key of a room key's row when its session ID is already the key of
/// another room's row. The SDK's table has one row per session ID, but the
/// room of a room key is not part of what its session key signs, so whoever
/// got the key can send it on for another room. Each room keeps its own copy,
/// as stores keyed by room and session ID do, and the plain key stays with
/// the room that came first, where the SDK looks for it.
///
/// The key sorts right below the session ID and above every lower one, as no
/// UTF-8 text has the byte 0xFF, so whoever pages through the rows by session
/// ID, as the SDK does, is past all rows of a session once past its ID.
/// Session IDs are base64, so their last byte is never 0.
fn row_beside(session_id: &str, room_id: &str) -> Vec<u8> {
    let mut key = session_id.as_bytes().to_vec();
    if let Some(last) = key.last_mut() {
        *last = last.saturating_sub(1);
    }
    key.push(u8::MAX);
    key.extend_from_slice(room_id.as_bytes());
    key
}

/// The room a pickled room key names, read without the rest of it.
#[derive(Deserialize)]
struct PickledRoom {
    room_id: OwnedRoomId,
}

/// Whether a row's room is the one its room key names. The SDK's store kept
/// the room of a session ID's first row when another room's key came for it,
/// so such a row holds a key of one room filed under another: it is no room's
/// key, and is neither read nor counted nor backed up.
fn is_filed_under_its_room(room_id: &[u8], data: &[u8]) -> Result<bool> {
    let pickled: PickledRoom = decode(data)?;
    Ok(pickled.room_id.as_bytes() == room_id)
}

fn inbound_session_of(row: &Row<'_>) -> Result<InboundGroupSession> {
    inbound_session(&row.get::<_, Vec<u8>>(0)?, row.get(1)?)
}

fn key_and_session_of(row: &Row<'_>) -> Result<(Vec<u8>, InboundGroupSession)> {
    let session = inbound_session(&row.get::<_, Vec<u8>>(1)?, row.get(2)?)?;
    Ok((row.get(0)?, session))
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

/// A store that never held a version has no backup that `version` could have
/// been replaced by.
fn uses_another_backup(connection: &Connection, version: &str) -> Result<bool> {
    let used: Option<String> = decoded_kv(connection, BACKUP_VERSION_KEY)?;
    Ok(used.is_some_and(|used| used != version))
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
        let used: Option<String> = decoded_kv(transaction, BACKUP_VERSION_KEY)?;
        if used.as_ref() != Some(version) {
            transaction.execute("UPDATE inbound_group_session SET backed_up = FALSE", ())?;
        }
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
         SET data = ?3,
             backed_up = CASE WHEN ?7 THEN ?4 ELSE backed_up AND ?4 END,
             sender_key = ?5,
             sender_data_type = ?6
         WHERE inbound_group_session.room_id = excluded.room_id",
    )?;
    let from_backup = prepared.from_backup.is_some();
    let from_replaced_backup = match &prepared.from_backup {
        Some(version) => uses_another_backup(transaction, version)?,
        None => false,
    };
    for (room_id, session_id, pickle, sender_key) in &prepared.inbound_sessions {
        let data = encode(pickle)?;
        let backed_up = pickle.backed_up && !from_replaced_backup;
        let sender_data_type = pickle.sender_data.to_type() as u8;
        let mut set_row = |key: &[u8]| {
            set_inbound.execute(params![
                key,
                room_id.as_bytes(),
                data,
                backed_up,
                sender_key.as_bytes(),
                sender_data_type,
                from_backup,
            ])
        };
        if set_row(session_id.as_bytes())? == 0 {
            set_row(&row_beside(session_id, room_id))?;
        }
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
    /// The backup version the inbound sessions were taken from, which is
    /// compared with the one in use only where they are written.
    from_backup: Option<String>,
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
            from_backup: None,
        }
    }
}

tokio::task_local! {
    /// The [`Stash::sync`] of the hold whose sync the current task takes in.
    static TAKING_IN: u64;
}

/// What a [`HeldSave`] keeps from the file until its commit: the Olm sessions
/// its sync saved, the save with the token, and the account as last saved.
struct Stash {
    sync: u64,
    /// By ID, the last copy saved. Copies share the ratchet, which is pickled
    /// at the commit, so it reaches the file as it is by then.
    sessions: HashMap<String, Session>,
    /// The room keys of what is held, by room and session ID, for reads: the
    /// machine tells of them as soon as it saved them.
    room_keys: HashMap<(OwnedRoomId, String), InboundGroupSession>,
    changes: Vec<(Changes, Prepared)>,
    account: Option<matrix_sdk_crypto::olm::PickledAccount>,
    /// A write of the sync failed, so the machine took in more than the file
    /// would get.
    failed: bool,
}

impl Stash {
    fn new(sync: u64) -> Self {
        Self {
            sync,
            sessions: HashMap::new(),
            room_keys: HashMap::new(),
            changes: Vec::new(),
            account: None,
            failed: false,
        }
    }

    fn is_empty(&self) -> bool {
        self.sessions.is_empty() && self.changes.is_empty() && self.account.is_none()
    }

    fn is_of_current_task(&self) -> bool {
        TAKING_IN
            .try_with(|sync| *sync == self.sync)
            .unwrap_or(false)
    }

    fn hold_sessions(&mut self, sessions: impl IntoIterator<Item = Session>) {
        for session in sessions {
            self.sessions
                .insert(session.session_id().to_owned(), session);
        }
    }

    /// Takes what `changes` has for the stash, and says whether it keeps the
    /// rest as well.
    ///
    /// A session the sync saved only reaches the file with the rest of the
    /// sync, whoever saves it next, such as sending with it: written alone,
    /// another task's save would have it there ahead of the token.
    fn take(&mut self, changes: &mut Changes) -> bool {
        if !self.is_of_current_task() {
            let (held, rest) = std::mem::take(&mut changes.sessions)
                .into_iter()
                .partition(|session: &Session| self.sessions.contains_key(session.session_id()));
            changes.sessions = rest;
            self.hold_sessions(held);
            return false;
        }
        self.hold_sessions(std::mem::take(&mut changes.sessions));
        let carries_token = changes.next_batch_token.is_some();
        if carries_token {
            for room_key in &changes.inbound_group_sessions {
                let key = (
                    room_key.room_id().to_owned(),
                    room_key.session_id().to_owned(),
                );
                self.room_keys.insert(key, room_key.clone());
            }
        }
        carries_token
    }

    /// What the commit writes. The rest stays for reads until the commit is
    /// over.
    fn take_for_commit(&mut self) -> Pickled {
        Pickled {
            sessions: Vec::new(),
            changes: std::mem::take(&mut self.changes),
            account: self.account.take(),
        }
    }
}

/// What a [`Stash`] writes, with its sessions pickled.
struct Pickled {
    sessions: Vec<(String, String, matrix_sdk_crypto::olm::PickledSession)>,
    changes: Vec<(Changes, Prepared)>,
    account: Option<matrix_sdk_crypto::olm::PickledAccount>,
}

impl Pickled {
    async fn with_sessions(mut self, sessions: Vec<Session>) -> Self {
        for session in sessions {
            let session_id = session.session_id().to_owned();
            let sender_key = session.sender_key().to_base64();
            self.sessions
                .push((session_id, sender_key, session.pickle().await));
        }
        self
    }

    fn save(self, transaction: &Transaction<'_>) -> Result<()> {
        if let Some(account) = &self.account {
            set_kv(transaction, ACCOUNT_KEY, &encode(account)?)?;
        }
        let sessions = Prepared {
            private_identity: None,
            sessions: self.sessions,
            inbound_sessions: Vec::new(),
            outbound_sessions: Vec::new(),
            from_backup: None,
        };
        save_olm_and_rest(transaction, Changes::default(), sessions)?;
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
    /// Written by the [`HeldSave`] that is out, read by what has to wait for
    /// it, see [`OlmStore::between_syncs`].
    held_saves: Arc<TurnLock<()>>,
    syncs: AtomicU64,
}

/// The saves of one sync, held until they reach the file together, see
/// [`OlmStore::hold_sync_saves`].
#[must_use = "a save that is held and never committed is lost"]
pub struct HeldSave {
    store: OlmStore,
    sync: u64,
    committed: bool,
    /// Let go of once [`Drop`] told the fence of a hold that may not have
    /// reached the file.
    _turn: OwnedRwLockWriteGuard<()>,
}

impl fmt::Debug for HeldSave {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("HeldSave").finish_non_exhaustive()
    }
}

impl HeldSave {
    /// Runs `taking_in`, the machine taking in the sync, and holds what it
    /// saves. Only the saves of this task count: the machine spawns nothing
    /// while it takes in a sync, while everything else that saves meanwhile,
    /// such as sending, runs on tasks of its own and has to reach the file as
    /// it always does.
    pub async fn scope<F: Future>(&self, taking_in: F) -> F::Output {
        TAKING_IN.scope(self.sync, taking_in).await
    }

    /// Saves what was held in one transaction: all of it reaches the file or
    /// nothing does.
    pub async fn commit(self) -> Result<()> {
        self.commit_along(Vec::new()).await
    }

    /// [`Self::commit`] along with what `edit` makes of the custom value
    /// under `key`. `edit` is given the value as that transaction finds it,
    /// and `None` stands for no value on either side.
    pub async fn commit_with(
        self,
        key: &str,
        edit: impl FnOnce(Option<Vec<u8>>) -> Result<Option<Vec<u8>>> + Send + 'static,
    ) -> Result<()> {
        self.commit_along(vec![(key.to_owned(), Box::new(edit))])
            .await
    }

    /// [`Self::commit_with`] for several custom values, edited in the order
    /// given.
    pub async fn commit_with_each(self, edits: Vec<(String, CustomEdit)>) -> Result<()> {
        self.commit_along(edits).await
    }

    /// A commit that fails, or is dropped before its write is known to be
    /// done, may leave the machine ahead of the store, as a commit the lease
    /// refused does, so the turn counts as lost, see [`Drop`].
    async fn commit_along(mut self, along: Vec<(String, CustomEdit)>) -> Result<()> {
        let saving = self.store.0.saving.lock().await;
        let (behind, failed, sessions, to_commit) = {
            let mut stash = self.store.stash();
            let stash = stash.get_or_insert_with(|| Stash::new(self.sync));
            let sessions: Vec<Session> = stash.sessions.values().cloned().collect();
            (
                !stash.is_empty() || stash.failed,
                stash.failed,
                sessions,
                stash.take_for_commit(),
            )
        };
        let saved = match failed {
            true => Err(StoreError::SyncSaveFailed),
            false if !behind && along.is_empty() => Ok(()),
            false => {
                let pickled = to_commit.with_sessions(sessions).await;
                self.store
                    .write(move |transaction| {
                        pickled.save(transaction)?;
                        along
                            .into_iter()
                            .try_for_each(|(key, edit)| edit_kv(transaction, &key, edit))
                    })
                    .await
            }
        };
        *self.store.stash() = None;
        drop(saving);
        self.committed = saved.is_ok();
        saved
    }
}

/// What [`HeldSave::commit_with_each`] makes of one custom value, given it as
/// the transaction finds it.
pub type CustomEdit = Box<dyn FnOnce(Option<Vec<u8>>) -> Result<Option<Vec<u8>>> + Send>;

fn edit_kv(transaction: &Transaction<'_>, key: &str, edit: CustomEdit) -> Result<()> {
    let stored = kv(transaction, key)?;
    let edited = edit(stored.clone())?;
    if edited == stored {
        return Ok(());
    }
    match edited {
        Some(value) => set_kv(transaction, key, &value)?,
        None => {
            transaction.execute("DELETE FROM kv WHERE key = ?1", [key])?;
        }
    }
    Ok(())
}

impl Drop for HeldSave {
    fn drop(&mut self) {
        *self.store.stash() = None;
        if !self.committed {
            self.store.0.fence.save_abandoned();
        }
    }
}

/// No [`HeldSave`] is out for as long as this lives, see
/// [`OlmStore::between_syncs`].
#[must_use]
pub struct BetweenSyncs(#[allow(dead_code)] OwnedRwLockReadGuard<()>);

impl fmt::Debug for BetweenSyncs {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("BetweenSyncs").finish()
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

    /// [`Self::open`] for a store that no other process opens, so that it
    /// writes without a lease: tests of what it keeps, and tools.
    pub async fn open_alone(dir: impl AsRef<Path>) -> Result<Self> {
        Self::open_fenced(dir, Fence::alone(ALONE), Arc::new(SystemClock)).await
    }

    /// [`Self::open`] for a test of what the clocks do to leases and holds.
    pub async fn open_with_clock(
        dir: impl AsRef<Path>,
        holder: &str,
        clock: Arc<dyn Clock>,
    ) -> Result<Self> {
        Self::open_fenced(dir, Fence::new(holder), clock).await
    }

    async fn open_fenced(
        dir: impl AsRef<Path>,
        fence: Fence,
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
            fence: Arc::new(fence),
            clock,
            static_account: RwLock::default(),
            saving: Mutex::default(),
            stash: StdMutex::default(),
            held_saves: Arc::default(),
            syncs: AtomicU64::default(),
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

    /// What this open store wrote so far.
    #[cfg(any(test, feature = "test-scope"))]
    pub fn write_cost(&self) -> crate::WriteCost {
        self.0.connections.write_cost()
    }

    pub(crate) fn clock(&self) -> &dyn Clock {
        &*self.0.clock
    }

    fn stash(&self) -> MutexGuard<'_, Option<Stash>> {
        self.0.stash.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Holds what the machine saves while it takes in a sync, until
    /// [`HeldSave::commit`] writes all of it in one transaction, maybe along
    /// with something of the caller's: what the sync brought reaches the file
    /// with its to-device token or not at all. Of the saves on the task that
    /// runs [`HeldSave::scope`], it holds
    ///
    /// - every Olm session, which the machine saves on its own the moment it
    ///   decrypted the pre-key message of a new one, and goes on with from
    ///   its cache. Written alone, a failed write would lose the message and a
    ///   crash would leave a session ratcheted past a message the server sends
    ///   again, which can then never be decrypted.
    /// - the account, which no longer has the one-time key of a new session.
    /// - the save that carries the token.
    ///
    /// The rest is written as it comes, before the token or after it, as the
    /// machine and those it tells of its saves read it back within the same
    /// sync: a verification step it takes in after the save with the token
    /// checks the trust it just saved. None of it is in the save with the
    /// token as well, which would write it over again. A write of it that
    /// fails has the commit fail as well. Saves of other tasks are written as
    /// they come, apart from what is held already, see [`Stash::take`].
    /// Reads see the sessions and the room keys that are held, as the machine
    /// tells of a room key as soon as it saved it. One hold is out at a time,
    /// the next waits for it, and so does [`Self::between_syncs`].
    pub async fn hold_sync_saves(&self) -> HeldSave {
        let turn = self.0.held_saves.clone().write_owned().await;
        let sync = self.0.syncs.fetch_add(1, Ordering::Relaxed);
        *self.stash() = Some(Stash::new(sync));
        HeldSave {
            store: self.clone(),
            sync,
            committed: false,
            _turn: turn,
        }
    }

    /// Waits for the [`HeldSave`] that is out, if any, to be committed or
    /// dropped, and keeps the next one from starting until the returned value
    /// is gone. A hold that did not reach the file has told the fence so by
    /// then. This is for what must not see a machine that took in a sync
    /// which may never reach the file: the Olm sessions of that sync move on
    /// with it, so what they encrypt in the meantime would be encrypted again
    /// with the same keys after a reload, and new one-time keys would be
    /// gone with their private halves.
    pub async fn between_syncs(&self) -> BetweenSyncs {
        BetweenSyncs(self.0.held_saves.clone().read_owned().await)
    }

    /// [`Self::between_syncs`] if no [`HeldSave`] is out right now.
    pub fn now_between_syncs(&self) -> Option<BetweenSyncs> {
        self.0
            .held_saves
            .clone()
            .try_read_owned()
            .ok()
            .map(BetweenSyncs)
    }

    fn held_sessions_of(&self, sender_key: &str) -> Vec<Session> {
        self.stash().as_ref().map_or_else(Vec::new, |stash| {
            stash
                .sessions
                .values()
                .filter(|session| session.sender_key().to_base64() == sender_key)
                .cloned()
                .collect()
        })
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
        let written = self.write_now(work).await;
        if written.is_err()
            && let Some(stash) = self.stash().as_mut()
            && stash.is_of_current_task()
        {
            stash.failed = true;
        }
        written
    }

    async fn write_now<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Transaction<'_>) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let fence = self.0.fence.clone();
        pause::before_write().await;
        self.0
            .connections
            .write(Commit::Synced, move |transaction| {
                let changes_before = transaction.total_changes();
                let value = work(transaction)?;
                let changed = transaction.total_changes() != changes_before;
                if changed {
                    fence.check_commit(transaction)?;
                }
                Ok(value)
            })
            .await
    }

    /// `from_backup` is the version of the backup the room keys of `changes`
    /// were taken from, if they come from one.
    async fn save(&self, mut changes: Changes, from_backup: Option<String>) -> Result<()> {
        let _saving = self.0.saving.lock().await;
        let held_whole = self
            .stash()
            .as_mut()
            .is_some_and(|stash| stash.take(&mut changes));
        let mut prepared = Prepared::of(&mut changes).await;
        prepared.from_backup = from_backup;
        let (changes, prepared) = match self.stash().as_mut() {
            Some(stash) if held_whole => {
                stash.changes.push((changes, prepared));
                return Ok(());
            }
            _ => (changes, prepared),
        };
        self.write(move |transaction| save_olm_and_rest(transaction, changes, prepared))
            .await
    }

    pub(crate) async fn write_unfenced<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Transaction<'_>) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        self.0.connections.write(Commit::Synced, work).await
    }

    /// For a transaction that changes nothing but the row of a lease, see
    /// [`CryptoStore::try_take_leased_lock`] for why it needs no sync.
    pub(crate) async fn write_lease<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Transaction<'_>) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        self.0.connections.write(Commit::Unsynced, work).await
    }

    /// Makes the index that [`CryptoStore::inbound_group_sessions_for_backup`]
    /// finds its room keys by, unless the file has it. Without it that reads
    /// every room key, and works all the same.
    ///
    /// It is not a step of opening the store, for three reasons. The version
    /// in the file is the SDK's to count, see [`crate::migrations`]. Making
    /// it reads every room key in one transaction, which on a large store
    /// takes longer than a lease lasts, and opening waits for nothing like
    /// that. And a step of opening runs in whatever process opens the file,
    /// while this is for the one that has the lease and backs room keys up:
    /// the fence is asked as for any other write, so without the lease it is
    /// [`StoreError::LeaseNotTaken`], and [`StoreError::LeaseLost`] after it.
    ///
    /// Going by whether the index is there also brings it back after a step
    /// of the SDK that makes the table anew, which drops it.
    pub async fn index_room_keys_to_back_up(&self) -> Result<()> {
        if self.read(room_keys_to_back_up_are_indexed).await? {
            return Ok(());
        }
        let fence = self.0.fence.clone();
        self.0
            .connections
            .write(Commit::Synced, move |transaction| {
                if room_keys_to_back_up_are_indexed(transaction)? {
                    return Ok(());
                }
                // Asked here and not by `write`, which only asks for what
                // changed rows, and before the work rather than after it:
                // nobody takes the lease while this transaction is open.
                fence.check_commit(transaction)?;
                Ok(transaction.execute_batch(INDEX_ROOM_KEYS_TO_BACK_UP)?)
            })
            .await
    }

    /// The custom values of `keys`, in their order.
    pub async fn custom_values(&self, keys: Vec<String>) -> Result<Vec<Option<Vec<u8>>>> {
        self.read(move |connection| keys.iter().map(|key| kv(connection, key)).collect())
            .await
    }

    /// Writes all of `values` as custom values, or none of them.
    pub async fn set_custom_values(&self, values: Vec<(String, Vec<u8>)>) -> Result<()> {
        self.write(move |transaction| {
            values
                .iter()
                .try_for_each(|(key, value)| set_kv(transaction, key, value))
        })
        .await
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
            // An account saved after the sync's took that one in, so the
            // sync's commit is the earliest it may reach the file.
            Some(stash) if stash.is_of_current_task() || stash.account.is_some() => {
                stash.account = Some(pickle);
                return Ok(());
            }
            _ => pickle,
        };
        self.write(move |transaction| set_kv(transaction, ACCOUNT_KEY, &encode(&pickle)?))
            .await
    }

    async fn save_changes(&self, changes: Changes) -> Result<()> {
        self.save(changes, None).await
    }

    async fn save_inbound_group_sessions(
        &self,
        sessions: Vec<InboundGroupSession>,
        backed_up_to_version: Option<&str>,
    ) -> Result<()> {
        let changes = Changes {
            inbound_group_sessions: sessions,
            ..Changes::default()
        };
        self.save(changes, backed_up_to_version.map(str::to_owned))
            .await
    }

    async fn get_sessions(&self, sender_key: &str) -> Result<Option<Vec<Session>>> {
        let device_keys = self.get_own_device().await?.as_device_keys().clone();
        let held = self.held_sessions_of(sender_key);
        let sender_key = owned_bytes(sender_key);
        let mut sessions = self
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
        sessions.retain(|stored| {
            !held
                .iter()
                .any(|session| session.session_id() == stored.session_id())
        });
        sessions.extend(held);
        Ok((!sessions.is_empty()).then_some(sessions))
    }

    async fn get_inbound_group_session(
        &self,
        room_id: &RoomId,
        session_id: &str,
    ) -> Result<Option<InboundGroupSession>> {
        let held = self.stash().as_ref().and_then(|stash| {
            stash
                .room_keys
                .get(&(room_id.to_owned(), session_id.to_owned()))
                .cloned()
        });
        if held.is_some() {
            return Ok(held);
        }
        let beside = row_beside(session_id, room_id.as_str());
        let session_id = session_id.to_owned();
        let room_id = room_id.to_owned();
        self.read(move |connection| {
            let found: Option<(Vec<u8>, bool)> = connection
                .prepare_cached(
                    "SELECT data, backed_up FROM inbound_group_session
                     WHERE session_id IN (?1, ?2) AND room_id = ?3",
                )?
                .query_row(
                    params![session_id.as_bytes(), beside, room_id.as_bytes()],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .optional()?;
            let Some((data, backed_up)) = found else {
                return Ok(None);
            };
            let stored = inbound_session(&data, backed_up)?;
            Ok((stored.room_id() == room_id).then_some(stored))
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
        let room_id = room_id.to_owned();
        self.read(move |connection| {
            let mut sessions = collect(
                connection,
                "SELECT data, backed_up FROM inbound_group_session WHERE room_id = ?1",
                [room_id.as_bytes()],
                inbound_session_of,
            )?;
            sessions.retain(|session| session.room_id() == room_id);
            Ok(sessions)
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
            let sender_key = sender_key.to_base64();
            let sender_data_type = sender_data_type as u8;
            let mut rows = collect(
                connection,
                "SELECT session_id, data, backed_up FROM inbound_group_session
                 WHERE sender_key = ?1 AND sender_data_type = ?2 AND session_id > ?3
                 ORDER BY session_id
                 LIMIT ?4",
                params![
                    sender_key.as_bytes(),
                    sender_data_type,
                    after_session_id.as_bytes(),
                    limit
                ],
                key_and_session_of,
            )?;
            // The next batch starts after the session ID of the last row, so
            // the rows of that session that sort between them come now.
            if let Some((last_key, last)) = rows.last()
                && last_key.as_slice() != last.session_id().as_bytes()
            {
                let rest = collect(
                    connection,
                    "SELECT session_id, data, backed_up FROM inbound_group_session
                     WHERE sender_key = ?1 AND sender_data_type = ?2
                       AND session_id > ?3 AND session_id <= ?4
                     ORDER BY session_id",
                    params![
                        sender_key.as_bytes(),
                        sender_data_type,
                        last_key,
                        last.session_id().as_bytes(),
                    ],
                    key_and_session_of,
                )?;
                rows.extend(rest);
            }
            Ok(rows.into_iter().map(|(_, session)| session).collect())
        })
        .await
    }

    async fn inbound_group_session_counts(
        &self,
        _backup_version: Option<&str>,
    ) -> Result<RoomKeyCounts> {
        self.read(|connection| {
            let mut counts = RoomKeyCounts {
                total: 0,
                backed_up: 0,
            };
            let mut statement = connection
                .prepare_cached("SELECT room_id, data, backed_up FROM inbound_group_session")?;
            let mut rows = statement.query(())?;
            while let Some(row) = rows.next()? {
                let (room_id, data): (Vec<u8>, Vec<u8>) = (row.get(0)?, row.get(1)?);
                if is_filed_under_its_room(&room_id, &data)? {
                    counts.total += 1;
                    counts.backed_up += usize::from(row.get::<_, bool>(2)?);
                }
            }
            Ok(counts)
        })
        .await
    }

    async fn inbound_group_sessions_for_backup(
        &self,
        _backup_version: &str,
        limit: usize,
    ) -> Result<Vec<InboundGroupSession>> {
        self.read(move |connection| {
            let mut statement = connection.prepare_cached(ROOM_KEYS_TO_BACK_UP)?;
            let mut rows = statement.query(())?;
            let mut sessions = Vec::new();
            while sessions.len() < limit
                && let Some(row) = rows.next()?
            {
                let (room_id, data): (Vec<u8>, Vec<u8>) = (row.get(0)?, row.get(1)?);
                if is_filed_under_its_room(&room_id, &data)? {
                    sessions.push(inbound_session(&data, false)?);
                }
            }
            Ok(sessions)
        })
        .await
    }

    async fn mark_inbound_group_sessions_as_backed_up(
        &self,
        backup_version: &str,
        session_ids: &[(&RoomId, &str)],
    ) -> Result<()> {
        let backup_version = backup_version.to_owned();
        let rows: Vec<(String, Vec<u8>, String)> = session_ids
            .iter()
            .map(|(room_id, session_id)| {
                (
                    (*session_id).to_owned(),
                    row_beside(session_id, room_id.as_str()),
                    room_id.to_string(),
                )
            })
            .collect();
        self.write(move |transaction| {
            if uses_another_backup(transaction, &backup_version)? {
                return Ok(());
            }
            let mut mark = transaction.prepare_cached(
                "UPDATE inbound_group_session SET backed_up = TRUE
                 WHERE session_id IN (?1, ?2) AND room_id = ?3",
            )?;
            for (session_id, beside, room_id) in &rows {
                mark.execute(params![session_id.as_bytes(), beside, room_id.as_bytes()])?;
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
    ///
    /// A lease is over at its expiration, not a millisecond after: a holder
    /// gives its lease up by taking it for no time, and nobody is to wait for
    /// the clock to move on after that.
    ///
    /// The time it counts from, and asks whether another's lease or hold is
    /// over at, is the time its transaction got the write lock. So a lease
    /// that was taken lasts its whole time from when it was written, however
    /// long the write waited for its turn, and the times of two leases are in
    /// the order of their commits wherever the clock did not go back.
    ///
    /// # Why this commit is not synced
    ///
    /// A holder renews its lease several times a second, and a sync of the
    /// log per renewal is most of what the store cost in writing. So this
    /// transaction, which changes the row of a lease and nothing else,
    /// commits with `synchronous = NORMAL`, and so does giving a lease up.
    /// Everything else stays `FULL`.
    ///
    /// What SQLite says of that in WAL mode
    /// (<https://sqlite.org/pragma.html#pragma_synchronous>): "WAL mode is
    /// always consistent with synchronous=NORMAL, but WAL mode does lose
    /// durability. A transaction committed in WAL mode with
    /// synchronous=NORMAL might roll back following a power loss or system
    /// crash. Transactions are durable across application crashes regardless
    /// of the synchronous setting or journal mode." And: "With
    /// synchronous=FULL in WAL mode, an additional sync operation of the WAL
    /// file happens after each transaction commit." The level is the
    /// connection's and is set between transactions, which SQLite refuses
    /// within one; each commit syncs or not by the level it is made at.
    ///
    /// So only a power cut or a crash of the system takes such a commit back,
    /// and then:
    ///
    /// - No process lives through it. The turn a [`Fence`] remembers, the
    ///   machine and every guard are gone with their process, and whatever
    ///   starts afterwards takes the lease anew and loads its machine under
    ///   it. Nothing in memory can disagree with a lease the file forgot.
    ///   A process that is killed or suspended loses no commit at all.
    /// - No write of anything else is lost with it. The sync of a `FULL`
    ///   commit is of the whole log, so it carries every commit before it,
    ///   and the log is read back up to its first frame that is not as
    ///   written. What is lost is therefore the newest commits only, all of
    ///   them leases, and none that anything was written under: that write
    ///   came later and synced. A generation the file forgot was never
    ///   written under, so handing it out again names no other turn.
    /// - The row left behind is one the lease had at some moment: free, or
    ///   someone's until a time at most a lease away from when it was
    ///   written. Others wait that long at most, as they do for a holder that
    ///   was killed, and its own holder by name does not wait at all.
    ///
    /// A hold is no lease in this sense: it outlasts its holder for
    /// minutes, and a hold whose end was lost would keep the others out for
    /// that long. Keeping and ending one stay synced.
    async fn try_take_leased_lock(
        &self,
        lease_duration_ms: u32,
        key: &str,
        holder: &str,
    ) -> Result<Option<CrossProcessLockGeneration>> {
        let key = key.to_owned();
        let holder = holder.to_owned();
        let clock = self.0.clock.clone();
        self.write_lease(move |transaction| {
            // Read with the write lock held: this may have waited for it
            // longer than a lease lasts, and a lease counted from before
            // the wait could be over by the time it is written.
            let now = clock.wall();
            let expiration = now + u64::from(lease_duration_ms);
            let hold_until = HoldSpan::at(&*clock);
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
                     WHERE (holder = excluded.holder OR expiration <= ?4)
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
