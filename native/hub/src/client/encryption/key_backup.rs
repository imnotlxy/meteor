//! Whether this device can use the account's key backup, and how a verified
//! device without the backup key gets it from its other devices.
//!
//! The SDK asks the other devices for the backup key only at the moment a
//! verification finishes. A backup created after that, or a request nobody
//! answered, leaves a verified device without the key for good: it sees the
//! recovery state turn incomplete and nothing asks again. So every change of
//! that state, and the first one after a session starts, asks again while the
//! device is verified and the server holds a backup this device cannot open.
//! A check that fails stays due until sync recovers or the user refreshes,
//! since the recovery state may never change again.
//!
//! A device that creates a backup also pushes its key to the verified devices
//! (MSC4385), which the SDK takes in on its own. Asking stays necessary for
//! devices that do not push and for devices that were offline or unverified
//! then. Both may deliver the key, which the SDK ignores the second time.

use std::path::{Path, PathBuf};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

use futures_util::StreamExt;
use matrix_sdk::{
    Client, SqliteCryptoStore,
    encryption::{backups::BackupState, recovery::RecoveryState},
    ruma::{
        TransactionId, api::client::backup::get_latest_backup_info,
        events::secret::request::SecretName,
    },
};
use matrix_sdk_crypto::{
    CryptoStoreError, GossipRequest, SecretInfo,
    store::{CryptoStore, types::Changes},
};
use tokio::sync::Mutex;

use super::{verification::emit_verification_status, verification_sync::send_wake_up};
use crate::client::session::{
    layout::AccountDir,
    registry::{self, SessionLocal},
    sync::subscribe_to_sync_recoveries,
    tasks::SessionTasks,
};
use crate::client::timeline::spawn_active_timeline_decryption_retry;
use crate::dto::KeyBackupStateData;

/// Whether the last check failed and has to run again. Locked for the length
/// of a check, so that two checks cannot both find no request queued.
static CHECK_DUE: SessionLocal<Mutex<bool>> = SessionLocal::new(|| Mutex::new(false));
/// The SDK keeps its last answer when a later question fails, which may be
/// long out of date by then.
static EXISTENCE_UNCONFIRMED: SessionLocal<AtomicBool> =
    SessionLocal::new(|| AtomicBool::new(false));

/// Reads the backup's existence from the SDK's cache, which
/// [`refresh_key_backup`] keeps current, so that reporting the status costs no
/// request.
pub(super) async fn key_backup_state(client: &Client) -> KeyBackupStateData {
    let backups = client.encryption().backups();
    if backups.are_enabled().await {
        return KeyBackupStateData::Active;
    }
    if EXISTENCE_UNCONFIRMED.current().load(Ordering::Relaxed) {
        return KeyBackupStateData::Unknown;
    }
    match backups.exists_on_server().await {
        Ok(true) => KeyBackupStateData::MissingKey,
        Ok(false) => KeyBackupStateData::NotSetUp,
        Err(_) => KeyBackupStateData::Unknown,
    }
}

/// Another device may create or delete the backup at any time, and nothing
/// tells this one but the recovery state.
async fn refresh_backup_existence(client: &Client) -> matrix_sdk::Result<bool> {
    let existence = client.encryption().backups().fetch_exists_on_server().await;
    EXISTENCE_UNCONFIRMED
        .current()
        .store(existence.is_err(), Ordering::Relaxed);
    existence
}

/// The own device always trusts itself locally, so only a cross-signature
/// tells whether the other devices will share secrets with it.
async fn is_verified(client: &Client) -> matrix_sdk::Result<bool> {
    let device = client.encryption().get_own_device().await?;
    Ok(device.is_some_and(|device| device.is_verified_with_cross_signing()))
}

