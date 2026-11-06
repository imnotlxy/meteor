//! Decrypting the room's events, as they arrive and as their keys do.

use super::{
    Commit, RoomChange, Timelines, lock,
    pagination::{ids_of, store_error},
};
use crate::accounts::AccountEvent;
use crate::crypto::Security;
use crate::rooms::event_log::{is_undecrypted, with_decrypted};
use futures_util::StreamExt;
use matrix_sdk_crypto::{
    DecryptionSettings, OlmMachine, RoomEventDecryptionResult, TrustRequirement,
    store::types::RoomKeyInfo, types::events::room::encrypted::EncryptedEvent,
};
use meteor_dto::{HubResult, RoomKeyDownloadData, RoomKeyDownloadStatus};
use meteor_store::{StoreError, StoredEvent};
use ruma::{OwnedEventId, OwnedRoomId, RoomId, events::AnySyncTimelineEvent, serde::Raw};
use std::collections::{BTreeMap, BTreeSet};
use tokio::sync::broadcast;

/// Only keys reaching this device count, not who it thinks sent them: what
/// speaks against a sender is for the shield to tell.
const DECRYPTION: DecryptionSettings = DecryptionSettings {
    sender_device_trust_requirement: TrustRequirement::Untrusted,
};

/// Runs for as long as the account does. What a crash left undecrypted
/// between a commit and this task goes first.
pub async fn run(timelines: Timelines) {
    let Some(mut commits) = lock(&timelines.inner.commit_receiver).take() else {
        return;
    };
    if let Some(unbounded) = lock(&timelines.inner.unbounded_receiver).take() {
        let counting = timelines.clone();
        timelines
            .inner
            .tasks
            .spawn(async move { counting.bound_thread_counts(unbounded).await });
    }
    let crypto = timelines.inner.crypto.clone();
    let mut rebuilds = crypto.rebuilds();
    let mut sync_states = timelines.inner.sync.subscribe_to_states();
    let mut recoveries = timelines.inner.sync.subscribe_to_recoveries();
    let mut keys = crypto.machine().store().room_keys_received_stream().boxed();
    let mut send_updates = timelines.inner.send.subscribe();
    let mut trust_changes = timelines.follow_trust();
    timelines.retry_with_known_keys().await;
    loop {
        tokio::select! {
            commit = commits.recv() => {
                let Some(commit) = commit else { return };
                timelines.take_commit(commit).await;
            }
            changed = rebuilds.changed() => {
                if changed.is_err() {
                    return;
                }
                keys = crypto.machine().store().room_keys_received_stream().boxed();
                // Another process had the store, and what it wrote there
                // reaches no stream of this one.
                timelines.retry_with_known_keys().await;
            }
            // Here rather than on the task that follows the changes: this way
            // an event decrypted before a change is stored before it is
            // looked at again.
            Some(affected) = trust_changes.recv() => {
                timelines.refresh_encryption_info(affected).await;
            }
            changed = sync_states.changed() => {
                if changed.is_err() {
                    return;
                }
                let state = *sync_states.borrow_and_update();
                timelines.sync_state_changed(state);
            }
            recovered = recoveries.changed() => {
                if recovered.is_err() {
                    return;
                }
                timelines.sync_recovered();
            }
            update = send_updates.recv() => match update {
                Ok(update) => timelines.take_send_update(update).await,
                Err(broadcast::error::RecvError::Lagged(_)) => {
                    timelines.send_updates_lost().await;
                }
                Err(broadcast::error::RecvError::Closed) => return,
            },
            received = keys.next() => match received {
                Some(Ok(keys)) => timelines.retry_keys(keys).await,
                // Lost track of what came, so look at everything.
                Some(Err(_)) => timelines.retry_with_known_keys().await,
                None => keys = crypto.machine().store().room_keys_received_stream().boxed(),
            },
        }
    }
}

