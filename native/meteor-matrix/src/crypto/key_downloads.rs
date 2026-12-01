//! Getting the keys of undecryptable events out of the backup, for everything
//! that finds such events: timelines, notifications and the search index.
//!
//! There are two sides to it. [`Security::request_room_keys`] says which keys
//! are missing. [`Security::events_decrypted`] tells of events whose readable
//! copy is stored, which is what the keys were wanted for. A key merely having
//! arrived tells nobody that anything can be read yet.
//!
//! Workers go through the requests key by key, and a session is never asked
//! for twice at once however many sides want it. What someone looks at is
//! asked for several keys at a time, as a slow connection would otherwise add
//! up its round trips, the background one by one. A room counts as fetching
//! from its first request until its keys are in, the events they open are
//! stored and nothing is left to ask, which is when the outcome is told.
//!
//! Next to it another worker fills in rooms: with several keys of a room
//! lacking, it takes in all keys the backup holds of the room, batch by batch,
//! which is also what the room is going to want next. Nobody waits for that.
//! What someone looks at goes on being asked for key by key, however long the
//! room takes, and a key that comes in a batch needs no asking any more. Only
//! what the search index wants waits for the room to be filled in.
//!
//! What only the search index wants runs behind all that and leaves no trace of
//! it: no one looks at those events, so the room does not count as fetching for
//! them and the outcome says nothing about them. As soon as anyone else wants
//! such a session, it counts like any other.
//!
//! An answer stands for the session, the message index it was asked for and
//! the current backup, until something happens that may change it:
//! - a backup opens or changes: what the open timelines show goes first, as
//!   though their rooms had just been opened, then the undecrypted sessions of
//!   all rooms are asked for. A version looked through completely is not gone
//!   through again on the next start.
//! - a verification finishes, or the user retries: what was missing is asked
//!   for again.
//! - a new event of the session arrives: its sender may have uploaded by now.
//!   That goes for a request under way too, which the server may have answered
//!   from before the upload.
//!
//! [`Security::decryption_chances`] plays no part in this. Fetching a key moves
//! that on, so asking on it would go round in circles.

use super::{backup::BackedUpKey, pause, security::Security, security_error::SecurityError};
use crate::error::OpError;
use crate::error::Reported;
use futures_util::future::{BoxFuture, join_all};
use matrix_sdk_crypto::{
    types::events::room::encrypted::EncryptedEvent, vodozemac::megolm::MegolmMessage,
};
use meteor_dto::{ErrorCode, RoomKeyDownloadStatus};
use meteor_net::NetError;
use meteor_store::{MetaKey, StoreError};
use ruma::{OwnedEventId, OwnedRoomId, RoomId, api::error::ErrorKind, serde::Raw};
use serde::Deserialize;
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque},
    sync::{Arc, Mutex as StdMutex, MutexGuard, PoisonError},
    time::Duration,
};
use tokio::sync::{broadcast, mpsc, watch};

/// A key usually comes along with its event, a moment behind it. Not a matter
/// of correctness: asking too early costs one request for nothing.
pub(crate) const UNDECRYPTABLE_GRACE: Duration = Duration::from_millis(100);

/// How many requests for what someone looks at go at a time: enough to hide
/// the round trips of a slow connection, without a connection for every key of
/// a page.
const KEY_REQUESTS_AT_ONCE: usize = 8;

/// Plenty for a burst of keys arriving. Whoever still falls behind hears of it
/// and looks at the store.
const DECRYPTED_EVENTS_BACKLOG: usize = 256;

type RoomKeyId = (OwnedRoomId, String);

/// A key and the message index it has to reach back to.
pub(super) type WantedKey = (RoomKeyId, u32);

/// The sessions of a room and the message index each has to reach back to.
type RoomKeys = BTreeMap<String, u32>;

#[derive(Deserialize)]
struct MegolmContent {
    session_id: String,
    ciphertext: String,
}

/// A message whose ciphertext does not parse is still stored as waiting for
/// its session, so it gets the whole session, as far back as that goes.
pub(super) fn wanted_key_of(room_id: &RoomId, event: &Raw<EncryptedEvent>) -> Option<WantedKey> {
    let content = event.get_field::<MegolmContent>("content").ok()??;
    let message_index = MegolmMessage::from_base64(&content.ciphertext)
        .map_or(0, |message| message.message_index());
    Some(((room_id.to_owned(), content.session_id), message_index))
}

/// The open timelines, which the backup opening asks what they show without
/// its key: what was asked for before the backup was there got no answer, and
/// nobody asks again for what stays on screen.
pub trait KeysOnScreen: Send + Sync {
    fn lacking(&self) -> BoxFuture<'_, BTreeMap<OwnedRoomId, Vec<Raw<EncryptedEvent>>>>;
}

/// Why keys are asked for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyRequest {
    /// Events of the past came into a view or into the store. What the backup
    /// answered stands.
    History,
    /// The search index brought history into the store that nobody looks at.
    /// As with [`Self::History`], but it waits for those who do.
    Backfill,
    /// A room was opened. As with [`Self::History`], but the outcome is told,
    /// as the chat has to be able to say why messages stay unreadable.
    RoomOpened,
    /// A new event of the session arrived. Unlike history, this makes it worth
    /// asking again for a key that was missing.
    NewEvent,
    /// The backup may hold more than it did.
    Chance,
    /// The user asked for it.
    UserRetry,
}

