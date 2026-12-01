//! The sticky events of rooms as the store keeps them, decrypted where they
//! were encrypted, and sending them.
//!
//! Sync stores every sticky event and nothing else decides here: which event
//! counts for a key is worked out on every read, so it doesn't depend on the
//! order they came in, and an entry that expires leaves the one it outranked.

use super::requests::Queried;
use crate::crypto::{CryptoDriver, KeyRequest, Security};
use crate::ops::KeyedLocks;
use crate::send::MachineMessages;
use matrix_sdk_crypto::{
    DecryptionSettings, OlmMachine, RoomEventDecryptionResult, TrustRequirement,
    types::events::room::encrypted::EncryptedEvent,
};
use meteor_net::{Net, NetError};
use meteor_rules::raw::event_type;
use meteor_store::{StickyEventRow, Store, StoreError};
use meteor_sync::sticky::{
    Arrival, EphemeralKey, STICKY_DURATION_PARAMETER, StickyEvent, ephemeral_map, next_expiry,
    sticky_key_of,
};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, TransactionId,
    api::client::{message::send_message_event, room::get_room_event},
    events::{AnyMessageLikeEventContent, AnySyncTimelineEvent},
    serde::Raw,
};
use serde_json::value::RawValue;
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};
use tokio::sync::{broadcast, mpsc};

const DECRYPTION: DecryptionSettings = DecryptionSettings {
    sender_device_trust_requirement: TrustRequirement::Untrusted,
};

const ENCRYPTED: &str = "m.room.encrypted";

/// Two events of a key sent in the same millisecond would be ordered by
/// their IDs, not by which came last: see [`StickyEvent::outranks`].
const SAME_KEY_GAP: Duration = Duration::from_millis(1);

