//! Decrypting the room's events, as they arrive and as their keys do.

use super::{Commit, Inner, RoomChange, Timelines, lock, pagination::ids_of};
use crate::accounts::AccountEvent;
use crate::crypto::{FetchedRoomKeys, KeyReport, KeyRequest, KeysOnScreen, pause};
use crate::error::OpResult;
use crate::notify::Arrival;
use crate::rooms::{
    RowHold, RowRefresh,
    event_log::{is_undecrypted, with_decrypted},
};
use futures_util::{StreamExt, future::BoxFuture};
use matrix_sdk_common::deserialized_responses::UnableToDecryptReason;
use matrix_sdk_crypto::{
    DecryptionSettings, OlmMachine, RoomEventDecryptionResult, TrustRequirement,
    store::types::RoomKeyInfo, types::events::room::encrypted::EncryptedEvent,
};
use meteor_dto::RoomKeyDownloadData;
use meteor_store::{Staleness, StoreError, StoredEvent};
use ruma::{OwnedEventId, OwnedRoomId, RoomId, events::AnySyncTimelineEvent, serde::Raw};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Weak, atomic::Ordering},
};
use tokio::sync::{broadcast, oneshot};

/// Only keys reaching this device count, not who it thinks sent them: what
/// speaks against a sender is for the shield to tell.
const DECRYPTION: DecryptionSettings = DecryptionSettings {
    sender_device_trust_requirement: TrustRequirement::Untrusted,
};

/// New events of a room that wait for a key.
#[derive(Debug)]
pub(super) struct Lacking {
    ids: Vec<OwnedEventId>,
    /// Whether the events are news to tell of once the wait is over, which
    /// the history a room comes with is not.
    news: bool,
    _hold: Option<RowHold>,
}

/// By room.
pub(super) type LackingKeys = BTreeMap<OwnedRoomId, Lacking>;

struct Attempt {
    decrypted: Vec<OwnedEventId>,
    lacking_key: Vec<OwnedEventId>,
}

enum Decryption {
    Clear(Box<StoredEvent>),
    LacksKey,
    Failed,
}

/// What a backup opening asks for first.
pub(super) struct OpenTimelines(pub(super) Weak<Inner>);