impl KeyRequest {
    fn report(self) -> KeyReport {
        match self {
            Self::History | Self::Backfill | Self::NewEvent => KeyReport::Silent,
            Self::Chance => KeyReport::IfOpen,
            Self::RoomOpened | Self::UserRetry => KeyReport::Always,
        }
    }

    fn asks_for_missing_again(self) -> bool {
        !matches!(self, Self::History | Self::Backfill | Self::RoomOpened)
    }

    /// Someone looks at the room, so it goes before what runs in the
    /// background.
    fn is_urgent(self) -> bool {
        !matches!(self, Self::Backfill | Self::NewEvent | Self::Chance)
    }

    /// Everything but going through the backup or the index: its key goes
    /// before those, however many of them are queued.
    fn is_pressing(self) -> bool {
        !matches!(self, Self::Backfill | Self::Chance)
    }

    fn is_for_the_index_alone(self) -> bool {
        self == Self::Backfill
    }
}

/// Who gets to hear how fetching the keys of a room went.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord)]
pub enum KeyReport {
    #[default]
    Silent,
    IfOpen,
    Always,
}

/// How fetching the keys of a room went.
#[derive(Debug, Default)]
pub struct RoomKeysOutcome {
    pub status: RoomKeyDownloadStatus,
    pub error: Option<OpError>,
    pub report: KeyReport,
}

impl RoomKeysOutcome {
    fn note_missing(&mut self) {
        if self.status == RoomKeyDownloadStatus::Complete {
            self.status = RoomKeyDownloadStatus::KeysNotInBackup;
        }
    }

    /// A retryable failure outranks keys missing from the backup, so the user
    /// is still offered a retry when some keys might yet be downloaded.
    fn note_failure(&mut self, error: OpError) {
        if matches!(
            self.status,
            RoomKeyDownloadStatus::Complete | RoomKeyDownloadStatus::KeysNotInBackup
        ) {
            self.status = RoomKeyDownloadStatus::Failed;
            self.error = Some(error);
        }
    }
}

/// Keys of a room are in, and the events waiting for them can be decrypted.
/// [`Security::finish_fetched_room_keys`] takes the room further.
#[derive(Debug)]
pub struct FetchedRoomKeys {
    pub room_id: OwnedRoomId,
    pub session_ids: BTreeSet<String>,
}

/// Events whose readable copy is stored by now.
#[derive(Clone, Debug)]
pub struct DecryptedEvents {
    pub room_id: OwnedRoomId,
    pub event_ids: Vec<OwnedEventId>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum AnswerKind {
    /// This device holds the session, as far back as it could get it.
    Held,
    Missing,
    /// Says nothing about the backup.
    Failed,
}

/// What asking for a session as far back as `message_index` brought.
#[derive(Clone, Copy, Debug)]
struct Answer {
    kind: AnswerKind,
    message_index: u32,
}

impl Answer {
    fn settles(&self, message_index: u32, request: KeyRequest) -> bool {
        message_index >= self.message_index
            && match self.kind {
                AnswerKind::Held => true,
                AnswerKind::Missing => !request.asks_for_missing_again(),
                AnswerKind::Failed => false,
            }
    }
}

/// A room with anything going on for its keys.
#[derive(Default)]
struct RoomFetch {
    queued: RoomKeys,
    running: RoomKeys,
    /// Sessions under way that a new event arrived for since they were asked,
    /// so that a request coming back empty says nothing about them.
    outdated: BTreeSet<String>,
    /// Lookups for what to ask, whose keys are yet to be queued.
    scans: usize,
    /// Keys in that nobody tried decrypting with so far.
    fetched: BTreeSet<String>,
    /// The fetched keys being tried.
    applying: Option<BTreeSet<String>>,
    /// The sessions under way that more than the search index waits for.
    awaited: BTreeSet<String>,
    /// The queued sessions that a [`KeyRequest::is_pressing`] request wants.
    pressing: BTreeSet<String>,
    outcome: RoomKeysOutcome,
}

impl RoomFetch {
    fn is_asking(&self) -> bool {
        !self.queued.is_empty() || !self.running.is_empty() || self.scans > 0
    }

    fn is_applying(&self, session_id: &str) -> bool {
        self.applying
            .as_ref()
            .is_some_and(|applying| applying.contains(session_id))
    }

    fn is_running(&self, session_id: &str) -> bool {
        self.running.contains_key(session_id)
    }

    fn is_awaited(&self) -> bool {
        self.scans > 0 || !self.awaited.is_empty() || self.outcome.report != KeyReport::Silent
    }

    fn asks_for_awaited(&self) -> bool {
        self.scans > 0
            || self
                .awaited
                .iter()
                .any(|session| self.queued.contains_key(session) || self.is_running(session))
    }

    /// A session under way is asked for further back once that is over: the
    /// answer may be all it takes.
    fn can_ask(&self, session_id: &str) -> bool {
        self.queued.contains_key(session_id) && !self.is_running(session_id)
    }

    fn has_pressing(&self) -> bool {
        self.pressing.iter().any(|session| self.can_ask(session))
    }

    /// What is left of the index's stays queued for a filling in to bring.
    fn next_queued(&mut self, room_is_filling_in: bool) -> Option<(String, u32)> {
        let can_ask = |session: &&String| self.can_ask(session);
        let first = self
            .pressing
            .iter()
            .find(can_ask)
            .or_else(|| self.awaited.iter().find(can_ask))
            .or_else(|| {
                let rest = (!room_is_filling_in).then(|| self.queued.keys());
                rest.into_iter().flatten().find(can_ask)
            })
            .cloned();
        first.and_then(|session_id| self.queued.remove_entry(&session_id))
    }