impl Timelines {
    async fn take_commit(&self, commit: Commit) {
        let mut decrypted = BTreeSet::new();
        for (room_id, room) in &commit.rooms {
            if !room.encrypted.is_empty()
                && !self
                    .decrypt_ids(room_id, room.encrypted.clone())
                    .await
                    .is_empty()
            {
                decrypted.insert(room_id.clone());
            }
        }
        self.refresh_rooms(decrypted).await;
        if commit.account_data {
            self.account_data_changed().await;
        }
        for (room_id, room) in commit.rooms {
            self.tell_index(&room_id, &room.change);
            self.take_room_change(&room_id, room.change).await;
            self.pins_may_have_changed(&room_id);
            let typing = self
                .take_typing(&room_id, room.typing, commit.typing_epoch)
                .await;
            if let Err(error) = typing {
                eprintln!("meteor: updating who is typing failed: {}", error.message);
            }
        }
        for room_id in commit.opened {
            if let Err(error) = self.show_queued(&room_id).await {
                eprintln!("meteor: updating a timeline failed: {}", error.message);
            }
        }
        for room_id in commit.left {
            self.forget_left(&room_id);
        }
        #[cfg(test)]
        if let Some(taken) = commit.taken {
            let _ = taken.send(());
        }
    }

    fn tell_index(&self, room_id: &RoomId, change: &RoomChange) {
        let changed = change.fresh.iter().chain(&change.redacted).cloned();
        self.inner.search_inbox.note_events(room_id, changed);
        if change.gap_added {
            self.inner.search_inbox.note_gap(room_id);
        }
    }

    async fn take_room_change(&self, room_id: &RoomId, change: RoomChange) {
        let Some(core) = self.existing_core(room_id) else {
            return;
        };
        let hide_unknown = self.inner.rooms.hides_unknown_msgtypes();
        let gaps = self
            .run_on(core, move |core, tx, sink| {
                core.take_change(tx, &change, hide_unknown, sink)
            })
            .await;
        match gaps {
            Ok(gaps) => {
                if !gaps.is_empty() {
                    self.close_gaps_in_background(super::TimelineTarget::room(room_id));
                }
            }
            Err(error) => eprintln!("meteor: updating a timeline failed: {error}"),
        }
    }

    async fn account_data_changed(&self) {
        let cores: Vec<_> = lock(&self.inner.cores)
            .iter()
            .map(|(room_id, core)| (room_id.clone(), core.clone()))
            .collect();
        for (room_id, core) in cores {
            lock(&core).set_read_facts_stale();
            let changed = self
                .run_on(core, |core, tx, sink| core.refresh_all(tx, sink))
                .await;
            if let Err(error) = changed {
                eprintln!("meteor: updating a timeline failed: {error}");
            }
            self.pins_may_have_changed(&room_id);
        }
    }

    /// The room list words its previews from what decrypting gave.
    async fn refresh_rooms(&self, rooms: BTreeSet<OwnedRoomId>) {
        if rooms.is_empty() {
            return;
        }
        if let Err(error) = self.inner.rooms.refresh(rooms).await {
            eprintln!("meteor: refreshing rooms after decrypting failed: {error}");
        }
    }

    async fn retry_keys(&self, keys: Vec<RoomKeyInfo>) {
        let mut sessions: BTreeMap<OwnedRoomId, BTreeSet<String>> = BTreeMap::new();
        for key in keys {
            sessions
                .entry(key.room_id)
                .or_default()
                .insert(key.session_id);
        }
        self.retry_sessions(sessions).await;
    }

    /// Goes through the sessions events are waiting for, and retries those
    /// the crypto store holds by now.
    pub(super) async fn retry_with_known_keys(&self) {
        let waiting = self.inner.store.read(|tx| tx.undecrypted_sessions()).await;
        let waiting = match waiting {
            Ok(waiting) => waiting,
            Err(error) => {
                eprintln!("meteor: reading undecrypted events failed: {error}");
                return;
            }
        };
        let machine = self.inner.crypto.machine();
        let mut sessions: BTreeMap<OwnedRoomId, BTreeSet<String>> = BTreeMap::new();
        for (room_id, session_id) in waiting {
            if key_is_known(&machine, &room_id, &session_id).await {
                sessions.entry(room_id).or_default().insert(session_id);
            }
        }
        self.retry_sessions(sessions).await;
    }