/// The SDK keeps its `OlmMachine` private and has no call that asks again, so
/// this writes the request to the store itself: the client's machine sends
/// the unsent requests it finds there. Returns whether it added one.
async fn queue_backup_key_request(
    client: &Client,
    crypto_store_dir: &Path,
) -> Result<bool, CryptoStoreError> {
    let Some(user_id) = client.user_id() else {
        return Ok(false);
    };
    let store = SqliteCryptoStore::open(crypto_store_dir, None)
        .await
        .map_err(CryptoStoreError::backend)?;
    let info = SecretInfo::SecretRequest(SecretName::RecoveryKey);
    let unsent = store
        .get_unsent_secret_requests()
        .await
        .map_err(CryptoStoreError::backend)?;
    if unsent.iter().any(|request| request.info == info) {
        return Ok(false);
    }
    let request = GossipRequest {
        request_recipient: user_id.to_owned(),
        request_id: TransactionId::new(),
        info,
        sent_out: false,
    };
    store
        .save_changes(Changes {
            key_requests: vec![request],
            ..Default::default()
        })
        .await
        .map_err(CryptoStoreError::backend)?;
    Ok(true)
}

async fn ask_other_devices_for_backup_key(
    client: &Client,
    crypto_store_dir: &Path,
) -> Result<(), CryptoStoreError> {
    if queue_backup_key_request(client, crypto_store_dir).await? {
        // Only saves waiting for the encryption sync's long-poll to end.
        if let Err(error) = send_wake_up(client).await {
            eprintln!("meteor: waking the encryption sync for the backup key failed: {error}");
        }
    }
    Ok(())
}

async fn check_backup_key(
    client: &Client,
    crypto_store_dir: Option<&Path>,
) -> matrix_sdk::Result<()> {
    let exists = refresh_backup_existence(client).await?;
    if let Some(crypto_store_dir) = crypto_store_dir
        && exists
        && !client.encryption().backups().are_enabled().await
        && is_verified(client).await?
    {
        ask_other_devices_for_backup_key(client, crypto_store_dir).await?;
    }
    Ok(())
}

fn crypto_store_dir() -> Option<PathBuf> {
    registry::running().account_dir().map(AccountDir::store)
}

fn failed<T>(outcome: matrix_sdk::Result<T>) -> bool {
    match outcome {
        Ok(_) => false,
        Err(error) => {
            eprintln!("meteor: checking the key backup failed: {error}");
            true
        }
    }
}

async fn run_check(client: &Client) {
    let due = CHECK_DUE.current();
    let mut due = due.lock().await;
    *due = failed(check_backup_key(client, crypto_store_dir().as_deref()).await);
}

/// The recovery state the listener has finished its check for, so tests can
/// wait for that check to end.
#[cfg(test)]
pub(super) static CHECKED_RECOVERY_STATE: once_cell::sync::Lazy<
    tokio::sync::watch::Sender<Option<RecoveryState>>,
> = once_cell::sync::Lazy::new(|| tokio::sync::watch::Sender::new(None));

/// Returns whether a check was due.
async fn run_check_if_due(client: &Client) -> bool {
    let due = CHECK_DUE.current();
    let mut due = due.lock().await;
    let was_due = *due;
    if was_due {
        *due = failed(check_backup_key(client, crypto_store_dir().as_deref()).await);
    }
    was_due
}

/// For the user looking at the status: another device may have created or
/// deleted the backup without this one noticing. Asks the other devices only
/// if an earlier attempt failed, since each request reaches all of them.
pub(super) async fn refresh_key_backup(client: &Client) {
    let due = CHECK_DUE.current();
    let mut due = due.lock().await;
    *due = if *due {
        failed(check_backup_key(client, crypto_store_dir().as_deref()).await)
    } else {
        failed(refresh_backup_existence(client).await)
    };
}

/// The one automatic trigger for fetching room keys: a backup this device can
/// open for the first time holds keys it may lack. Follows the states one by
/// one, since by the time the listener gets to one the backup may have changed
/// again. The SDK has no call for the version it enabled, so this asks for the
/// server's, which it has just matched the key against.
#[derive(Default)]
pub(super) struct BackupKeyDownloads {
    version_fetched_from: Option<String>,
}