    fn forget_awaited_that_ended(&mut self) {
        let queued = &self.queued;
        self.pressing.retain(|session| queued.contains_key(session));
        let awaited = std::mem::take(&mut self.awaited);
        self.awaited = awaited
            .into_iter()
            .filter(|session| {
                self.queued.contains_key(session)
                    || self.is_running(session)
                    || self.fetched.contains(session)
                    || self.is_applying(session)
            })
            .collect();
    }
}

/// Taking in all keys a room has in the backup.
#[derive(Debug)]
struct RoomFill {
    room_id: OwnedRoomId,
    /// The keys lacking when it started, that the answer speaks for. Those it
    /// brings leave, as do those that may have got into the backup since.
    asked: RoomKeys,
    /// Which [`Queue::chance`] the answer is going to be from.
    chance: u64,
}

/// How a [`RoomFill`] ended.
#[derive(Debug)]
enum FillEnd {
    /// Whatever it did not bring is not in the backup.
    Complete,
    NoBackup,
    /// The room can have more keys than come through. Those it needs can still
    /// come one by one.
    NotThrough,
    /// Asking one by one would end the same.
    Failed(OpError),
}

#[derive(Debug)]
struct QueuedKey {
    room_id: OwnedRoomId,
    session_id: String,
    message_index: u32,
    /// Which [`Queue::chance`] the answer is going to be from.
    chance: u64,
}

enum Work {
    /// `version` opened: asks for what the rooms are waiting for.
    Look(String),
    Ask(QueuedKey),
    /// Everything waiting when `version` opened got an answer.
    Looked(String),
}

#[derive(Clone)]
enum Asked {
    Held { fetched: bool },
    Missing,
    Failed(OpError),
    NoBackup,
}

struct Queue {
    rooms: HashMap<OwnedRoomId, RoomFetch>,
    turns: VecDeque<OwnedRoomId>,
    /// Holds for the current backup: going to another one forgets them all.
    answers: HashMap<RoomKeyId, Answer>,
    /// Moves on with whatever may change answers, so that a request running
    /// at that moment doesn't count as having been asked afterwards.
    chance: u64,
    /// Rooms filled in since [`Self::chance`] last moved on, or where that
    /// did not get through: doing it again could bring nothing new.
    filled_in: HashSet<OwnedRoomId>,
    /// Rooms to fill in, the ones looked at first.
    fills_due: VecDeque<OwnedRoomId>,
    filling_in: Option<RoomFill>,
    look_due: Option<String>,
    looking_through: Option<String>,
    fetched: mpsc::UnboundedSender<FetchedRoomKeys>,
}

impl Queue {
    fn add(&mut self, room_id: &RoomId, keys: RoomKeys, request: KeyRequest) {
        let room = self.rooms.entry(room_id.to_owned()).or_default();
        room.outcome.report = room.outcome.report.max(request.report());
        let awaited = !request.is_for_the_index_alone();
        for (session_id, message_index) in keys {
            if request.asks_for_missing_again()
                && let Some(fill) = self.filling_in.as_mut().filter(|f| f.room_id == room_id)
            {
                fill.asked.remove(&session_id);
            }
            let is_running = room
                .running
                .get(&session_id)
                .is_some_and(|index| *index <= message_index);
            if is_running {
                if request.asks_for_missing_again() {
                    room.outdated.insert(session_id.clone());
                }
                if awaited {
                    room.awaited.insert(session_id);
                }
                continue;
            }
            let key = (room_id.to_owned(), session_id);
            match self.answers.get(&key) {
                Some(answer) if answer.settles(message_index, request) => {
                    let (_, session_id) = key;
                    if awaited && answer.kind == AnswerKind::Missing {
                        room.outcome.note_missing();
                    }
                    if awaited
                        && (room.fetched.contains(&session_id) || room.is_applying(&session_id))
                    {
                        room.awaited.insert(session_id);
                    }
                }
                _ => {
                    let (_, session_id) = key;
                    if awaited {
                        room.awaited.insert(session_id.clone());
                    }
                    if request.is_pressing() {
                        room.pressing.insert(session_id.clone());
                    }
                    enqueue(&mut room.queued, session_id, message_index);
                }
            }
        }
        if !room.queued.is_empty() {
            self.take_turn(room_id, request.is_urgent());
        }
        self.fill_in_if_worth_it(room_id, request.is_urgent());
        self.settle(room_id);
    }

    fn fill_in_if_worth_it(&mut self, room_id: &RoomId, urgent: bool) {
        let lacks_several = self
            .rooms
            .get(room_id)
            .is_some_and(|room| room.queued.len() > 1);
        let under_way = self
            .filling_in
            .as_ref()
            .is_some_and(|fill| fill.room_id == room_id && fill.chance == self.chance);
        if !lacks_several || under_way || self.filled_in.contains(room_id) {
            return;
        }
        let due = self.fills_due.iter().position(|due| due == room_id);
        match (due, urgent) {
            (Some(position), true) => {
                self.fills_due.remove(position);
                self.fills_due.push_front(room_id.to_owned());
            }
            (Some(_), false) => {}
            (None, true) => self.fills_due.push_front(room_id.to_owned()),
            (None, false) => self.fills_due.push_back(room_id.to_owned()),
        }
    }