#[derive(Debug, thiserror::Error)]
pub enum StickyError {
    /// The server took the event but didn't make it sticky, as Synapse does
    /// with a parameter name it doesn't know.
    #[error("the server sent {0} but did not make it sticky")]
    NotHonoured(OwnedEventId),
    #[error("a sticky event needs a duration")]
    NoDuration,
    #[error(transparent)]
    Crypto(#[from] crate::crypto::CryptoError),
    #[error(transparent)]
    Net(#[from] NetError),
    #[error(transparent)]
    Store(#[from] StoreError),
}

/// One entry of a room's ephemeral map.
#[derive(Clone, Debug)]
pub struct StickyEntry {
    pub event: StickyEvent,
    /// Decrypted, for an event that came encrypted.
    pub raw: Raw<AnySyncTimelineEvent>,
    /// The event as it came, for one that came encrypted: its Megolm session
    /// tells which device sent it.
    pub encrypted: Option<Raw<AnySyncTimelineEvent>>,
}

/// A room's ephemeral map at one moment.
#[derive(Clone, Debug, Default)]
pub struct StickyMap {
    pub entries: BTreeMap<EphemeralKey, StickyEntry>,
    /// When the map may read differently without anything new arriving.
    pub next_expiry: Option<MilliSecondsSinceUnixEpoch>,
    /// Encrypted sticky events whose key is missing yet, any of which may
    /// change the map once it comes.
    pub undecrypted: usize,
    /// Who sent those.
    pub undecrypted_senders: BTreeSet<OwnedUserId>,
}

/// The rooms' sticky events of an account.
pub struct StickyEvents {
    net: Net,
    store: Arc<Store>,
    crypto: CryptoDriver,
    security: Arc<Security>,
    machine: Arc<MachineMessages>,
    changes: broadcast::Sender<OwnedRoomId>,
    synced: mpsc::UnboundedSender<BTreeSet<OwnedRoomId>>,
    synced_rooms: Mutex<Option<mpsc::UnboundedReceiver<BTreeSet<OwnedRoomId>>>>,
    sending: KeyedLocks<SendKey>,
}

type SendKey = (OwnedRoomId, String, Option<String>);

impl StickyEvents {
    pub(crate) fn new(
        net: Net,
        store: Arc<Store>,
        crypto: CryptoDriver,
        security: Arc<Security>,
        machine: Arc<MachineMessages>,
    ) -> Self {
        let (synced, synced_rooms) = mpsc::unbounded_channel();
        Self {
            net,
            store,
            crypto,
            security,
            machine,
            changes: broadcast::channel(64).0,
            synced,
            synced_rooms: Mutex::new(Some(synced_rooms)),
            sending: KeyedLocks::default(),
        }
    }

    /// Tells of every room whose map may read differently, other than by
    /// expiry, which [`StickyMap::next_expiry`] tells of. A lagging receiver
    /// has to read all maps it follows again.
    pub fn changes(&self) -> broadcast::Receiver<OwnedRoomId> {
        self.changes.subscribe()
    }

    /// Rooms a committed sync response brought sticky events to.
    pub(crate) fn synced(&self, rooms: BTreeSet<OwnedRoomId>) {
        if !rooms.is_empty() {
            // Nobody listening means the account is going away.
            let _ = self.synced.send(rooms);
        }
    }

    /// Decrypts what comes in and what a new key opens, for as long as the
    /// account runs.
    pub(crate) async fn run(self: Arc<Self>) {
        let taken = self
            .synced_rooms
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        let Some(mut synced) = taken else {
            return;
        };
        let mut chances = self.security.decryption_chances();
        self.decrypt_waiting(&BTreeSet::new()).await;
        loop {
            tokio::select! {
                rooms = synced.recv() => {
                    let Some(mut rooms) = rooms else {
                        return;
                    };
                    while let Ok(more) = synced.try_recv() {
                        rooms.extend(more);
                    }
                    let decrypted = self.decrypt_waiting(&rooms).await;
                    self.tell(rooms.into_iter().chain(decrypted));
                }
                changed = chances.changed() => {
                    if changed.is_err() {
                        return;
                    }
                    let decrypted = self.decrypt_waiting(&BTreeSet::new()).await;
                    self.tell(decrypted);
                }
            }
        }
    }

    fn tell(&self, rooms: impl IntoIterator<Item = OwnedRoomId>) {
        for room_id in rooms.into_iter().collect::<BTreeSet<_>>() {
            let _ = self.changes.send(room_id);
        }
    }

    /// Tries all encrypted sticky events again and returns the rooms of
    /// those it decrypted. Keys missing for events of `fresh` rooms are
    /// worth asking for again, those of the others only once.
    async fn decrypt_waiting(&self, fresh: &BTreeSet<OwnedRoomId>) -> BTreeSet<OwnedRoomId> {
        let now = MilliSecondsSinceUnixEpoch::now();
        let waiting = self
            .store
            .read(move |tx| tx.undecrypted_sticky_events(now))
            .await;
        let waiting = match waiting {
            Ok(waiting) => waiting,
            Err(error) => {
                eprintln!("meteor: reading undecrypted sticky events failed: {error}");
                return BTreeSet::new();
            }
        };
        let machine = self.crypto.machine();
        let mut decrypted = Vec::new();
        let mut lacking: BTreeMap<OwnedRoomId, Vec<Raw<EncryptedEvent>>> = BTreeMap::new();
        for row in waiting {
            match decrypt(&machine, &row).await {
                Decryption::Clear(clear) => decrypted.push((row, clear)),
                Decryption::LacksKey => lacking
                    .entry(row.room_id.clone())
                    .or_default()
                    .push(row.raw.cast_unchecked()),
                Decryption::Failed => {}
            }
        }
        for (room_id, events) in lacking {
            let request = match fresh.contains(&room_id) {
                true => KeyRequest::NewEvent,
                false => KeyRequest::History,
            };
            self.security.request_room_keys(&room_id, &events, request);
        }
        let rooms = decrypted
            .iter()
            .map(|(row, _)| row.room_id.clone())
            .collect();
        let stored = self
            .store
            .write_replayable(move |tx| {
                for (row, clear) in &decrypted {
                    tx.put_clear_sticky_event(
                        &row.room_id,
                        &row.event_id,
                        &clear.event_type,
                        clear.sticky_key.as_deref(),
                        &clear.raw,
                    )?;
                }
                Ok(())
            })
            .await;
        match stored {
            Ok(()) => rooms,
            Err(error) => {
                eprintln!("meteor: storing decrypted sticky events failed: {error}");
                BTreeSet::new()
            }
        }
    }

    /// The room's ephemeral map at `now`.
    pub async fn map(
        &self,
        room_id: &RoomId,
        now: MilliSecondsSinceUnixEpoch,
    ) -> Result<StickyMap, StoreError> {
        let room = room_id.to_owned();
        let rows = self
            .store
            .read(move |tx| tx.sticky_events(&room, now))
            .await?;
        Ok(map_of(rows, now))
    }

    /// Sends an event that stays sticky for `duration`, and makes sure it
    /// does: a server that takes the event without making it sticky gets
    /// [`StickyError::NotHonoured`], with the event sent all the same.
    ///
    /// Events of the same key go out one after the other, and never two in
    /// the same millisecond. The newest counts only if its duration doesn't
    /// end before that of the one it is to replace.
    pub async fn send(
        &self,
        room_id: &RoomId,
        event_type: &str,
        content: Raw<AnyMessageLikeEventContent>,
        duration: Duration,
    ) -> Result<OwnedEventId, StickyError> {
        let duration_ms = u64::try_from(duration.as_millis()).unwrap_or(u64::MAX);
        if duration_ms == 0 {
            return Err(StickyError::NoDuration);
        }
        let key: SendKey = (
            room_id.to_owned(),
            event_type.to_owned(),
            sticky_key_of(content.json()),
        );
        let turn = self.sending.of(&key);
        let _turn = turn.lock().await;
        let txn_id = TransactionId::new();
        let sent = self
            .machine
            .send_through(
                self.security.outgoing(),
                room_id,
                event_type,
                content,
                |event_type, content| {
                    Queried::<_, send_message_event::v3::Response>::new(
                        send_message_event::v3::Request::new_raw(
                            room_id.to_owned(),
                            txn_id,
                            event_type,
                            content,
                        ),
                        vec![(STICKY_DURATION_PARAMETER, duration_ms)],
                    )
                },
            )
            .await;
        tokio::time::sleep(SAME_KEY_GAP).await;
        let event_id = sent?.event_id;
        self.confirm_sticky(room_id, event_id).await
    }

    /// Sends an event that isn't sticky, encrypted in an encrypted room, as
    /// what would be sticky goes out where the server doesn't make events so.
    pub async fn send_plain(
        &self,
        room_id: &RoomId,
        event_type: &str,
        content: Raw<AnyMessageLikeEventContent>,
    ) -> Result<OwnedEventId, StickyError> {
        let txn_id = TransactionId::new();
        let sent = self
            .machine
            .send_through(
                self.security.outgoing(),
                room_id,
                event_type,
                content,
                |event_type, content| {
                    send_message_event::v3::Request::new_raw(
                        room_id.to_owned(),
                        txn_id,
                        event_type,
                        content,
                    )
                },
            )
            .await?;
        Ok(sent.event_id)
    }

    async fn confirm_sticky(
        &self,
        room_id: &RoomId,
        event_id: OwnedEventId,
    ) -> Result<OwnedEventId, StickyError> {
        let request = get_room_event::v3::Request::new(room_id.to_owned(), event_id.clone());
        let event = self.net.send(request).await?.event;
        let now = MilliSecondsSinceUnixEpoch::now();
        match StickyEvent::parse(&event.cast_unchecked(), now, Arrival::Elsewhere) {
            Some(_) => Ok(event_id),
            None => Err(StickyError::NotHonoured(event_id)),
        }
    }
}

pub(crate) fn map_of(rows: Vec<StickyEventRow>, now: MilliSecondsSinceUnixEpoch) -> StickyMap {
    let undecrypted_rows = rows
        .iter()
        .filter(|row| row.event_type == ENCRYPTED && row.clear.is_none());
    let undecrypted = undecrypted_rows.clone().count();
    let undecrypted_senders = undecrypted_rows.map(|row| row.sender.clone()).collect();
    let entries: Vec<StickyEntry> = rows.into_iter().map(entry_of).collect();
    let events: Vec<&StickyEvent> = entries.iter().map(|entry| &entry.event).collect();
    let winners: BTreeSet<OwnedEventId> = ephemeral_map(events.iter().copied(), now)
        .into_values()
        .map(|event| event.event_id.clone())
        .collect();
    let next_expiry = next_expiry(events, now);
    let entries = entries
        .into_iter()
        .filter(|entry| winners.contains(&entry.event.event_id))
        .filter_map(|entry| Some((entry.event.key()?, entry)))
        .collect();
    StickyMap {
        entries,
        next_expiry,
        undecrypted,
        undecrypted_senders,
    }
}

fn entry_of(row: StickyEventRow) -> StickyEntry {
    let (raw, encrypted) = match row.clear {
        Some(clear) => (clear, Some(row.raw)),
        None => (row.raw, None),
    };
    StickyEntry {
        event: StickyEvent {
            event_id: row.event_id,
            sender: row.sender,
            event_type: row.event_type,
            sticky_key: row.sticky_key,
            origin_server_ts: row.origin_server_ts,
            duration_ms: row.duration_ms,
            expires_at: row.expires_at,
        },
        raw,
        encrypted,
    }
}

struct Clear {
    event_type: String,
    sticky_key: Option<String>,
    raw: Raw<AnySyncTimelineEvent>,
}

enum Decryption {
    Clear(Clear),
    LacksKey,
    Failed,
}

/// Decrypts what `machine` can of the encrypted sticky events in `store`,
/// for a process that runs no session of the account. Whether any lacked
/// their key.
pub(crate) async fn decrypt_sticky_with(
    store: &Store,
    machine: &OlmMachine,
) -> Result<bool, StoreError> {
    let now = MilliSecondsSinceUnixEpoch::now();
    let waiting = store
        .read(move |tx| tx.undecrypted_sticky_events(now))
        .await?;
    let mut decrypted = Vec::new();
    let mut lacking = false;
    for row in waiting {
        match decrypt(machine, &row).await {
            Decryption::Clear(clear) => decrypted.push((row, clear)),
            Decryption::LacksKey => lacking = true,
            Decryption::Failed => {}
        }
    }
    store
        .write_replayable(move |tx| {
            for (row, clear) in &decrypted {
                tx.put_clear_sticky_event(
                    &row.room_id,
                    &row.event_id,
                    &clear.event_type,
                    clear.sticky_key.as_deref(),
                    &clear.raw,
                )?;
            }
            Ok(())
        })
        .await?;
    Ok(lacking)
}

async fn decrypt(machine: &OlmMachine, row: &StickyEventRow) -> Decryption {
    let wire = row.raw.clone().cast_unchecked::<EncryptedEvent>();
    let result = machine
        .try_decrypt_room_event(&wire, &row.room_id, &DECRYPTION)
        .await;
    match result {
        Ok(RoomEventDecryptionResult::Decrypted(clear)) => {
            let event_type = event_type(&clear.event);
            let content = clear
                .event
                .get_field::<Box<RawValue>>("content")
                .ok()
                .flatten();
            let (Some(event_type), Some(content)) = (event_type, content) else {
                return Decryption::Failed;
            };
            Decryption::Clear(Clear {
                event_type,
                sticky_key: sticky_key_of(&content),
                raw: clear.event.cast_unchecked(),
            })
        }
        Ok(RoomEventDecryptionResult::UnableToDecrypt(info)) => {
            match info.reason.is_missing_room_key() {
                true => Decryption::LacksKey,
                false => Decryption::Failed,
            }
        }
        Err(error) => {
            eprintln!("meteor: decrypting a sticky event failed: {error}");
            Decryption::Failed
        }
    }
}

#[cfg(test)]
#[path = "sticky_tests.rs"]
mod tests;
