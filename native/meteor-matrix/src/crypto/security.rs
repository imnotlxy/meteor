//! What the user sees of an account's encryption: key backup, recovery,
//! verification, resetting the identity and the warnings about other users'
//! identities. One per account, with everything that follows the machine
//! running in [`Security::run`].
//!
//! Each of these lives in a module of its own as an `impl` of this type: they
//! all reach into one another, as the recovery state depends on the backup,
//! a finished verification on both, and so on.

use super::{
    OwnVerification,
    account_data::AccountData,
    backup::BackupSide,
    driver::{CryptoDriver, CryptoError},
    identity_reset::ResetSide,
    identity_warnings::WarningsSide,
    kept_identities,
    key_downloads::KeyDownloads,
    outgoing::{OutgoingHost, OutgoingRequests},
    pause,
    recovery::{RecoverySide, RecoveryState},
    room_messages::RoomEvents,
    verification::VerificationSide,
};
use crate::accounts::AccountTasks;
use futures_util::{StreamExt, future::BoxFuture};
use matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent;
use matrix_sdk_crypto::{types::requests::RoomMessageRequest, vodozemac::Ed25519PublicKey};
use meteor_dto::{
    KeyBackupStateData, OwnDeviceVerificationStatusData, VerificationDeviceData,
    VerificationStatusResponse,
};
use meteor_net::Net;
use meteor_store::Store;
use ruma::{
    OwnedUserId, UserId,
    api::client::{keys::get_keys, message::send_message_event},
    events::AnyToDeviceEvent,
    serde::Raw,
};
use serde::Deserialize;
use std::sync::{Arc, Mutex as StdMutex, MutexGuard, PoisonError, Weak};
use tokio::sync::{Mutex, MutexGuard as ChangingSecrets, Notify, watch};

const ROOM_KEY: &str = "m.room_key";
const FORWARDED_ROOM_KEY: &str = "m.forwarded_room_key";
const SECRET_REQUEST: &str = "m.secret.request";
const BACKUP_KEY_SECRET: &str = "m.megolm_backup.v1";
const SECRET_SEND: &str = "m.secret.send";
const SECRET_PUSH: &str = "io.element.msc4385.secret.push";
pub(super) const QUEUED_BEHIND_A_CHANGE: &str = "crypto.secrets.queued";

/// What the sending side tells [`Security`] of. Its own type because the
/// sending side exists before [`Security`] does.
#[derive(Default)]
struct OwnKeysQueried {
    answered: Notify,
    /// The master key the latest answer had for the account, `None` inside
    /// for an account without an identity and outside before any answer.
    master_key: watch::Sender<Option<Option<Ed25519PublicKey>>>,
}

struct Host {
    /// [`OutgoingRequests`] hold their host, so this has to be weak.
    this: Weak<Host>,
    driver: CryptoDriver,
    net: Net,
    room_events: Arc<dyn RoomEvents>,
    own_keys_queried: Arc<OwnKeysQueried>,
    own_user: ruma::OwnedUserId,
}

impl OutgoingHost for Host {
    fn send_room_message<'a>(
        &'a self,
        request: &'a RoomMessageRequest,
        verifying: Option<&'a UserId>,
    ) -> BoxFuture<'a, Result<send_message_event::v3::Response, CryptoError>> {
        Box::pin(async move {
            let host = self.this.upgrade().ok_or(CryptoError::Closed)?;
            let outgoing = OutgoingRequests::new(self.driver.clone(), self.net.clone(), host);
            self.room_events
                .send_request(&outgoing, request, verifying)
                .await
        })
    }

    fn keys_queried(&self, response: &get_keys::v3::Response) {
        if response.master_keys.contains_key(&self.own_user)
            || response.device_keys.contains_key(&self.own_user)
        {
            let master_key = kept_identities::master_key_of(response, &self.own_user);
            self.own_keys_queried
                .master_key
                .send_replace(Some(master_key));
            self.own_keys_queried.answered.notify_one();
        }
    }
}

pub struct Security {
    pub(super) driver: CryptoDriver,
    pub(super) net: Net,
    pub(super) store: Arc<Store>,
    pub(super) outgoing: OutgoingRequests,
    pub(crate) room_events: Arc<dyn RoomEvents>,
    pub(super) tasks: AccountTasks,
    pub(super) backup: BackupSide,
    pub(super) key_downloads: KeyDownloads,
    pub(super) recovery: RecoverySide,
    pub(super) verification: VerificationSide,
    pub(super) reset: ResetSide,
    pub(super) warnings: WarningsSide,
    /// See [`Security::changing_secrets`].
    secret_changes: Mutex<()>,
    own_keys_queried: Arc<OwnKeysQueried>,
    status_changes: watch::Sender<u64>,
    decryption_chances: watch::Sender<u64>,
    /// Changes pile up here until they are taken, which may be long after:
    /// each one tells of other users, so none may replace another.
    pending_identity_changes: StdMutex<IdentitiesChanged>,
    identity_changes: watch::Sender<u64>,
    backup_key_requests: watch::Sender<u64>,
}