    fn is_filling_in(&self, room_id: &RoomId) -> bool {
        self.fills_due.iter().any(|due| due == room_id)
            || self
                .filling_in
                .as_ref()
                .is_some_and(|fill| fill.room_id == room_id)
    }

    fn take_turn(&mut self, room_id: &RoomId, urgent: bool) {
        if urgent {
            self.turns.retain(|waiting| waiting != room_id);
            self.turns.push_front(room_id.to_owned());
        } else if !self.turns.iter().any(|waiting| waiting == room_id) {
            self.turns.push_back(room_id.to_owned());
        }
    }

    fn next_work(&mut self) -> Option<Work> {
        if let Some(version) = self.look_due.take() {
            return Some(Work::Look(version));
        }
        self.pressing_room_first();
        if let Some(work) = self.next_in_turn() {
            return Some(work);
        }
        let failed = |answer: &Answer| answer.kind == AnswerKind::Failed;
        let room_under_way = |room: &RoomFetch| !room.running.is_empty();
        if self.answers.values().any(failed)
            || self.rooms.values().any(room_under_way)
            || self.filling_in.is_some()
            || !self.fills_due.is_empty()
        {
            return None;
        }
        self.looking_through.take().map(Work::Looked)
    }

    /// Only what someone looks at, for the workers that help out with that.
    fn next_pressing(&mut self) -> Option<Work> {
        match self.pressing_room_first() {
            true => self.next_in_turn(),
            false => None,
        }
    }

    fn pressing_room_first(&mut self) -> bool {
        let pressing = self
            .turns
            .iter()
            .find(|room_id| {
                self.rooms
                    .get(*room_id)
                    .is_some_and(RoomFetch::has_pressing)
            })
            .cloned();
        if let Some(room_id) = &pressing {
            self.take_turn(room_id, true);
        }
        pressing.is_some()
    }

    fn next_in_turn(&mut self) -> Option<Work> {
        while let Some(room_id) = self.turns.front().cloned() {
            let filling_in = self.is_filling_in(&room_id);
            let next = self
                .rooms
                .get_mut(&room_id)
                .and_then(|room| room.next_queued(filling_in).map(|key| (room, key)));
            if let Some((room, (session_id, message_index))) = next {
                room.running.insert(session_id.clone(), message_index);
                return Some(Work::Ask(QueuedKey {
                    room_id,
                    session_id,
                    message_index,
                    chance: self.chance,
                }));
            }
            self.turns.pop_front();
        }
        None
    }

    fn answered(&mut self, key: QueuedKey, asked: Asked) {
        let QueuedKey {
            room_id,
            session_id,
            message_index,
            chance,
        } = key;
        self.take_answer(&room_id, session_id, message_index, chance, asked);
        if self
            .rooms
            .get(&room_id)
            .is_some_and(|room| !room.queued.is_empty())
        {
            self.take_turn(&room_id, false);
        }
        self.after_answers(&room_id);
    }

    /// The room to fill in next, and the keys that make it worth it.
    fn next_fill(&mut self) -> Option<(OwnedRoomId, RoomKeys)> {
        while let Some(room_id) = self.fills_due.pop_front() {
            let lacking = self.rooms.get(&room_id).map(|room| {
                let mut lacking = room.running.clone();
                lacking.extend(room.queued.iter().map(|(key, index)| (key.clone(), *index)));
                lacking
            });
            if let Some(asked) = lacking.filter(|lacking| !lacking.is_empty()) {
                self.filling_in = Some(RoomFill {
                    room_id: room_id.clone(),
                    asked: asked.clone(),
                    chance: self.chance,
                });
                return Some((room_id, asked));
            }
        }
        None
    }

    /// These sessions are stored by now. Those still queued have their answer,
    /// and a request under way will find them there.
    fn fill_brought(&mut self, sessions: &BTreeSet<String>) {
        let Some(fill) = self.filling_in.as_mut() else {
            return;
        };
        let (room_id, chance) = (fill.room_id.clone(), fill.chance);
        fill.asked.retain(|session, _| !sessions.contains(session));
        for session_id in sessions {
            let queued = self
                .rooms
                .get_mut(&room_id)
                .and_then(|room| room.queued.remove(session_id));
            if let Some(message_index) = queued {
                let held = Asked::Held { fetched: true };
                self.take_answer(&room_id, session_id.clone(), message_index, chance, held);
            }
        }
        self.after_answers(&room_id);
    }

    fn fill_ended(&mut self, end: FillEnd) {
        let Some(fill) = self.filling_in.take() else {
            return;
        };
        let RoomFill {
            room_id,
            asked,
            chance,
        } = fill;
        let still_counts = chance == self.chance;
        if still_counts && matches!(end, FillEnd::Complete | FillEnd::NotThrough) {
            self.filled_in.insert(room_id.clone());
        }
        let asked_of_all = match end {
            FillEnd::Complete if still_counts => Some(Asked::Missing),
            FillEnd::NoBackup => Some(Asked::NoBackup),
            FillEnd::Failed(error) => Some(Asked::Failed(error)),
            FillEnd::Complete | FillEnd::NotThrough => None,
        };
        if let Some(answer) = asked_of_all {
            for session_id in asked.into_keys() {
                let queued = self
                    .rooms
                    .get_mut(&room_id)
                    .and_then(|room| room.queued.remove(&session_id));
                if let Some(message_index) = queued {
                    self.take_answer(&room_id, session_id, message_index, chance, answer.clone());
                }
            }
        }
        if self
            .rooms
            .get(&room_id)
            .is_some_and(|room| !room.queued.is_empty())
        {
            self.take_turn(&room_id, false);
        }
        self.fill_in_if_worth_it(&room_id, false);
        self.after_answers(&room_id);
    }