impl KeysOnScreen for OpenTimelines {
    fn lacking(&self) -> BoxFuture<'_, BTreeMap<OwnedRoomId, Vec<Raw<EncryptedEvent>>>> {
        Box::pin(async move {
            match self.0.upgrade() {
                Some(inner) => Timelines { inner }.lacking_on_screen().await,
                None => BTreeMap::new(),
            }
        })
    }
}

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
    let Some(mut fetched_keys) = timelines.inner.security.take_fetched_room_keys() else {
        return;
    };
    let Some(mut caught_up) = lock(&timelines.inner.caught_up_receiver).take() else {
        return;
    };
    timelines.retry_with_known_keys().await;
    let mut asked_when_settled: Vec<oneshot::Sender<()>> = Vec::new();
    loop {
        if !asked_when_settled.is_empty()
            && timelines.inner.awaiting_catch_up.load(Ordering::SeqCst) == 0
        {
            // Whatever order the keys and their events came in, and whether
            // or not the news of a key got here yet.
            timelines.retry_with_known_keys().await;
            for asked in asked_when_settled.drain(..) {
                let _ = asked.send(());
            }
        }
        tokio::select! {
            commit = commits.recv() => {
                let Some(commit) = commit else { return };
                asked_when_settled.extend(timelines.take_commit(commit).await);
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
            fetched = fetched_keys.recv() => {
                let Some(fetched) = fetched else { return };
                timelines.take_fetched_keys(fetched).await;
            }
            lacking = caught_up.recv() => {
                let Some(lacking) = lacking else { return };
                timelines.try_after_catching_up(lacking).await;
                timelines.inner.awaiting_catch_up.fetch_sub(1, Ordering::SeqCst);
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
    async fn lacking_on_screen(&self) -> BTreeMap<OwnedRoomId, Vec<Raw<EncryptedEvent>>> {
        let cores: Vec<_> = lock(&self.inner.cores)
            .iter()
            .map(|(room_id, core)| (room_id.clone(), core.clone()))
            .collect();
        let mut on_screen = BTreeMap::new();
        for (room_id, core) in cores {
            let main_shown = lock(&self.inner.retained).is_shown(&room_id);
            let lacking = self
                .run_on(core, move |core, tx, _| {
                    core.lacking_in_views(tx, main_shown)
                })
                .await;
            match lacking {
                Ok(lacking) if !lacking.is_empty() => {
                    on_screen.insert(room_id, lacking);
                }
                Ok(_) => {}
                Err(error) => eprintln!("meteor: reading what a timeline shows failed: {error}"),
            }
        }
        on_screen
    }

    /// Returns who is to hear when all up to this commit is settled.
    async fn take_commit(&self, mut commit: Commit) -> Option<oneshot::Sender<()>> {
        pause::at("timelines.commit.taking").await;
        let mut tried = BTreeSet::new();
        let mut lacking = LackingKeys::new();
        for (room_id, room) in &mut commit.rooms {
            if room.encrypted.is_empty() {
                continue;
            }
            let ids = self.decrypt_new(room_id, room.encrypted.clone()).await;
            let hold = room.hold.take();
            tried.insert(room_id.clone());
            if !ids.is_empty() {
                let _hold = hold;
                let news = !commit.entered.contains(room_id);
                lacking.insert(room_id.clone(), Lacking { ids, news, _hold });
            }
        }
        self.refresh_rooms(tried).await;
        for (room_id, room) in &commit.rooms {
            if commit.entered.contains(room_id) {
                continue;
            }
            let change = &room.change;
            self.inner.arrivals.tell(Arrival {
                room_id: room_id.clone(),
                event_ids: change.fresh.clone(),
                waiting: lacking
                    .get(room_id)
                    .map(|lacking| lacking.ids.clone())
                    .unwrap_or_default(),
                taken_back: change
                    .redacted
                    .iter()
                    .chain(&change.taken_back)
                    .cloned()
                    .collect(),
            });
        }
        self.catch_up_for(lacking);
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
        commit.settled
    }

    /// Lets the e2ee connection fetch what the server holds before the rooms
    /// tell of anything as undecryptable: the key is usually on its way there,
    /// and a notification once sent can't take its sound back. Nothing else
    /// waits for this: what is open shows the events right away, and the room
    /// list has all but the wording of the message, which a key arriving
    /// meanwhile settles by itself.
    fn catch_up_for(&self, lacking: LackingKeys) {
        if lacking.is_empty() {
            return;
        }
        let crypto = self.inner.crypto.clone();
        let caught_up = self.inner.caught_up.clone();
        self.inner.awaiting_catch_up.fetch_add(1, Ordering::SeqCst);
        self.inner.tasks.spawn(async move {
            crypto.catch_up().settled().await;
            pause::at("timelines.keys.waited").await;
            let _ = caught_up.send(lacking);
        });
    }

    /// Whatever is still undecryptable now is told as such. Its key may yet
    /// come, which [`Self::retry_keys`] sees to.
    async fn try_after_catching_up(&self, lacking: LackingKeys) {
        let mut rooms = BTreeSet::new();
        for (room_id, Lacking { ids, news, _hold }) in lacking {
            let decrypted = self.decrypt_ids(&room_id, ids.clone()).await;
            if !decrypted.is_empty() {
                self.show_rewritten(&room_id, decrypted).await;
            }
            if news {
                self.inner.arrivals.waited(&room_id, ids);
            }
            rooms.insert(room_id);
        }
        self.refresh_rooms(rooms).await;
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

    /// The room list words its previews from what decrypting gave, which
    /// the write that stored it worked into the rows: they go out now, along
    /// with the rows that waited for the attempt and got nothing.
    async fn refresh_rooms(&self, rooms: BTreeSet<OwnedRoomId>) {
        if rooms.is_empty() {
            return;
        }
        if let Err(error) = self.inner.rooms.publish_refreshed(rooms).await {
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

    /// Fetches the keys of the room's undecryptable events from the backup
    /// and tries those events again. Says how that went with a
    /// `room_key_download` event, sent once the room left the decrypting state.
    pub async fn retry_room_decryption(&self, room_id: &RoomId) -> OpResult<()> {
        tokio::select! {
            () = self.inner.security.retry_room_keys(room_id) => {}
            () = self.inner.cancel.cancelled() => {}
        }
        Ok(())
    }

    /// Decrypts what the keys open, which the room counts as decrypting for,
    /// and tells how it went once nothing is left to do.
    async fn take_fetched_keys(&self, fetched: FetchedRoomKeys) {
        let FetchedRoomKeys {
            room_id,
            session_ids,
        } = fetched;
        if !session_ids.is_empty() {
            self.retry_sessions(BTreeMap::from([(room_id.clone(), session_ids)]))
                .await;
        }
        let security = &self.inner.security;
        let Some(outcome) = security.finish_fetched_room_keys(&room_id) else {
            return;
        };
        let told = match outcome.report {
            KeyReport::Silent => false,
            KeyReport::IfOpen => self.existing_core(&room_id).is_some(),
            KeyReport::Always => true,
        };
        if told {
            (self.inner.sink.emit)(AccountEvent::RoomKeyDownload(RoomKeyDownloadData {
                room_id: room_id.to_string(),
                status: outcome.status,
                error_code: outcome.error.as_ref().map(|error| error.code),
                details: outcome.error.map(|error| error.message),
            }));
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
        match self.read_events(room_id, ids).await {
            Ok(events) => self.decrypt(room_id, events).await,
            Err(error) => {
                eprintln!("meteor: reading events to decrypt failed: {error}");
                Vec::new()
            }
        }
    }

    /// Decrypts events that just came, and returns those lacking a key.
    async fn decrypt_new(&self, room_id: &RoomId, ids: Vec<OwnedEventId>) -> Vec<OwnedEventId> {
        let events = match self.read_events(room_id, ids).await {
            Ok(events) => events,
            Err(error) => {
                eprintln!("meteor: reading events to decrypt failed: {error}");
                return Vec::new();
            }
        };
        let attempt = self.attempt_decrypting(room_id, events).await;
        self.note_decrypted(room_id, attempt.decrypted);
        attempt.lacking_key
    }

    async fn read_events(
        &self,
        room_id: &RoomId,
        ids: Vec<OwnedEventId>,
    ) -> Result<Vec<StoredEvent>, StoreError> {
        let owned_room = room_id.to_owned();
        self.inner
            .store
            .read(move |tx| {
                let mut events = Vec::with_capacity(ids.len());
                for id in &ids {
                    events.extend(tx.event(&owned_room, id)?);
                }
                Ok(events)
            })
            .await
    }

    /// Decrypts what a request brought and asks for the keys of what that
    /// leaves. A view can have read the events in the meantime, while nothing
    /// is going to retry them once their key is here.
    pub(super) async fn decrypt_page(
        &self,
        room_id: &RoomId,
        events: &[Raw<AnySyncTimelineEvent>],
        request: KeyRequest,
    ) {
        self.decrypt_and_show(room_id, ids_of(room_id, events), request)
            .await;
    }

    /// Decrypts stored events, asks for the keys that lack, and takes what
    /// that gave to the room's timeline and row.
    pub(crate) async fn decrypt_and_show(
        &self,
        room_id: &RoomId,
        ids: Vec<OwnedEventId>,
        request: KeyRequest,
    ) {
        let stored = match self.read_events(room_id, ids).await {
            Ok(stored) => stored,
            Err(error) => {
                eprintln!("meteor: reading events to decrypt failed: {error}");
                return;
            }
        };
        let decrypted = self.decrypt(room_id, stored.clone()).await;
        self.ask_for_keys_lacking(room_id, stored, &decrypted, request);
        self.show_decrypted(room_id, decrypted).await;
    }

    /// Takes what decrypting rewrote to the room's views and row.
    async fn show_decrypted(&self, room_id: &RoomId, decrypted: Vec<OwnedEventId>) {
        if decrypted.is_empty() {
            return;
        }
        self.show_rewritten(room_id, decrypted).await;
        self.refresh_rooms(BTreeSet::from([room_id.to_owned()]))
            .await;
    }

    /// [`Self::decrypt_page`] for a page of the index's, which takes what it
    /// finds to the index itself and is no reason to look at the room list.
    pub(super) async fn decrypt_history_page(&self, room_id: &RoomId, ids: Vec<OwnedEventId>) {
        let stored = match self.read_events(room_id, ids).await {
            Ok(stored) => stored,
            Err(error) => {
                eprintln!("meteor: reading events to decrypt failed: {error}");
                return;
            }
        };
        let decrypted = self.decrypt_unnoted(room_id, stored.clone()).await;
        self.ask_for_keys_lacking(room_id, stored, &decrypted, KeyRequest::Backfill);
        if !decrypted.is_empty() {
            self.show_rewritten(room_id, decrypted).await;
        }
    }

    fn ask_for_keys_lacking(
        &self,
        room_id: &RoomId,
        events: Vec<StoredEvent>,
        decrypted: &[OwnedEventId],
        request: KeyRequest,
    ) {
        let lacking: Vec<Raw<EncryptedEvent>> = events
            .into_iter()
            .filter(|event| is_undecrypted(event) && !decrypted.contains(&event.event_id))
            .map(|event| event.raw.cast_unchecked())
            .collect();
        self.inner
            .security
            .request_room_keys(room_id, &lacking, request);
    }

    /// Decrypts what it can of `events` and stores that. Returns the events
    /// that read differently now, which everyone who follows
    /// [`Security::events_decrypted`] hears of too.
    ///
    /// [`Security::events_decrypted`]: crate::crypto::Security::events_decrypted
    pub(super) async fn decrypt(
        &self,
        room_id: &RoomId,
        events: Vec<StoredEvent>,
    ) -> Vec<OwnedEventId> {
        let decrypted = self.decrypt_unnoted(room_id, events).await;
        self.note_decrypted(room_id, decrypted.clone());
        decrypted
    }

    fn note_decrypted(&self, room_id: &RoomId, decrypted: Vec<OwnedEventId>) {
        if !decrypted.is_empty() {
            self.inner
                .security
                .note_events_decrypted(room_id, decrypted);
        }
    }

    /// [`Self::decrypt`] for who takes the outcome to the index itself.
    async fn decrypt_unnoted(
        &self,
        room_id: &RoomId,
        events: Vec<StoredEvent>,
    ) -> Vec<OwnedEventId> {
        self.attempt_decrypting(room_id, events).await.decrypted
    }

    async fn attempt_decrypting(&self, room_id: &RoomId, events: Vec<StoredEvent>) -> Attempt {
        #[cfg(test)]
        let _open = self.inner.decrypt_gate.read().await;
        let machine = self.inner.crypto.machine();
        let mut decrypted = Vec::new();
        let mut lacking_key = Vec::new();
        for event in events.iter().filter(|event| is_undecrypted(event)) {
            #[cfg(test)]
            self.inner
                .decrypt_attempts
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            match try_decrypting(&machine, room_id, event).await {
                Decryption::Clear(clear) => decrypted.push(*clear),
                Decryption::LacksKey => lacking_key.push(event.event_id.clone()),
                Decryption::Failed => {}
            }
        }
        if decrypted.is_empty() {
            return Attempt {
                decrypted: Vec::new(),
                lacking_key,
            };
        }
        let rows = self.inner.rooms.row_refresh();
        let written = self
            .inner
            .store
            .write_replayable(move |tx| write_decrypted(tx, &decrypted, &rows))
            .await;
        let decrypted = match written {
            Ok(stored) => stored,
            Err(error) => {
                eprintln!("meteor: storing decrypted events failed: {error}");
                Vec::new()
            }
        };
        Attempt {
            decrypted,
            lacking_key,
        }
    }
}

impl Timelines {
    /// Stores an event [`decrypt_explained`] opened outside the usual
    /// attempts, and takes it wherever those take what they open. A
    /// redaction that overtook the key leaves it unstored.
    pub(super) async fn keep_decrypted(
        &self,
        room_id: &RoomId,
        clear: StoredEvent,
    ) -> Result<(), StoreError> {
        let rows = self.inner.rooms.row_refresh();
        let stored = self
            .inner
            .store
            .write_replayable(move |tx| write_decrypted(tx, std::slice::from_ref(&clear), &rows))
            .await?;
        self.note_decrypted(room_id, stored.clone());
        self.show_decrypted(room_id, stored).await;
        Ok(())
    }

    /// [`Self::keep_decrypted`] for a test that plays the key arriving.
    #[cfg(test)]
    pub(crate) async fn decrypt_as(
        &self,
        room_id: &RoomId,
        clear: StoredEvent,
    ) -> Result<(), StoreError> {
        self.keep_decrypted(room_id, clear).await
    }

    /// Holds every decryption attempt but those of "View source" until the
    /// guard drops.
    #[cfg(test)]
    pub(super) async fn hold_decrypting(&self) -> tokio::sync::RwLockWriteGuard<'_, ()> {
        self.inner.decrypt_gate.write().await
    }
}

/// Stores the clear copies and returns the IDs of those it stored.
/// The rooms' rows take the clear copies in within the same write, as only
/// then is it known what the events counted for until now. An event counted
/// for what the store held of it before this write, so a second copy of one
/// is left out: it would find the first in the store.
pub(crate) fn write_decrypted(
    tx: &mut meteor_store::ReplayableTx<'_>,
    decrypted: &[StoredEvent],
    rows: &RowRefresh,
) -> Result<Vec<OwnedEventId>, StoreError> {
    let mut stored = Vec::with_capacity(decrypted.len());
    let mut counted = Vec::with_capacity(decrypted.len());
    let mut seen = BTreeSet::new();
    for event in decrypted {
        if !seen.insert((&event.room_id, &event.event_id)) {
            continue;
        }
        // A redaction may have overtaken the key.
        let current = tx.event(&event.room_id, &event.event_id)?;
        if let Some(current) = current.filter(|current| !current.redacted) {
            tx.put_event(event)?;
            stored.push(event.event_id.clone());
            counted.push(current);
        }
    }
    let rooms: BTreeSet<OwnedRoomId> = counted.iter().map(|event| event.room_id.clone()).collect();
    if let Err(error) = tx.all_or_nothing(|tx| rows.run_decrypted(tx, counted)) {
        // What was decrypted matters more than how the list shows it: the
        // rows say they are behind, and the next to work them out starts over.
        eprintln!("meteor: updating rooms after decrypting failed: {error}");
        for room_id in &rooms {
            tx.mark_room_stale(room_id, Staleness::Row)?;
        }
    }
    Ok(stored)
}

pub(crate) async fn decrypt_event(
    machine: &OlmMachine,
    room_id: &RoomId,
    event: &StoredEvent,
) -> Option<StoredEvent> {
    match try_decrypting(machine, room_id, event).await {
        Decryption::Clear(clear) => Some(*clear),
        Decryption::LacksKey | Decryption::Failed => None,
    }
}

async fn try_decrypting(machine: &OlmMachine, room_id: &RoomId, event: &StoredEvent) -> Decryption {
    match decrypt_explained(machine, room_id, event).await {
        Ok(clear) => Decryption::Clear(Box::new(clear)),
        Err(Some(reason)) if reason.is_missing_room_key() => Decryption::LacksKey,
        Err(_) => Decryption::Failed,
    }
}

/// The clear event, or why there is none; `None` when the machine failed
/// rather than the event.
pub(super) async fn decrypt_explained(
    machine: &OlmMachine,
    room_id: &RoomId,
    event: &StoredEvent,
) -> Result<StoredEvent, Option<UnableToDecryptReason>> {
    let wire = event.raw.clone().cast_unchecked::<EncryptedEvent>();
    let result = machine
        .try_decrypt_room_event(&wire, room_id, &DECRYPTION)
        .await;
    match result {
        Ok(RoomEventDecryptionResult::Decrypted(clear)) => {
            let Ok(info) = serde_json::to_vec(&clear.encryption_info) else {
                return Err(None);
            };
            Ok(with_decrypted(event, clear.event.cast_unchecked(), info))
        }
        Ok(RoomEventDecryptionResult::UnableToDecrypt(info)) => Err(Some(info.reason)),
        Err(error) => {
            eprintln!("meteor: decrypting an event failed: {error}");
            Err(None)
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