/// Users whose stored identity, or the trust in it, changed.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct IdentitiesChanged {
    pub user_ids: Vec<ruma::OwnedUserId>,
    pub own_identity_changed: bool,
}

impl Security {
    pub fn new(
        driver: CryptoDriver,
        net: Net,
        store: Arc<Store>,
        tasks: AccountTasks,
        room_events: Arc<dyn RoomEvents>,
    ) -> Arc<Self> {
        let own_user = driver.machine().user_id().to_owned();
        let own_keys_queried = Arc::<OwnKeysQueried>::default();
        let host = Arc::new_cyclic(|this| Host {
            this: this.clone(),
            driver: driver.clone(),
            net: net.clone(),
            room_events: room_events.clone(),
            own_keys_queried: own_keys_queried.clone(),
            own_user,
        });
        let outgoing = OutgoingRequests::new(driver.clone(), net.clone(), host);
        Arc::new(Self {
            driver,
            net,
            store,
            outgoing,
            room_events,
            tasks,
            backup: BackupSide::default(),
            key_downloads: KeyDownloads::default(),
            recovery: RecoverySide::default(),
            verification: VerificationSide::default(),
            reset: ResetSide::default(),
            warnings: WarningsSide::default(),
            secret_changes: Mutex::default(),
            own_keys_queried,
            status_changes: watch::Sender::new(0),
            decryption_chances: watch::Sender::new(0),
            pending_identity_changes: StdMutex::default(),
            identity_changes: watch::Sender::new(0),
            backup_key_requests: watch::Sender::new(0),
        })
    }

    pub fn outgoing(&self) -> &OutgoingRequests {
        &self.outgoing
    }

    pub(super) fn account_data(&self) -> AccountData {
        AccountData {
            net: self.net.clone(),
            user_id: self.driver.machine().user_id().to_owned(),
        }
    }