    /// Too few keys are lacking to take in the room for them.
    fn fill_dropped(&mut self) {
        if let Some(fill) = self.filling_in.take() {
            self.take_turn(&fill.room_id, false);
        }
    }

    fn take_answer(
        &mut self,
        room_id: &RoomId,
        session_id: String,
        message_index: u32,
        chance: u64,
        asked: Asked,
    ) {
        let Some(room) = self.rooms.get_mut(room_id) else {
            return;
        };
        room.running.remove(&session_id);
        let outdated = room.outdated.remove(&session_id);
        let asked_too_early = outdated && matches!(asked, Asked::Missing | Asked::Failed(_));
        if asked_too_early {
            enqueue(&mut room.queued, session_id, message_index);
            self.take_turn(room_id, false);
            return;
        }
        let awaited = room.awaited.contains(&session_id);
        let kind = match asked {
            Asked::Held { fetched } => {
                if fetched {
                    room.fetched.insert(session_id.clone());
                }
                Some(AnswerKind::Held)
            }
            Asked::Missing => {
                if awaited {
                    room.outcome.note_missing();
                }
                Some(AnswerKind::Missing)
            }
            Asked::Failed(error) => {
                if awaited {
                    room.outcome.note_failure(error);
                }
                Some(AnswerKind::Failed)
            }
            Asked::NoBackup => {
                if awaited || room.asks_for_awaited() {
                    room.outcome.status = RoomKeyDownloadStatus::BackupUnavailable;
                }
                room.queued.clear();
                None
            }
        };
        if let Some(kind) = kind {
            if chance == self.chance {
                let answer = Answer {
                    kind,
                    message_index,
                };
                self.answers
                    .insert((room_id.to_owned(), session_id), answer);
            } else if kind != AnswerKind::Held {
                enqueue(&mut room.queued, session_id, message_index);
                self.take_turn(room_id, false);
            }
        }
    }

    fn after_answers(&mut self, room_id: &RoomId) {
        if let Some(room) = self.rooms.get_mut(room_id) {
            room.forget_awaited_that_ended();
        }
        self.settle(room_id);
    }

    /// Moves a room on to trying the keys or to being done, once nothing is
    /// left to ask that anyone waits for. Those who do don't wait for what is
    /// left of the index's.
    fn settle(&mut self, room_id: &RoomId) {
        let Some(room) = self.rooms.get_mut(room_id) else {
            return;
        };
        if room.applying.is_some() || room.asks_for_awaited() {
            return;
        }
        let silent = room.outcome.report == KeyReport::Silent;
        let awaited_key_in = room.fetched.iter().any(|key| room.awaited.contains(key));
        if room.is_asking() && silent && !awaited_key_in {
            return;
        }
        if room.fetched.is_empty() && silent {
            self.rooms.remove(room_id);
            return;
        }
        let session_ids = std::mem::take(&mut room.fetched);
        room.applying = Some(session_ids.clone());
        let _ = self.fetched.send(FetchedRoomKeys {
            room_id: room_id.to_owned(),
            session_ids,
        });
    }

    fn finish_applying(&mut self, room_id: &RoomId) -> Option<RoomKeysOutcome> {
        let room = self.rooms.get_mut(room_id)?;
        room.applying = None;
        room.forget_awaited_that_ended();
        if !room.is_asking() && room.fetched.is_empty() {
            return self.rooms.remove(room_id).map(|room| room.outcome);
        }
        let told =
            (room.awaited.is_empty() && room.scans == 0).then(|| std::mem::take(&mut room.outcome));
        self.settle(room_id);
        told
    }

    /// Whatever was answered up to here may read differently now.
    fn next_chance(&mut self) {
        self.chance += 1;
        self.filled_in.clear();
    }