impl BackupKeyDownloads {
    pub(super) async fn follow<E>(&mut self, client: &Client, state: Result<BackupState, E>) {
        match state {
            Ok(BackupState::Enabled) => {}
            // The SDK also passes through these for a key it already has.
            Ok(BackupState::Enabling | BackupState::Resuming | BackupState::Downloading) => return,
            Ok(BackupState::Unknown | BackupState::Creating | BackupState::Disabling) => {
                self.version_fetched_from = None;
                return;
            }
            // Missed states may have hidden any change.
            Err(_) => {
                self.version_fetched_from = None;
                if !client.encryption().backups().are_enabled().await {
                    return;
                }
            }
        }
        let version = client
            .send(get_latest_backup_info::v3::Request::new())
            .await
            .map(|backup| backup.version)
            .ok();
        if version.is_none() || version != self.version_fetched_from {
            self.version_fetched_from = version;
            spawn_active_timeline_decryption_retry();
        }
    }
}

pub(in crate::client) fn spawn_key_backup_listener(client: Arc<Client>, tasks: &SessionTasks) {
    tasks.spawn(async move {
        let mut recovery_states = client.encryption().recovery().state_stream();
        let mut backup_states = client.encryption().backups().state_stream();
        let mut verification_states = client.encryption().verification_state();
        let mut sync_recoveries = subscribe_to_sync_recoveries();
        let mut key_downloads = BackupKeyDownloads::default();

        // The recovery state is set last in the SDK's encryption setup.
        // `wait_for_e2ee_initialization_tasks` is no way to wait for it here:
        // it blocks only its first caller, so everyone else who relies on it
        // would go on before the setup ended.
        let mut recovery_state = loop {
            match recovery_states.next().await {
                None => return,
                Some(RecoveryState::Unknown) => {}
                Some(state) => break state,
            }
        };
        run_check(&client).await;
        emit_verification_status().await;

        loop {
            tokio::select! {
                state = recovery_states.next() => {
                    let Some(state) = state else {
                        return;
                    };
                    // The SDK also reports the state after every key query,
                    // and each request goes to all of the user's devices.
                    if state != recovery_state {
                        recovery_state = state;
                        run_check(&client).await;
                        #[cfg(test)]
                        CHECKED_RECOVERY_STATE.send_replace(Some(state));
                        emit_verification_status().await;
                    }
                }
                recovered = sync_recoveries.changed() => {
                    if recovered.is_err() {
                        return;
                    }
                    if run_check_if_due(&client).await {
                        emit_verification_status().await;
                    }
                }
                state = backup_states.next() => {
                    let Some(state) = state else {
                        return;
                    };
                    key_downloads.follow(&client, state).await;
                    emit_verification_status().await;
                }
                state = verification_states.next() => {
                    if state.is_none() {
                        return;
                    }
                    emit_verification_status().await;
                }
            }
        }
    });
}

/// Runs a check that cannot reach the crypto store.
#[cfg(test)]
pub(super) async fn fail_check_for_tests(client: &Client) {
    let due = CHECK_DUE.current();
    let mut due = due.lock().await;
    *due = failed(check_backup_key(client, Some(Path::new("/dev/null/store"))).await);
}

/// Keeps the listener in its next check, so that what happens meanwhile piles
/// up for it.
#[cfg(test)]
pub(super) async fn hold_checks_for_tests() -> tokio::sync::OwnedMutexGuard<bool> {
    CHECK_DUE.current().lock_owned().await
}

#[cfg(test)]
pub(super) async fn check_is_due_for_tests() -> bool {
    *CHECK_DUE.current().lock().await
}