    /// Tries the undecryptable events of the room again and says how that
    /// went with a `room_key_download` event, sent once the room left the
    /// decrypting state.
    pub async fn retry_room_decryption(&self, room_id: &RoomId) -> HubResult<()> {
        let sessions = self.undecrypted_sessions_of(room_id).await?;
        self.begin_decrypting(room_id);
        if !sessions.is_empty() {
            self.retry_sessions(BTreeMap::from([(room_id.to_owned(), sessions)]))
                .await;
        }
        self.end_decrypting(room_id);
        let remaining = self.undecrypted_sessions_of(room_id).await?;
        (self.inner.sink.emit)(AccountEvent::RoomKeyDownload(RoomKeyDownloadData {
            room_id: room_id.to_string(),
            status: if remaining.is_empty() {
                RoomKeyDownloadStatus::Complete
            } else {
                RoomKeyDownloadStatus::BackupUnavailable
            },
            error_code: None,
            details: None,
        }));
        Ok(())
    }

    async fn undecrypted_sessions_of(&self, room_id: &RoomId) -> HubResult<BTreeSet<String>> {
        let wanted = room_id.to_owned();
        self.inner
            .store
            .read(move |tx| {
                Ok(tx
                    .undecrypted_sessions()?
                    .into_iter()
                    .filter(|(room_id, _)| *room_id == wanted)
                    .map(|(_, session_id)| session_id)
                    .collect())
            })
            .await
            .map_err(store_error)
    }

    fn begin_decrypting(&self, room_id: &RoomId) {
        *lock(&self.inner.decrypting)
            .entry(room_id.to_owned())
            .or_default() += 1;
    }

    fn end_decrypting(&self, room_id: &RoomId) {
        let mut decrypting = lock(&self.inner.decrypting);
        if let Some(count) = decrypting.get_mut(room_id) {
            *count = count.saturating_sub(1);
            if *count == 0 {
                decrypting.remove(room_id);
            }
        }
    }

    async fn retry_sessions(&self, sessions: BTreeMap<OwnedRoomId, BTreeSet<String>>) {
        let mut decrypted_rooms = BTreeSet::new();
        for (room_id, session_ids) in sessions {
            let waiting_room = room_id.clone();
            let waiting = self
                .inner
                .store
                .read(move |tx| {
                    let mut events = Vec::new();
                    for session_id in &session_ids {
                        events.extend(tx.events_missing_session(&waiting_room, session_id)?);
                    }
                    Ok(events)
                })
                .await;
            let decrypted = match waiting {
                Ok(waiting) => self.decrypt(&room_id, waiting).await,
                Err(error) => {
                    eprintln!("meteor: reading undecrypted events failed: {error}");
                    continue;
                }
            };
            if decrypted.is_empty() {
                continue;
            }
            decrypted_rooms.insert(room_id.clone());
            self.show_rewritten(&room_id, decrypted).await;
        }
        self.refresh_rooms(decrypted_rooms).await;
    }

    /// Shows events that copies from elsewhere than a timeline showed to have
    /// been redacted.
    pub(crate) async fn show_redacted(&self, room_id: &RoomId, ids: Vec<OwnedEventId>) {
        self.show_rewritten(room_id, ids).await;
    }

    pub(super) async fn show_rewritten(&self, room_id: &RoomId, ids: Vec<OwnedEventId>) {
        let Some(core) = self.existing_core(room_id) else {
            return;
        };
        let shown = self
            .run_on(core, move |core, tx, sink| {
                core.take_rewritten(tx, ids, sink)
            })
            .await;
        if let Err(error) = shown {
            eprintln!("meteor: updating a timeline failed: {error}");
        }
        self.pins_may_have_changed(room_id);
    }

    async fn decrypt_ids(&self, room_id: &RoomId, ids: Vec<OwnedEventId>) -> Vec<OwnedEventId> {
        let events = self.stored_events(room_id, ids).await;
        self.decrypt(room_id, events).await
    }

    /// For a page of the index's, see [`Self::decrypt_unnoted`].
    pub(super) async fn decrypt_ids_unnoted(&self, room_id: &RoomId, ids: Vec<OwnedEventId>) {
        let events = self.stored_events(room_id, ids).await;
        self.decrypt_unnoted(room_id, events).await;
    }