    /// What was asked in vain gets asked once more.
    fn ask_again(&mut self, worth_it: impl Fn(AnswerKind) -> bool) {
        let mut again: BTreeMap<OwnedRoomId, RoomKeys> = BTreeMap::new();
        self.answers.retain(|(room_id, session_id), answer| {
            let ask_again = worth_it(answer.kind);
            if ask_again {
                again
                    .entry(room_id.clone())
                    .or_default()
                    .insert(session_id.clone(), answer.message_index);
            }
            !ask_again
        });
        for (room_id, keys) in again {
            self.add(&room_id, keys, KeyRequest::Chance);
        }
    }
}

fn enqueue(queued: &mut RoomKeys, session_id: String, message_index: u32) {
    let earliest = queued.entry(session_id).or_insert(message_index);
    *earliest = message_index.min(*earliest);
}

/// The queue of backup requests, and how the two sides around it hear of each
/// other. See the module description.
pub(super) struct KeyDownloads {
    queue: StdMutex<Queue>,
    /// Moves on with every change, which is what the workers wait for.
    settled: watch::Sender<u64>,
    fetched_receiver: StdMutex<Option<mpsc::UnboundedReceiver<FetchedRoomKeys>>>,
    new_events: mpsc::UnboundedSender<WantedKey>,
    new_events_receiver: StdMutex<Option<mpsc::UnboundedReceiver<WantedKey>>>,
    decrypted: broadcast::Sender<DecryptedEvents>,
    on_screen: StdMutex<Option<Arc<dyn KeysOnScreen>>>,
}

impl Default for KeyDownloads {
    fn default() -> Self {
        let (fetched, fetched_receiver) = mpsc::unbounded_channel();
        let (new_events, new_events_receiver) = mpsc::unbounded_channel();
        Self {
            queue: StdMutex::new(Queue {
                rooms: HashMap::new(),
                turns: VecDeque::new(),
                answers: HashMap::new(),
                chance: 0,
                filled_in: HashSet::new(),
                fills_due: VecDeque::new(),
                filling_in: None,
                look_due: None,
                looking_through: None,
                fetched,
            }),
            settled: watch::Sender::new(0),
            fetched_receiver: StdMutex::new(Some(fetched_receiver)),
            new_events,
            new_events_receiver: StdMutex::new(Some(new_events_receiver)),
            decrypted: broadcast::Sender::new(DECRYPTED_EVENTS_BACKLOG),
            on_screen: StdMutex::default(),
        }
    }
}

impl KeyDownloads {
    fn queue(&self) -> MutexGuard<'_, Queue> {
        self.queue.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn changing(&self, change: impl FnOnce(&mut Queue)) {
        change(&mut self.queue());
        self.settled.send_modify(|settled| *settled += 1);
    }

    /// The account changed to the backup of `version`.
    pub(super) fn backup_opened(&self, version: String) {
        self.changing(|queue| {
            queue.next_chance();
            queue.answers.clear();
            queue.look_due = Some(version);
        });
    }

    /// The backup in use is no longer the one the answers came from.
    pub(super) fn backup_left(&self) {
        self.changing(|queue| {
            queue.next_chance();
            queue.answers.clear();
            queue.look_due = None;
            queue.looking_through = None;
        });
    }

    /// Whatever may have put keys into the same backup.
    pub(super) fn ask_again_for_missing(&self) {
        self.changing(|queue| {
            queue.next_chance();
            queue.ask_again(|kind| kind != AnswerKind::Held);
        });
    }

    /// The backup holds what it held, so an answer on its way stands.
    pub(super) fn ask_again_for_failed(&self) {
        self.changing(|queue| queue.ask_again(|kind| kind == AnswerKind::Failed));
    }
}

impl Security {
    /// Whom a backup opening asks what is on screen.
    pub fn show_keys_on_screen(&self, on_screen: Arc<dyn KeysOnScreen>) {
        *self
            .key_downloads
            .on_screen
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Some(on_screen);
    }

    /// This event just arrived and could not be decrypted for lack of its key.
    pub fn want_room_key(&self, room_id: &RoomId, event: &Raw<EncryptedEvent>) {
        if let Some(wanted) = wanted_key_of(room_id, event) {
            let _ = self.key_downloads.new_events.send(wanted);
        }
    }

    /// Asks for the keys of `events`, which could not be decrypted, unless
    /// their answer is in. How it went shows in the events themselves, see
    /// [`Self::events_decrypted`].
    pub fn request_room_keys(
        &self,
        room_id: &RoomId,
        events: &[Raw<EncryptedEvent>],
        request: KeyRequest,
    ) {
        let mut keys = RoomKeys::new();
        for event in events {
            if let Some(((_, session_id), message_index)) = wanted_key_of(room_id, event) {
                enqueue(&mut keys, session_id, message_index);
            }
        }
        if !keys.is_empty() {
            self.key_downloads
                .changing(|queue| queue.add(room_id, keys, request));
        }
    }

    /// Whether what the backup answered for the key of `event` stands: the key
    /// is here, or the backup lacks it. Not when there was no backup to ask,
    /// or asking failed, which says nothing about the key.
    pub(crate) fn has_lasting_answer(&self, room_id: &RoomId, event: &Raw<EncryptedEvent>) -> bool {
        let Some((key, message_index)) = wanted_key_of(room_id, event) else {
            return true;
        };
        let queue = self.key_downloads.queue();
        queue.answers.get(&key).is_some_and(|answer| {
            answer.message_index <= message_index && answer.kind != AnswerKind::Failed
        })
    }

    /// Asks once more for all keys any stored event of the room waits for,
    /// whatever the backup answered before, and returns when that is over.
    pub async fn retry_room_keys(&self, room_id: &RoomId) {
        let downloads = &self.key_downloads;
        downloads.changing(|queue| {
            let room = queue.rooms.entry(room_id.to_owned()).or_default();
            room.scans += 1;
            room.outcome.report = KeyReport::Always;
        });
        let keys = self.undecrypted_keys(Some(room_id.to_owned())).await;
        downloads.changing(|queue| {
            queue.next_chance();
            queue.answers.retain(|(room, _), _| room != room_id);
            if let Some(room) = queue.rooms.get_mut(room_id) {
                room.scans -= 1;
            }
            match keys {
                Ok(mut keys) => {
                    let keys = keys.remove(room_id).unwrap_or_default();
                    queue.add(room_id, keys, KeyRequest::UserRetry);
                }
                Err(error) => {
                    if let Some(room) = queue.rooms.get_mut(room_id) {
                        room.outcome.note_failure(OpError::new(
                            ErrorCode::Unknown,
                            format!("Could not read undecrypted events: {error}"),
                        ));
                    }
                    queue.settle(room_id);
                }
            }
        });
        self.until_room_keys_settled(room_id).await;
    }