#[cfg(test)]
pub(super) async fn unsent_backup_key_requests_for_tests() -> usize {
    let Some(crypto_store_dir) = crypto_store_dir() else {
        return 0;
    };
    let Ok(store) = SqliteCryptoStore::open(&crypto_store_dir, None).await else {
        panic!("the crypto store did not open");
    };
    match store.get_unsent_secret_requests().await {
        Ok(requests) => requests.len(),
        Err(error) => panic!("reading the unsent requests failed: {error}"),
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::AtomicU8;

    use serde_json::json;

    use super::*;
    use crate::client::testing::homeserver::{ROOM_ID, Route, routed_client};

    const BACKUP_VERSION: &str = "/room_keys/version";
    const NO_BACKUP: u8 = 0;
    const REFUSED: u8 = 1;
    const BACKUP: u8 = 2;

    fn current_backup() -> Route {
        Route::ok(json!({
            "algorithm": "m.megolm_backup.v1.curve25519-aes-sha2",
            "auth_data": { "public_key": "abc" },
            "count": 0,
            "etag": "1",
            "version": "1",
        }))
    }

    fn answering(status: &'static str, errcode: &str) -> Route {
        Route {
            status,
            body: json!({ "errcode": errcode, "error": "No answer" }).to_string(),
            delay: std::time::Duration::ZERO,
        }
    }

    #[tokio::test]
    async fn a_backup_on_the_server_without_a_local_key_is_a_missing_key() {
        let (client, _) = routed_client(ROOM_ID, |line| {
            line.contains(BACKUP_VERSION).then(current_backup)
        })
        .await;

        assert_eq!(
            key_backup_state(&client).await,
            KeyBackupStateData::MissingKey
        );
    }

    #[tokio::test]
    async fn no_backup_on_the_server_is_not_set_up() {
        let (client, _) = routed_client(ROOM_ID, |line| {
            line.contains(BACKUP_VERSION)
                .then(|| answering("404 Not Found", "M_NOT_FOUND"))
        })
        .await;

        assert_eq!(
            key_backup_state(&client).await,
            KeyBackupStateData::NotSetUp
        );
    }

    #[tokio::test]
    async fn a_failed_check_never_claims_there_is_no_backup() {
        let (client, _) = routed_client(ROOM_ID, |line| {
            line.contains(BACKUP_VERSION)
                .then(|| answering("403 Forbidden", "M_FORBIDDEN"))
        })
        .await;

        assert_eq!(key_backup_state(&client).await, KeyBackupStateData::Unknown);
    }

    #[tokio::test]
    async fn a_failed_refresh_does_not_trust_the_last_answer() {
        let answer = Arc::new(AtomicU8::new(NO_BACKUP));
        let routed = answer.clone();
        let (client, _) = routed_client(ROOM_ID, move |line| {
            line.contains(BACKUP_VERSION)
                .then(|| match routed.load(Ordering::Relaxed) {
                    NO_BACKUP => answering("404 Not Found", "M_NOT_FOUND"),
                    REFUSED => answering("403 Forbidden", "M_FORBIDDEN"),
                    _ => current_backup(),
                })
        })
        .await;
        refresh_key_backup(&client).await;
        assert_eq!(
            key_backup_state(&client).await,
            KeyBackupStateData::NotSetUp
        );

        answer.store(REFUSED, Ordering::Relaxed);
        refresh_key_backup(&client).await;
        assert_eq!(key_backup_state(&client).await, KeyBackupStateData::Unknown);
        assert!(check_is_due_for_tests().await);

        answer.store(BACKUP, Ordering::Relaxed);
        refresh_key_backup(&client).await;
        assert_eq!(
            key_backup_state(&client).await,
            KeyBackupStateData::MissingKey
        );
        assert!(!check_is_due_for_tests().await);
    }

    #[tokio::test]
    async fn reporting_the_state_twice_asks_the_server_once() {
        let (client, requests) = routed_client(ROOM_ID, |line| {
            line.contains(BACKUP_VERSION).then(current_backup)
        })
        .await;

        key_backup_state(&client).await;
        key_backup_state(&client).await;

        let asked = requests
            .beyond_sync()
            .iter()
            .filter(|line| line.contains(BACKUP_VERSION))
            .count();
        assert_eq!(asked, 1);
    }
}