    /// One at a time for what replaces the account's identity or writes
    /// secret storage, from its first request to the answer to its last:
    /// resetting the identity, recovering and changing the recovery key. Each
    /// reads what the others write, and an identity only goes up once the
    /// upload of the one before it was answered, so that the server never
    /// ends up with the earlier of the two.
    pub(super) async fn changing_secrets(&self) -> ChangingSecrets<'_, ()> {
        match self.secret_changes.try_lock() {
            Ok(changing) => changing,
            Err(_) => {
                pause::at(QUEUED_BEHIND_A_CHANGE).await;
                self.secret_changes.lock().await
            }
        }
    }

    /// For what has to hold on while one of those runs without being one
    /// that the others queue behind.
    pub(super) fn secret_changes(&self) -> &Mutex<()> {
        &self.secret_changes
    }

    /// The master key the homeserver last said the account has: `None`
    /// before any key query for the own user was answered, `None` inside
    /// for an account without an identity.
    pub(super) fn own_master_key_on_server(&self) -> Option<Option<Ed25519PublicKey>> {
        *self.own_keys_queried.master_key.borrow()
    }

    pub(super) fn own_master_keys_on_server(
        &self,
    ) -> watch::Receiver<Option<Option<Ed25519PublicKey>>> {
        self.own_keys_queried.master_key.subscribe()
    }

    #[cfg(test)]
    pub(super) async fn until_own_keys_queried(&self) {
        self.own_keys_queried.answered.notified().await;
    }

    pub(super) fn status_changed(&self) {
        self.status_changes.send_modify(|changes| *changes += 1);
    }

    /// Moves on whenever the status shown to the user may have changed.
    pub fn status_changes(&self) -> watch::Receiver<u64> {
        self.status_changes.subscribe()
    }

    pub(super) fn more_events_may_decrypt(&self) {
        self.decryption_chances.send_modify(|chances| *chances += 1);
    }

    pub(super) fn decryption_chance(&self) -> u64 {
        *self.decryption_chances.borrow()
    }

    /// Moves on when events that failed to decrypt deserve another try: a room
    /// key arrived, a verification finished or a backup became available. Says
    /// nothing about asking for keys, which [`super::key_downloads`] sees to.
    pub fn decryption_chances(&self) -> watch::Receiver<u64> {
        self.decryption_chances.subscribe()
    }

    /// Moves on with every change of stored identities, for
    /// [`Self::take_identity_changes`] to tell which.
    pub fn identity_changes(&self) -> watch::Receiver<u64> {
        self.identity_changes.subscribe()
    }

    /// All users whose identity changed since the last call.
    pub fn take_identity_changes(&self) -> Option<IdentitiesChanged> {
        let taken = std::mem::take(&mut *self.pending_identity_changes());
        (!taken.user_ids.is_empty()).then_some(taken)
    }

    fn pending_identity_changes(&self) -> MutexGuard<'_, IdentitiesChanged> {
        self.pending_identity_changes
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    pub(super) fn note_identity_changes(&self, user_ids: Vec<OwnedUserId>, own_user: &UserId) {
        {
            let mut pending = self.pending_identity_changes();
            pending.own_identity_changed |= user_ids.iter().any(|user_id| user_id == own_user);
            for user_id in user_ids {
                if !pending.user_ids.contains(&user_id) {
                    pending.user_ids.push(user_id);
                }
            }
        }
        self.identity_changes.send_modify(|changes| *changes += 1);
    }

    /// The first steps of a running account, which [`Self::run`] builds on.
    /// `Err` leaves them for the next try, as with the setup around it.
    pub async fn set_up(&self) -> Result<(), super::SecurityError> {
        self.resume_backup().await?;
        self.update_recovery_state().await
    }

    /// What a round of the e2ee connection means here. Waits for what has to
    /// happen before the next round is taken in, see [`super::verification`].
    pub async fn on_to_device_events(self: &Arc<Self>, events: &[ProcessedToDeviceEvent]) {
        let mut secret_arrived = false;
        let mut room_key_arrived = false;
        for event in events {
            let (ProcessedToDeviceEvent::Decrypted { raw, .. }
            | ProcessedToDeviceEvent::PlainText(raw)) = event
            else {
                continue;
            };
            let Ok(head) = raw.deserialize_as_unchecked::<ToDeviceHead>() else {
                continue;
            };
            match head.event_type.as_str() {
                SECRET_SEND | SECRET_PUSH => secret_arrived = true,
                SECRET_REQUEST => self.note_secret_request(raw),
                ROOM_KEY | FORWARDED_ROOM_KEY => room_key_arrived = true,
                _ => self.on_verification_to_device(raw, &head).await,
            }
        }
        if secret_arrived {
            if let Err(error) = self.resume_backup_from_inbox().await {
                eprintln!("meteor: taking in a sent backup key failed: {error}");
            }
            self.recheck_recovery();
        }
        if room_key_arrived {
            self.more_events_may_decrypt();
        }
        self.wake_backup_upload();
    }

    fn note_secret_request(&self, raw: &Raw<AnyToDeviceEvent>) {
        let asks_for_backup_key = raw
            .deserialize_as_unchecked::<SecretRequestHead>()
            .is_ok_and(|head| {
                head.content.action == "request" && head.content.name == BACKUP_KEY_SECRET
            });
        if asks_for_backup_key {
            self.backup_key_requests.send_modify(|count| *count += 1);
        }
    }

    /// Returns once another device has asked this one for the backup key, now
    /// or at any time before.
    pub async fn backup_key_requested(&self) {
        let mut requests = self.backup_key_requests.subscribe();
        // The sender lives in `self`, so the wait cannot fail.
        let _ = requests.wait_for(|count| *count > 0).await;
    }

    /// Runs until the account ends.
    pub async fn run(self: Arc<Self>, sync_recoveries: watch::Receiver<u64>) {
        tokio::join!(
            self.keep_uploading(),
            self.keep_asking_for_new_events(),
            self.keep_downloading_room_keys(),
            self.keep_filling_in_rooms(),
            self.keep_recovery_state_current(),
            self.follow_recovery_state(sync_recoveries),
            self.follow_own_verification(),
            self.follow_machine(),
            self.keep_opening_held_events(),
            self.keep_kept_identities_settled(),
        );
    }

    async fn keep_recovery_state_current(&self) {
        loop {
            tokio::select! {
                () = self.recovery.recheck.notified() => {}
                () = self.own_keys_queried.answered.notified() => self.status_changed(),
            }
            if let Err(error) = self.update_recovery_state().await {
                eprintln!("meteor: updating the recovery state failed: {error}");
            }
        }
    }

    /// Sees to the backup key whenever the recovery state moves. The state
    /// starts out unknown, and the first one known is what makes the check of
    /// a session run. A state only gets here when it differs from the last:
    /// each request to the other devices reaches all of them.
    pub(super) async fn follow_recovery_state(&self, mut sync_recoveries: watch::Receiver<u64>) {
        let mut states = self.recovery.state.subscribe();
        loop {
            tokio::select! {
                changed = states.changed() => {
                    if changed.is_err() {
                        return;
                    }
                    if *states.borrow_and_update() != RecoveryState::Unknown {
                        self.run_backup_check().await;
                        self.status_changed();
                    }
                }
                recovered = sync_recoveries.changed() => {
                    if recovered.is_err() {
                        return;
                    }
                    self.key_downloads.ask_again_for_failed();
                    if self.run_backup_check_if_due().await {
                        self.status_changed();
                    }
                }
            }
        }
    }

    /// A device that signed this one trusts it from then on, and answers what
    /// it may have turned down while the verification was finishing. That
    /// takes this device trusting the identity that signed it too, which may
    /// come before the signature or after it.
    pub(super) async fn follow_own_verification(&self) {
        let mut verification = self.driver.own_verification();
        let mut trust = self.driver.own_trust();
        let mut trusted_before = *trust.borrow_and_update();
        loop {
            tokio::select! {
                changed = verification.changed() => {
                    if changed.is_err() {
                        return;
                    }
                    verification.borrow_and_update();
                    self.status_changed();
                }
                changed = trust.changed() => {
                    if changed.is_err() {
                        return;
                    }
                    let trusted = *trust.borrow_and_update();
                    if trusted_before == Some(false) && trusted == Some(true) {
                        self.run_backup_check().await;
                        self.status_changed();
                    }
                    trusted_before = trusted;
                }
            }
        }
    }

    /// What comes out of the machine as streams. A replaced machine has
    /// streams of its own, and takes verifications that were under way along.
    pub(super) async fn follow_machine(self: &Arc<Self>) {
        let mut rebuilds = self.driver.rebuilds();
        loop {
            let machine = self.driver.machine();
            let own_user = machine.user_id().to_owned();
            let mut identities = Box::pin(machine.store().user_identities_stream());
            drop(machine);
            loop {
                tokio::select! {
                    update = identities.next() => {
                        let Some(update) = update else {
                            return;
                        };
                        let user_ids: Vec<_> =
                            update.new.keys().chain(update.changed.keys()).cloned().collect();
                        if user_ids.contains(&own_user) {
                            self.driver.update_own_verification().await;
                        }
                        self.on_identities_changed(&user_ids).await;
                        self.note_identity_changes(user_ids, &own_user);
                    }
                    rebuilt = rebuilds.changed() => {
                        if rebuilt.is_err() {
                            return;
                        }
                        self.on_machine_replaced().await;
                        break;
                    }
                }
            }
        }
    }

    /// Everything the machine knew of live flows is gone, and the store still
    /// holds what the backup needs.
    async fn on_machine_replaced(self: &Arc<Self>) {
        self.cancel_flows_of_replaced_machine().await;
        if let Err(error) = self.resume_backup().await {
            eprintln!("meteor: resuming the backup failed: {error}");
        }
        self.recheck_recovery();
    }

    pub async fn own_device_status(&self) -> OwnDeviceVerificationStatusData {
        match *self.driver.own_verification().borrow() {
            OwnVerification::Unknown => OwnDeviceVerificationStatusData::Unknown,
            OwnVerification::Verified => OwnDeviceVerificationStatusData::Verified,
            OwnVerification::Unverified => OwnDeviceVerificationStatusData::Unverified,
        }
    }

    /// The status as the settings page shows it.
    pub async fn status(&self) -> VerificationStatusResponse {
        let machine = self.driver.machine();
        let devices = machine.get_user_devices(machine.user_id(), None).await;
        let devices = match devices {
            Ok(devices) => devices,
            Err(error) => {
                return VerificationStatusResponse {
                    own_device_status: OwnDeviceVerificationStatusData::Unknown,
                    recovery_state: RecoveryState::Unknown.into(),
                    key_backup_state: KeyBackupStateData::Unknown,
                    devices: Vec::new(),
                    flows: Vec::new(),
                    error: Some(error.to_string()),
                };
            }
        };
        let own_device_id = machine.device_id().to_owned();
        let devices = devices
            .devices()
            .map(|device| VerificationDeviceData {
                is_current_device: device.device_id() == own_device_id,
                device_id: device.device_id().to_string(),
                display_name: device.display_name().map(str::to_owned),
                is_verified: device.is_verified(),
                is_cross_signed: device.is_cross_signing_trusted(),
            })
            .collect();
        VerificationStatusResponse {
            own_device_status: self.own_device_status().await,
            recovery_state: self.recovery_state().into(),
            key_backup_state: self.key_backup_state().await,
            devices,
            flows: self.flows(),
            error: None,
        }
    }

    /// For the user looking at the status: another device may have created or
    /// deleted the backup without this one noticing.
    pub async fn refreshed_status(&self) -> VerificationStatusResponse {
        self.refresh_key_backup().await;
        self.status().await
    }
}

#[derive(Deserialize)]
struct SecretRequestHead {
    content: SecretRequestContent,
}

#[derive(Deserialize)]
struct SecretRequestContent {
    action: String,
    #[serde(default)]
    name: String,
}

#[derive(Deserialize)]
pub(super) struct ToDeviceHead {
    #[serde(rename = "type")]
    pub(super) event_type: String,
}