    /// Whether anything is under way that may make the room's events readable
    /// to someone other than the search index. Goes on until those events are
    /// stored.
    pub fn is_fetching_room_keys(&self, room_id: &RoomId) -> bool {
        let queue = self.key_downloads.queue();
        queue.rooms.get(room_id).is_some_and(RoomFetch::is_awaited)
    }

    /// Returns when [`Self::is_fetching_room_keys`] no longer holds.
    pub async fn until_room_keys_settled(&self, room_id: &RoomId) {
        let mut settled = self.key_downloads.settled.subscribe();
        // The sender lives in `self`, so the wait cannot fail.
        let _ = settled
            .wait_for(|_| !self.is_fetching_room_keys(room_id))
            .await;
    }

    /// For the one side that stores decrypted events.
    pub fn take_fetched_room_keys(&self) -> Option<mpsc::UnboundedReceiver<FetchedRoomKeys>> {
        self.key_downloads
            .fetched_receiver
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
    }

    /// The events of [`FetchedRoomKeys`] are stored. Gives the outcome, unless
    /// more keys of the room are on their way.
    pub fn finish_fetched_room_keys(&self, room_id: &RoomId) -> Option<RoomKeysOutcome> {
        let mut outcome = None;
        self.key_downloads
            .changing(|queue| outcome = queue.finish_applying(room_id));
        outcome
    }

    /// Stored readable copies of these events replaced undecryptable ones.
    pub fn note_events_decrypted(&self, room_id: &RoomId, event_ids: Vec<OwnedEventId>) {
        let _ = self.key_downloads.decrypted.send(DecryptedEvents {
            room_id: room_id.to_owned(),
            event_ids,
        });
    }

    /// Everything that became readable from here on, whatever brought the key,
    /// but for the pages of the search index, which it reads itself.
    /// Whoever falls behind hears `Lagged`, and has to read the store again.
    pub fn events_decrypted(&self) -> broadcast::Receiver<DecryptedEvents> {
        self.key_downloads.decrypted.subscribe()
    }

    /// Runs until the account ends.
    pub(super) async fn keep_downloading_room_keys(&self) {
        let helpers = (1..KEY_REQUESTS_AT_ONCE).map(|_| self.keep_asking_for_pressing_keys());
        tokio::join!(self.keep_going_through_the_queue(), join_all(helpers));
    }

    async fn keep_going_through_the_queue(&self) {
        let mut changes = self.key_downloads.settled.subscribe();
        loop {
            changes.mark_unchanged();
            if !self.download_next_room_key().await {
                let _ = changes.changed().await;
            }
        }
    }

    async fn keep_asking_for_pressing_keys(&self) {
        let mut changes = self.key_downloads.settled.subscribe();
        loop {
            changes.mark_unchanged();
            let work = self.key_downloads.queue().next_pressing();
            if !self.do_work(work).await {
                let _ = changes.changed().await;
            }
        }
    }

    /// Tells whether there was anything to do.
    pub(super) async fn download_next_room_key(&self) -> bool {
        let work = self.key_downloads.queue().next_work();
        self.do_work(work).await
    }

    async fn do_work(&self, work: Option<Work>) -> bool {
        match work {
            None => return false,
            Some(Work::Look(version)) => self.look_through_stored_sessions(version).await,
            Some(Work::Ask(key)) => {
                let asked = self.ask_backup(&key).await;
                self.key_downloads
                    .changing(|queue| queue.answered(key, asked));
            }
            Some(Work::Looked(version)) => {
                let written = self
                    .store
                    .write_replayable(move |tx| {
                        tx.set_meta(MetaKey::KeysLookedUpInBackup, version.as_bytes())
                    })
                    .await;
                if let Err(error) = written {
                    eprintln!("meteor: noting the look through a backup failed: {error}");
                }
            }
        }
        true
    }

    /// A start opens the backup it knows from before, which is no news to
    /// what was waiting back then.
    async fn look_through_stored_sessions(&self, version: String) {
        self.ask_for_keys_on_screen().await;
        let looked_up = self
            .store
            .read(|tx| tx.meta(MetaKey::KeysLookedUpInBackup))
            .await;
        if matches!(&looked_up, Ok(Some(looked_up)) if *looked_up == version.as_bytes()) {
            return;
        }
        let waiting = match self.undecrypted_keys(None).await {
            Ok(waiting) => waiting,
            Err(error) => {
                eprintln!("meteor: reading undecrypted events failed: {error}");
                return;
            }
        };
        self.key_downloads.changing(|queue| {
            queue.looking_through = Some(version);
            for (room_id, keys) in waiting {
                queue.add(&room_id, keys, KeyRequest::Chance);
            }
        });
    }

    /// Before the rest of the store is looked through, so that it goes ahead
    /// of all that.
    async fn ask_for_keys_on_screen(&self) {
        let on_screen = self
            .key_downloads
            .on_screen
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let Some(on_screen) = on_screen else {
            return;
        };
        for (room_id, lacking) in on_screen.lacking().await {
            self.request_room_keys(&room_id, &lacking, KeyRequest::RoomOpened);
        }
    }