    async fn stored_events(&self, room_id: &RoomId, ids: Vec<OwnedEventId>) -> Vec<StoredEvent> {
        let owned_room = room_id.to_owned();
        let events = self
            .inner
            .store
            .read(move |tx| {
                let mut events = Vec::with_capacity(ids.len());
                for id in &ids {
                    events.extend(tx.event(&owned_room, id)?);
                }
                Ok(events)
            })
            .await;
        events.unwrap_or_else(|error| {
            eprintln!("meteor: reading events to decrypt failed: {error}");
            Vec::new()
        })
    }

    /// Decrypts what a request brought, before anyone reads it.
    pub(super) async fn decrypt_page(
        &self,
        room_id: &RoomId,
        events: &[Raw<AnySyncTimelineEvent>],
    ) {
        let decrypted = self.decrypt_ids(room_id, ids_of(room_id, events)).await;
        if !decrypted.is_empty() {
            self.refresh_rooms(BTreeSet::from([room_id.to_owned()]))
                .await;
        }
    }

    /// Decrypts what it can of `events` and stores that. Returns the events
    /// that read differently now, which the index hears of too.
    pub(super) async fn decrypt(
        &self,
        room_id: &RoomId,
        events: Vec<StoredEvent>,
    ) -> Vec<OwnedEventId> {
        let decrypted = self.decrypt_unnoted(room_id, events).await;
        self.inner
            .search_inbox
            .note_events(room_id, decrypted.iter().cloned());
        decrypted
    }

    /// [`Self::decrypt`] for who takes the outcome to the index itself.
    pub(super) async fn decrypt_unnoted(
        &self,
        room_id: &RoomId,
        events: Vec<StoredEvent>,
    ) -> Vec<OwnedEventId> {
        let machine = self.inner.crypto.machine();
        let mut decrypted = Vec::new();
        for event in events.iter().filter(|event| is_undecrypted(event)) {
            #[cfg(test)]
            self.inner
                .decrypt_attempts
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            if let Some(clear) = decrypt_event(&machine, &self.inner.security, room_id, event).await
            {
                decrypted.push(clear);
            }
        }
        if decrypted.is_empty() {
            return Vec::new();
        }
        let ids = decrypted
            .iter()
            .map(|event| event.event_id.clone())
            .collect();
        let written = self
            .inner
            .store
            .write_replayable(move |tx| write_decrypted(tx, &decrypted))
            .await;
        match written {
            Ok(()) => ids,
            Err(error) => {
                eprintln!("meteor: storing decrypted events failed: {error}");
                Vec::new()
            }
        }
    }
}

fn write_decrypted(
    tx: &mut meteor_store::ReplayableTx<'_>,
    decrypted: &[StoredEvent],
) -> Result<(), StoreError> {
    for event in decrypted {
        // A redaction may have overtaken the key.
        let current = tx.event(&event.room_id, &event.event_id)?;
        if current.is_some_and(|current| !current.redacted) {
            tx.put_event(event)?;
        }
    }
    Ok(())
}

async fn decrypt_event(
    machine: &OlmMachine,
    security: &Security,
    room_id: &RoomId,
    event: &StoredEvent,
) -> Option<StoredEvent> {
    let wire = event.raw.clone().cast_unchecked::<EncryptedEvent>();
    let result = machine
        .try_decrypt_room_event(&wire, room_id, &DECRYPTION)
        .await;
    match result {
        Ok(RoomEventDecryptionResult::Decrypted(clear)) => {
            let info = serde_json::to_vec(&clear.encryption_info).ok()?;
            Some(with_decrypted(event, clear.event.cast_unchecked(), info))
        }
        Ok(RoomEventDecryptionResult::UnableToDecrypt(info)) => {
            if info.reason.is_missing_room_key() {
                security.want_room_key(room_id, &wire);
            }
            None
        }
        Err(error) => {
            eprintln!("meteor: decrypting an event failed: {error}");
            None
        }
    }
}

async fn key_is_known(machine: &OlmMachine, room_id: &RoomId, session_id: &str) -> bool {
    machine
        .store()
        .get_inbound_group_session(room_id, session_id)
        .await
        .is_ok_and(|session| session.is_some())
}