    /// What the stored events wait for, of one room or of all.
    async fn undecrypted_keys(
        &self,
        only: Option<OwnedRoomId>,
    ) -> Result<BTreeMap<OwnedRoomId, RoomKeys>, StoreError> {
        self.store
            .read(move |tx| {
                let mut keys: BTreeMap<OwnedRoomId, RoomKeys> = BTreeMap::new();
                for (room_id, session_id) in tx.undecrypted_sessions()? {
                    if only.as_ref().is_some_and(|only| *only != room_id) {
                        continue;
                    }
                    for event in tx.events_missing_session(&room_id, &session_id)? {
                        let event = event.raw.cast_unchecked::<EncryptedEvent>();
                        if let Some((_, message_index)) = wanted_key_of(&room_id, &event) {
                            let room = keys.entry(room_id.clone()).or_default();
                            enqueue(room, session_id.clone(), message_index);
                        }
                    }
                }
                Ok(keys)
            })
            .await
    }

    /// A session known here may start later than the message, and the backup
    /// hold an earlier copy of it.
    async fn holds_room_key(&self, room_id: &RoomId, session_id: &str, message_index: u32) -> bool {
        let machine = self.driver.machine();
        let known = machine
            .store()
            .get_inbound_group_session(room_id, session_id)
            .await;
        matches!(&known, Ok(Some(session)) if session.first_known_index() <= message_index)
    }

    async fn ask_backup(&self, key: &QueuedKey) -> Asked {
        pause::at("crypto.key_downloads.ask").await;
        if self
            .holds_room_key(&key.room_id, &key.session_id, key.message_index)
            .await
        {
            return Asked::Held { fetched: false };
        }
        self.ask_backup_for_session(&key.room_id, &key.session_id)
            .await
    }

    async fn ask_backup_for_session(&self, room_id: &RoomId, session_id: &str) -> Asked {
        match self.download_room_key(room_id, session_id).await {
            Ok(Some(BackedUpKey::Usable)) => {
                self.more_events_may_decrypt();
                Asked::Held { fetched: true }
            }
            Ok(Some(BackedUpKey::Unusable)) => Asked::Missing,
            Ok(None) => Asked::NoBackup,
            Err(error) if is_not_found(&error) => Asked::Missing,
            Err(error) => {
                eprintln!("meteor: fetching a room key from the backup failed: {error}");
                Asked::Failed(error.failed("Could not download keys from key backup"))
            }
        }
    }

    /// Runs until the account ends.
    pub(super) async fn keep_filling_in_rooms(&self) {
        let mut changes = self.key_downloads.settled.subscribe();
        loop {
            changes.mark_unchanged();
            if !self.fill_in_next_room().await {
                let _ = changes.changed().await;
            }
        }
    }

    /// Tells whether there was anything to do.
    pub(super) async fn fill_in_next_room(&self) -> bool {
        let next = self.key_downloads.queue().next_fill();
        let Some((room_id, asked)) = next else {
            return false;
        };
        let mut lacking = 0;
        for (session_id, message_index) in &asked {
            if !self
                .holds_room_key(&room_id, session_id, *message_index)
                .await
            {
                lacking += 1;
                if lacking == 2 {
                    break;
                }
            }
        }
        if lacking < 2 {
            self.key_downloads.changing(Queue::fill_dropped);
            return true;
        }
        let filled_in = self
            .stream_room_keys(&room_id, |imported| {
                self.more_events_may_decrypt();
                self.key_downloads
                    .changing(|queue| queue.fill_brought(&imported.usable));
            })
            .await;
        let end = match filled_in {
            Ok(true) => FillEnd::Complete,
            Ok(false) => FillEnd::NoBackup,
            Err(error) if is_not_found(&error) => FillEnd::Complete,
            Err(error) => {
                eprintln!("meteor: taking in the keys of a room failed: {error}");
                match error.net().is_some()
                    || matches!(
                        error,
                        SecurityError::Json(_) | SecurityError::BackupAnswerStalled
                    ) {
                    true => FillEnd::NotThrough,
                    false => {
                        FillEnd::Failed(error.failed("Could not download keys from key backup"))
                    }
                }
            }
        };
        self.key_downloads.changing(|queue| queue.fill_ended(end));
        true
    }

    /// Waits for the moment a key usually needs to arrive by itself, and asks
    /// for the keys of the events that came in that time at once.
    pub(super) async fn keep_asking_for_new_events(&self) {
        let receiver = self
            .key_downloads
            .new_events_receiver
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        let Some(mut wanted) = receiver else {
            return;
        };
        while let Some(first) = wanted.recv().await {
            tokio::time::sleep(UNDECRYPTABLE_GRACE).await;
            let mut rooms: BTreeMap<OwnedRoomId, RoomKeys> = BTreeMap::new();
            let mut next = Some(first);
            while let Some(((room_id, session_id), message_index)) = next {
                enqueue(rooms.entry(room_id).or_default(), session_id, message_index);
                next = wanted.try_recv().ok();
            }
            self.key_downloads.changing(|queue| {
                for (room_id, keys) in rooms {
                    queue.add(&room_id, keys, KeyRequest::NewEvent);
                }
            });
        }
    }
}

fn is_not_found(error: &SecurityError) -> bool {
    error.net().and_then(NetError::api_kind) == Some(&ErrorKind::NotFound)
}

#[cfg(test)]
#[path = "key_downloads_tests.rs"]
mod tests;
