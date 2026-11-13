//! The calls of an account's rooms (MatrixRTC): who is in each, kept current
//! for whoever asked once, and this device joining and leaving them.
//!
//! Joining publishes a membership and keeps it alive, see [`super::calls_keeper`].
//! Every way out of the call leaves it: hanging up, quitting, logging out and
//! switching to another account, and the delayed leave for every way that
//! leaves no time to.

use super::calls_keeper::{Control, Keeper, Lease, left_before_joining};
use super::calls_media::{MediaInput, MediaKeys};
use super::calls_ringing::{
    RingingCalls, answer_ringing, answers_pushed_ring, declines_of, publish_incoming_calls,
    ring_others,
};
use super::calls_view::{
    Capabilities, OwnStatus, RoomCall, intent_of, next_change, read_stored_call, ring_change,
    ring_data, session_data, sticky_senders,
};
use super::support::{own_user, parse_room, send_state, session_of, store_failure};
use crate::accounts::{Account, AccountEvent};
use crate::rtc::{
    CALL_SLOT_ID, DelayedEventSupport, LiveKitError, LiveKitTransport, OwnDevice, SfuRole,
    TokenRequest, open_slot_content, opened_to_members, sticky_left_behind,
};
use crate::runtime::Session;
use futures_util::{FutureExt, StreamExt};
use meteor_dto::{
    CallIntentData, CallMediaKeyData, CallSessionData, CallSlotOpenedData, CallTokenData,
    ErrorCode, HubError, OwnCallStateData,
};
use meteor_net::NetError;
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedRoomId, OwnedUserId, RoomId,
    api::FeatureFlag,
    events::{StateEventType, room::member::MembershipState},
};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::sync::{broadcast::error::RecvError, mpsc, oneshot};

/// The feature of `/versions` that says events can be made sticky.
const STICKY_FEATURE: &str = "org.matrix.msc4354";

/// What the server offers calls, with the transport to publish on.
#[derive(Clone, Debug)]
pub(crate) struct Offer {
    pub(crate) delayed: DelayedEventSupport,
    pub(crate) sticky: bool,
    pub(crate) transport: Option<LiveKitTransport>,
}

impl Offer {
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            delayed_leave: matches!(self.delayed, DelayedEventSupport::Supported { .. }),
            sticky: self.sticky,
            sfu: self.transport.is_some(),
        }
    }
}

/// The calls this device is in, or was last trying to be.
struct OwnCall {
    status: OwnStatus,
    /// `None` once the call's keeper is done, as after a failed join.
    control: Option<mpsc::UnboundedSender<Control>>,
    /// The call's media keys, for as long as the keeper runs.
    media: Option<mpsc::UnboundedSender<MediaInput>>,
}

/// What was last said of a room someone asked about, and when it reads
/// differently by itself.
struct Watched {
    data: CallSessionData,
    next_change: Option<MilliSecondsSinceUnixEpoch>,
}

/// The calls of one account.
pub struct Calls {
    watched: tokio::sync::Mutex<BTreeMap<OwnedRoomId, Watched>>,
    /// What Dart was last told of each call it follows, for telling it again
    /// after a hot restart without waiting for `watched`.
    told: Mutex<BTreeMap<OwnedRoomId, CallSessionData>>,
    own: Mutex<BTreeMap<OwnedRoomId, OwnCall>>,
    offer: Mutex<Option<Offer>>,
    /// The server took a sticky membership without making it sticky, as one
    /// that doesn't know the parameter does: memberships are state events
    /// from then on.
    sticky_refused: AtomicBool,
    changed: mpsc::UnboundedSender<BTreeSet<OwnedRoomId>>,
    changes: Mutex<Option<mpsc::UnboundedReceiver<BTreeSet<OwnedRoomId>>>>,
    pub(super) ringing: RingingCalls,
    /// The media keys told of each call this device is in, for whoever
    /// comes to use them late: the latest of each participant and index,
    /// and this device's own. They are kept under the generation of the
    /// call's media keys, so that those of an earlier call in the room can't
    /// touch them.
    media_keys: Mutex<BTreeMap<OwnedRoomId, (u64, Vec<CallMediaKeyData>)>>,
    media_generation: AtomicU64,
}

impl Default for Calls {
    fn default() -> Self {
        let (changed, changes) = mpsc::unbounded_channel();
        Self {
            watched: tokio::sync::Mutex::default(),
            told: Mutex::default(),
            own: Mutex::default(),
            offer: Mutex::default(),
            sticky_refused: AtomicBool::new(false),
            changed,
            changes: Mutex::new(Some(changes)),
            ringing: RingingCalls::default(),
            media_keys: Mutex::default(),
            media_generation: AtomicU64::new(0),
        }
    }
}

impl Calls {
    /// The calls of `rooms` may read differently: their state changed, or
    /// this device's part in them.
    pub(crate) fn rooms_changed(&self, rooms: BTreeSet<OwnedRoomId>) {
        if !rooms.is_empty() {
            // Nobody listening means the account is going away.
            let _ = self.changed.send(rooms);
        }
    }

    /// Devices that may not have the room key came to `room_id`: its members
    /// changed, or the room turned encrypted.
    pub(crate) fn new_key_recipients(&self, room_id: &RoomId) {
        if let Some(control) = self.keeper_of(room_id) {
            // A keeper gone means the call is over.
            let _ = control.send(Control::NewKeyRecipients);
        }
    }

    fn keeper_of(&self, room_id: &RoomId) -> Option<mpsc::UnboundedSender<Control>> {
        self.own_calls()
            .get(room_id)
            .and_then(|call| call.control.clone())
    }

    fn rooms_with_keepers(&self) -> Vec<OwnedRoomId> {
        self.own_calls()
            .iter()
            .filter(|(_, call)| call.control.is_some())
            .map(|(room_id, _)| room_id.clone())
            .collect()
    }

    fn own_calls(&self) -> std::sync::MutexGuard<'_, BTreeMap<OwnedRoomId, OwnCall>> {
        self.own.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn tell(&self, data: &CallSessionData) {
        let Ok(room_id) = RoomId::parse(&data.room_id) else {
            return;
        };
        self.told
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(room_id, data.clone());
    }

    /// The calls Dart follows, as it was last told of them.
    pub(crate) fn told(&self) -> Vec<CallSessionData> {
        self.told
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .values()
            .cloned()
            .collect()
    }

    /// Someone answered the ring this device sent with `event_id`, which
    /// therefore no longer ends the call, however long it lasts.
    fn ring_answered(&self, room_id: &RoomId, event_id: &EventId) {
        if let Some(call) = self.own_calls().get_mut(room_id)
            && call
                .status
                .ring
                .as_ref()
                .is_some_and(|ring| ring.event_id == event_id)
        {
            call.status.ring = None;
        }
    }

    /// Lets the ring this device sent in `room_id` run out, as a call
    /// lasting longer than its lifetime does.
    #[cfg(test)]
    pub(crate) fn outlive_own_ring(&self, room_id: &RoomId) {
        if let Some(ring) = self
            .own_calls()
            .get_mut(room_id)
            .and_then(|call| call.status.ring.as_mut())
        {
            ring.expires_at = MilliSecondsSinceUnixEpoch(ruma::UInt::MIN);
        }
    }

    pub(crate) fn own_status(&self, room_id: &RoomId) -> Option<OwnStatus> {
        self.own_calls()
            .get(room_id)
            .map(|call| call.status.clone())
    }

    /// Changes what this device says of its call in `room_id`, if it is
    /// still the call of `keeper`.
    pub(crate) fn set_status(
        &self,
        room_id: &RoomId,
        keeper: &mpsc::UnboundedSender<Control>,
        change: impl FnOnce(&mut OwnStatus),
    ) {
        {
            let mut own = self.own_calls();
            let Some(call) = own.get_mut(room_id) else {
                return;
            };
            if !call
                .control
                .as_ref()
                .is_some_and(|control| control.same_channel(keeper))
            {
                return;
            }
            change(&mut call.status);
        }
        self.rooms_changed(BTreeSet::from([room_id.to_owned()]));
    }

    /// The keeper of `room_id` is done, with the call over unless it failed
    /// or ended without this device hanging up, which stays to be told.
    pub(crate) fn keeper_done(&self, room_id: &RoomId, keeper: &mpsc::UnboundedSender<Control>) {
        {
            let mut own = self.own_calls();
            let Some(call) = own.get(room_id) else {
                return;
            };
            if !call
                .control
                .as_ref()
                .is_some_and(|control| control.same_channel(keeper))
            {
                return;
            }
            match call.status.state {
                OwnCallStateData::Failed | OwnCallStateData::Ended => {
                    if let Some(call) = own.get_mut(room_id) {
                        call.control = None;
                        call.media = None;
                    }
                }
                _ => {
                    own.remove(room_id);
                }
            }
        }
        self.rooms_changed(BTreeSet::from([room_id.to_owned()]));
    }

    /// Forgets the join of `keeper` in `room_id`, which never got as far as
    /// a keeper.
    fn deregister(&self, room_id: &RoomId, keeper: &mpsc::UnboundedSender<Control>) {
        {
            let mut own = self.own_calls();
            let ours = own.get(room_id).is_some_and(|call| {
                call.control
                    .as_ref()
                    .is_some_and(|control| control.same_channel(keeper))
            });
            if !ours {
                return;
            }
            own.remove(room_id);
        }
        self.rooms_changed(BTreeSet::from([room_id.to_owned()]));
    }

    pub(crate) fn sticky_refused(&self) -> bool {
        self.sticky_refused.load(Ordering::Relaxed)
    }

    pub(crate) fn refuse_sticky(&self) {
        self.sticky_refused.store(true, Ordering::Relaxed);
    }

    fn known_offer(&self) -> Option<Offer> {
        self.offer
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    fn remember_offer(&self, offer: Offer) {
        *self.offer.lock().unwrap_or_else(PoisonError::into_inner) = Some(offer);
    }

    pub(super) fn capabilities(&self) -> Option<Capabilities> {
        let mut capabilities = self.known_offer()?.capabilities();
        capabilities.sticky &= !self.sticky_refused();
        Some(capabilities)
    }

    /// Tells the keeper of the call in `room_id` whether its membership is
    /// among those sync brought, and whether the slot lets it stay.
    fn notice_own_membership(&self, room_id: &RoomId, call: &RoomCall, own: OwnDevice<'_>) {
        let own_calls = self.own_calls();
        let Some(OwnCall {
            status,
            control: Some(control),
            media,
        }) = own_calls.get(room_id)
        else {
            return;
        };
        let present = call.members.members.iter().any(|member| {
            member.user_id == own.user_id
                && member.device_id.as_deref() == Some(own.device_id)
                && Some(&member.member_id) == status.member_id.as_ref()
        });
        let left_behind = status
            .member_id
            .as_deref()
            .map_or_else(Vec::new, |member_id| {
                sticky_left_behind(&call.members.members, own, Some(member_id))
            });
        // A keeper gone means the account is going away.
        let _ = control.send(Control::Membership {
            present,
            may_stay: call.slot.holds_members(),
            left_behind,
        });
        if let (Some(media), Some(member_id)) = (media, &status.member_id) {
            let _ = media.send(MediaInput::Members {
                member_id: member_id.clone(),
                members: call.members.members.clone(),
                encrypted: call.slot.media_encrypted(call.room_encrypted),
                room_encrypted: call.room_encrypted,
            });
        }
    }

    /// Hands `input` to the media keys of the call of `room_id`, if this
    /// device is in it.
    pub(crate) fn to_media_keys(&self, room_id: &RoomId, input: MediaInput) {
        let own = self.own_calls();
        if let Some(media) = own.get(room_id).and_then(|call| call.media.as_ref()) {
            // Media keys gone means the call is ending.
            let _ = media.send(input);
        }
    }

    pub(super) fn media_keys(
        &self,
    ) -> std::sync::MutexGuard<'_, BTreeMap<OwnedRoomId, (u64, Vec<CallMediaKeyData>)>> {
        self.media_keys
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    /// Starts the media keys of a new call in `room_id`, and returns their
    /// generation.
    fn begin_media_keys(&self, room_id: &RoomId) -> u64 {
        let generation = self.media_generation.fetch_add(1, Ordering::Relaxed);
        self.media_keys()
            .insert(room_id.to_owned(), (generation, Vec::new()));
        generation
    }

    /// Keeps `key` for whoever asks later, unless the call of `generation`
    /// is over. Returns whether it still is the room's call.
    pub(crate) fn note_media_key(
        &self,
        room_id: &RoomId,
        generation: u64,
        key: CallMediaKeyData,
    ) -> bool {
        let mut known = self.media_keys();
        let Some((current, keys)) = known.get_mut(room_id) else {
            return false;
        };
        if *current != generation {
            return false;
        }
        keys.retain(|known| {
            known.participant_identity != key.participant_identity
                || (known.participant_identity.is_some() && known.index != key.index)
        });
        keys.push(key);
        true
    }

    /// Puts this device in the call of `room_id` as far as its media keys go,
    /// which then reach `media`.
    #[cfg(test)]
    pub(crate) fn join_for_media_keys(
        &self,
        room_id: &RoomId,
        media: mpsc::UnboundedSender<MediaInput>,
    ) -> u64 {
        self.own_calls().insert(
            room_id.to_owned(),
            OwnCall {
                status: OwnStatus {
                    state: OwnCallStateData::Joined,
                    intent: crate::rtc::CallIntent::Video,
                    member_id: None,
                    error: None,
                    ended: None,
                    ring: None,
                },
                control: None,
                media: Some(media),
            },
        );
        self.begin_media_keys(room_id)
    }

    pub(crate) fn forget_media_keys(&self, room_id: &RoomId, generation: u64) {
        let mut known = self.media_keys();
        if known
            .get(room_id)
            .is_some_and(|(current, _)| *current == generation)
        {
            known.remove(room_id);
        }
    }
}

fn own_device(session: &Session) -> Result<(ruma::OwnedUserId, String), HubError> {
    let user_id = own_user(session)?;
    let device_id = session
        .net
        .meta()
        .map(|meta| meta.device_id.to_string())
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))?;
    Ok((user_id, device_id))
}

pub(crate) fn now() -> MilliSecondsSinceUnixEpoch {
    #[cfg(test)]
    if let Some(now) = super::test_clock::now() {
        return now;
    }
    MilliSecondsSinceUnixEpoch::now()
}

/// The call data of the room, and when it reads differently by itself.
async fn current(
    session: &Session,
    room_id: &RoomId,
) -> Result<
    (
        CallSessionData,
        Option<MilliSecondsSinceUnixEpoch>,
        RoomCall,
    ),
    HubError,
> {
    let (own_user_id, device_id) = own_device(session)?;
    let now = now();
    let sticky = session
        .rtc
        .sticky
        .map(room_id, now)
        .await
        .map_err(store_failure)?;
    let senders = sticky_senders(&sticky);
    let room = room_id.to_owned();
    let stored = session
        .store
        .read(move |tx| read_stored_call(tx, &room, &senders))
        .await
        .map_err(store_failure)?;
    let call = stored.at(&sticky, now, &own_user_id);
    let own = OwnDevice {
        user_id: &own_user_id,
        device_id: &device_id,
    };
    let status = session.calls.own_status(room_id);
    let declined_by = match status.as_ref().and_then(|status| status.ring.as_ref()) {
        Some(ring) => declines_of(session, room_id, &ring.event_id, &sticky)
            .await
            .map_err(store_failure)?,
        None => BTreeSet::new(),
    };
    let ring = ring_data(&call, own, status.as_ref(), &declined_by, now);
    if let Some(sent) = status.as_ref().and_then(|status| status.ring.as_ref())
        && call.is_ongoing(own)
    {
        session.calls.ring_answered(room_id, &sent.event_id);
    }
    let next = [next_change(&call, &sticky), ring_change(ring.as_ref())]
        .into_iter()
        .flatten()
        .min();
    let data = session_data(
        room_id,
        &call,
        own,
        status.as_ref(),
        session.calls.capabilities(),
        ring,
    );
    session.calls.notice_own_membership(room_id, &call, own);
    Ok((data, next, call))
}

/// Asks the server what it offers calls and remembers it.
pub(crate) async fn ask_offer(session: &Session) -> Result<Offer, NetError> {
    let versions = session.net.supported_versions().await?;
    let sticky = versions
        .features
        .contains(&FeatureFlag::from(STICKY_FEATURE));
    let delayed = session.rtc.delayed.support().await?;
    let transport = session.rtc.livekit.discover().await?;
    let offer = Offer {
        delayed,
        sticky,
        transport,
    };
    session.calls.remember_offer(offer.clone());
    Ok(offer)
}

/// The room's call; changes arrive as `call_session` events from here on.
pub async fn call_session(
    account: &Arc<Account>,
    room_id: &str,
) -> Result<CallSessionData, HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    if session.calls.known_offer().is_none()
        && let Err(error) = ask_offer(&session).await
    {
        eprintln!("meteor: asking what the server offers calls failed: {error}");
    }
    let mut watched = session.calls.watched.lock().await;
    let (data, next_change, _) = current(&session, &room).await?;
    session.calls.tell(&data);
    watched.insert(
        room,
        Watched {
            data: data.clone(),
            next_change,
        },
    );
    Ok(data)
}

/// The calls this device is joining or in, as [`call_session`] tells of
/// them, for a user interface that comes back after a hot restart.
pub async fn own_calls(account: &Arc<Account>) -> Result<Vec<CallSessionData>, HubError> {
    let session = session_of(account)?;
    let rooms: Vec<OwnedRoomId> = session
        .calls
        .own_calls()
        .iter()
        .filter(|(_, call)| {
            matches!(
                call.status.state,
                OwnCallStateData::Joining | OwnCallStateData::Joined
            )
        })
        .map(|(room_id, _)| room_id.clone())
        .collect();
    let mut calls = Vec::with_capacity(rooms.len());
    for room in rooms {
        calls.push(call_session(account, room.as_str()).await?);
    }
    Ok(calls)
}

/// The calls going on in the account's joined rooms, and those this device
/// is joining or in, as [`call_session`] tells of them: each goes on being
/// told of as it changes. A call that starts elsewhere later shows in the
/// call log, which tells Dart to ask again.
pub async fn ongoing_calls(account: &Arc<Account>) -> Result<Vec<CallSessionData>, HubError> {
    let session = session_of(account)?;
    let now = now();
    let mut rooms: BTreeSet<OwnedRoomId> = session
        .store
        .read(move |tx| tx.rooms_with_call_members(now))
        .await
        .map_err(store_failure)?
        .into_iter()
        .collect();
    rooms.extend(session.calls.own_calls().keys().cloned());
    let mut ongoing = Vec::new();
    let mut watched = session.calls.watched.lock().await;
    for room in rooms {
        let (data, next_change, _) = match current(&session, &room).await {
            Ok(current) => current,
            Err(error) => {
                eprintln!(
                    "meteor: reading the call of {room} failed: {}",
                    error.message
                );
                continue;
            }
        };
        let own_in = matches!(
            data.own.state,
            OwnCallStateData::Joining | OwnCallStateData::Joined
        );
        if data.participants.is_empty() && !own_in {
            continue;
        }
        session.calls.tell(&data);
        watched.insert(
            room,
            Watched {
                data: data.clone(),
                next_change,
            },
        );
        ongoing.push(data);
    }
    Ok(ongoing)
}

/// Works out the calls of the rooms among `rooms` someone asked about and
/// tells of those that read differently now. `None` means all of them.
async fn publish_call_sessions(
    account: &Account,
    session: &Session,
    rooms: Option<&BTreeSet<OwnedRoomId>>,
) {
    let mut watched = session.calls.watched.lock().await;
    let due: Vec<OwnedRoomId> = watched
        .keys()
        .filter(|room_id| rooms.is_none_or(|rooms| rooms.contains(*room_id)))
        .cloned()
        .collect();
    for room_id in due {
        let Some(published) = watched.get_mut(&room_id) else {
            continue;
        };
        match current(session, &room_id).await {
            Ok((data, next_change, _)) => {
                published.next_change = next_change;
                if data != published.data {
                    session.calls.tell(&data);
                    account.emit(AccountEvent::CallSession(data.clone()));
                    published.data = data;
                }
            }
            Err(error) => {
                eprintln!(
                    "meteor: following the call of {room_id} failed: {}",
                    error.message
                );
            }
        }
    }
}

/// Keeps the calls Dart follows current: sticky events arriving, state
/// changing, this device's part changing, and memberships running out.
pub(crate) async fn follow_calls(account: Arc<Account>, session: Arc<Session>) {
    let Some(mut changes) = session
        .calls
        .changes
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .take()
    else {
        return;
    };
    let mut sticky = session.rtc.sticky.changes();
    let mut recoveries = session.sync.subscribe_to_recoveries();
    let mut decrypted = session.security.events_decrypted();
    tell_incoming_calls(&account, &session, None).await;
    loop {
        let next_session_change = {
            let watched = session.calls.watched.lock().await;
            watched
                .values()
                .filter_map(|watched| watched.next_change)
                .min()
        };
        let next_ringing_change = session.calls.ringing.next_change().await;
        let next_change = next_session_change
            .into_iter()
            .chain(next_ringing_change)
            .min();
        let mut rooms = BTreeSet::new();
        let mut all = false;
        tokio::select! {
            decrypted = decrypted.recv() => match decrypted {
                Ok(decrypted) => {
                    rooms.insert(decrypted.room_id);
                }
                Err(RecvError::Lagged(_)) => all = true,
                Err(RecvError::Closed) => return,
            },
            changed = changes.recv() => match changed {
                Some(changed) => rooms.extend(changed),
                None => return,
            },
            room = sticky.recv() => match room {
                Ok(room) => {
                    rooms.insert(room);
                }
                Err(RecvError::Lagged(_)) => all = true,
                Err(RecvError::Closed) => return,
            },
            () = until(next_change) => {
                all = next_session_change == next_change;
                rooms.extend(session.calls.ringing.ringing_rooms().await);
            }
            recovered = recoveries.changed() => match recovered {
                Ok(()) => all = true,
                Err(_) => return,
            },
        }
        while let Ok(changed) = changes.try_recv() {
            rooms.extend(changed);
        }
        loop {
            match sticky.try_recv() {
                Ok(room) => {
                    rooms.insert(room);
                }
                Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_)) => all = true,
                Err(_) => break,
            }
        }
        publish_call_sessions(&account, &session, (!all).then_some(&rooms)).await;
        tell_incoming_calls(&account, &session, (!all).then_some(&rooms)).await;
    }
}

async fn tell_incoming_calls(
    account: &Account,
    session: &Arc<Session>,
    rooms: Option<&BTreeSet<OwnedRoomId>>,
) {
    if let Err(error) = publish_incoming_calls(account, session, rooms).await {
        eprintln!("meteor: following incoming calls failed: {}", error.message);
    }
}

/// Returns at `at`, or never without it.
async fn until(at: Option<MilliSecondsSinceUnixEpoch>) {
    let Some(at) = at else {
        return std::future::pending().await;
    };
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let at = Duration::from_millis(at.0.into());
    tokio::time::sleep(at.saturating_sub(now)).await;
}

fn not_joined() -> HubError {
    HubError::new(ErrorCode::Forbidden, "Calls are only for joined rooms")
}

/// Joins the room's call with `intent`, or changes the intent of the call
/// this device is in. Returns once the membership is out; the call's state
/// follows as `call_session` events.
///
/// The join counts as this device's call from the start, so that hanging up
/// or switching away while it asks the server ends it before anything is
/// published.
pub async fn join_call(
    account: &Arc<Account>,
    room_id: &str,
    intent: CallIntentData,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let mut intent = intent_of(intent);
    let (own_user_id, device_id) = own_device(&session)?;
    if let Err(error) = answer_ringing(&session, &room).await {
        eprintln!(
            "meteor: taking the calls ringing in {room} as answered failed: {}",
            error.message
        );
    }
    let (control, mut controls) = mpsc::unbounded_channel();
    let (media, media_inputs) = mpsc::unbounded_channel();
    {
        let mut own_calls = session.calls.own_calls();
        if let Some(OwnCall {
            control: Some(control),
            ..
        }) = own_calls.get(&room)
        {
            return match control.send(Control::Intent(intent)) {
                Ok(()) => Ok(()),
                Err(_) => Err(HubError::new(
                    ErrorCode::SessionEnded,
                    "The account has ended",
                )),
            };
        }
        own_calls.insert(
            room.clone(),
            OwnCall {
                status: OwnStatus {
                    state: OwnCallStateData::Joining,
                    intent,
                    member_id: None,
                    error: None,
                    ended: None,
                    ring: None,
                },
                control: Some(control.clone()),
                media: Some(media),
            },
        );
    }
    // From here on, so that keys that come while joining wait for it.
    let generation = session.calls.begin_media_keys(&room);
    account.tasks().spawn(
        MediaKeys {
            account: account.clone(),
            session: session.clone(),
            generation,
            room_id: room.clone(),
            own_user_id,
            device_id,
        }
        .run(media_inputs),
    );
    let mut registration = Registration {
        session: &session,
        room_id: &room,
        control: &control,
        handed_over: false,
    };
    session.calls.rooms_changed(BTreeSet::from([room.clone()]));
    let preparing = prepare(&session, &room);
    tokio::pin!(preparing);
    let prepared = loop {
        tokio::select! {
            prepared = &mut preparing => break prepared,
            asked = controls.recv() => match asked {
                Some(Control::Leave(left)) => {
                    drop(registration);
                    let _ = left.send(());
                    return Err(left_before_joining());
                }
                Some(Control::Intent(changed)) => {
                    intent = changed;
                    session.calls.set_status(&room, &control, |status| status.intent = changed);
                }
                Some(Control::MediaConnected(done)) => {
                    let _ = done.send(Err(not_in_call()));
                }
                Some(Control::Lease(lease)) => {
                    let _ = lease.send(None);
                }
                Some(
                    Control::Membership { .. }
                    | Control::LeaveSent { .. }
                    | Control::NewKeyRecipients,
                )
                | None => {}
            },
        }
    };
    let Prepared {
        offer,
        transport,
        own_user_id,
        device_id,
        starting,
        left_behind,
    } = prepared?;
    let (joined, joined_rx) = oneshot::channel();
    let keeper = Keeper {
        session: session.clone(),
        room_id: room.clone(),
        own_user_id,
        device_id,
        intent,
        offer,
        transport,
        control: control.clone(),
        left_behind,
    };
    account.tasks().spawn(keeper.run(controls, joined));
    registration.handed_over = true;
    drop(registration);
    let membership = joined_rx.await.unwrap_or_else(|_| {
        Err(HubError::new(
            ErrorCode::SessionEnded,
            "The account has ended",
        ))
    })?;
    if starting {
        let session = session.clone();
        let room = room.clone();
        let control = control.clone();
        account.tasks().spawn(async move {
            match ring_others(&session, &room, intent, &membership).await {
                Ok(ring) => session
                    .calls
                    .set_status(&room, &control, |status| status.ring = Some(ring)),
                Err(error) => eprintln!(
                    "meteor: ringing the others into the call failed: {}",
                    error.message
                ),
            }
        });
    }
    Ok(())
}

/// A join that hasn't reached its keeper yet, which is forgotten if it
/// never does.
struct Registration<'a> {
    session: &'a Session,
    room_id: &'a RoomId,
    control: &'a mpsc::UnboundedSender<Control>,
    handed_over: bool,
}

impl Drop for Registration<'_> {
    fn drop(&mut self) {
        if !self.handed_over {
            self.session.calls.deregister(self.room_id, self.control);
        }
    }
}

/// What a join needs to know before it publishes anything.
struct Prepared {
    offer: Offer,
    transport: LiveKitTransport,
    own_user_id: ruma::OwnedUserId,
    device_id: String,
    /// Nobody else is in the call, so joining starts it.
    starting: bool,
    /// The sticky memberships of this device in the call.
    left_behind: Vec<String>,
}

async fn prepare(session: &Arc<Session>, room: &RoomId) -> Result<Prepared, HubError> {
    let membership = session
        .rooms
        .membership(room.to_owned())
        .await
        .map_err(store_failure)?;
    if membership != Some(MembershipState::Join) {
        return Err(not_joined());
    }
    let offer = ask_offer(session)
        .await
        .map_err(|error| error.to_hub("Failed to ask the server about calls"))?;
    let Some(transport) = offer.transport.clone() else {
        return Err(HubError::new(
            ErrorCode::Unsupported,
            "The homeserver names no SFU for calls",
        ));
    };
    let (_, _, call) = current(session, room).await?;
    let (own_user_id, device_id) = own_device(session)?;
    let own = OwnDevice {
        user_id: &own_user_id,
        device_id: &device_id,
    };
    let starting = !call.is_ongoing(own) && !answers_pushed_ring(session, room);
    let left_behind = sticky_left_behind(&call.members.members, own, None);
    if !call.slot.allows_joining(!starting) {
        return Err(HubError::new(
            ErrorCode::Forbidden,
            "The room is not open for calls",
        ));
    }
    if !call.may_publish(session.calls.capabilities()) {
        return Err(HubError::new(
            ErrorCode::Forbidden,
            "The power levels don't allow joining calls in this room",
        ));
    }
    session
        .calls
        .watched
        .lock()
        .await
        .entry(room.to_owned())
        .or_insert_with(|| Watched {
            data: placeholder(room),
            next_change: None,
        });
    Ok(Prepared {
        starting,
        left_behind,
        offer,
        transport,
        own_user_id,
        device_id,
    })
}

/// Never equal to what is worked out, so that the first data is told.
fn placeholder(room_id: &RoomId) -> CallSessionData {
    CallSessionData {
        room_id: room_id.to_string(),
        slot: meteor_dto::CallSlotData {
            status: meteor_dto::CallSlotStatusData::Absent,
            can_open: false,
        },
        media_encrypted: false,
        participants: Vec::new(),
        own: meteor_dto::OwnCallData {
            state: OwnCallStateData::Idle,
            intent: None,
            member_id: Some(String::new()),
            error_code: None,
            end_reason: None,
        },
        can_join: false,
        membership: meteor_dto::CallMembershipData {
            may_publish: false,
            members_may_publish: false,
            can_open_to_members: false,
        },
        capabilities: None,
        ring: None,
    }
}

/// Leaves the room's call, and returns once the leave is out.
pub async fn leave_call(account: &Arc<Account>, room_id: &str) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    leave(&session, &room).await;
    Ok(())
}

async fn leave(session: &Session, room_id: &RoomId) {
    let control = {
        let mut own = session.calls.own_calls();
        match own.get(room_id).map(|call| call.control.clone()) {
            Some(Some(control)) => control,
            Some(None) => {
                own.remove(room_id);
                drop(own);
                session
                    .calls
                    .rooms_changed(BTreeSet::from([room_id.to_owned()]));
                return;
            }
            None => return,
        }
    };
    let (left, left_rx) = oneshot::channel();
    if control.send(Control::Leave(left)).is_ok() {
        // A keeper that is gone left nothing behind but its delayed leave.
        let _ = left_rx.await;
    }
}

/// Leaves every call of the account, as quitting, logging out and switching
/// away do.
pub async fn leave_all_calls(session: &Session) {
    let rooms: Vec<OwnedRoomId> = session.calls.own_calls().keys().cloned().collect();
    futures_util::future::join_all(rooms.iter().map(|room_id| leave(session, room_id))).await;
}

/// Opens the room for calls, and lets every member write call memberships.
/// Only those whose power level allows sending the slot can open it, by
/// default the admins and moderators; and only those who may change the
/// power levels let members in, by default the admins. Either is done that
/// the user may and that the room still needs.
pub async fn open_call_slot(
    account: &Arc<Account>,
    room_id: &str,
) -> Result<CallSlotOpenedData, HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let (_, _, call) = current(&session, &room).await?;
    let capabilities = session.calls.capabilities();
    let opens_slot = call.may_open_slot;
    let opens_to_members = call.may_open_to_members;
    let members_may_publish = call.members_may_publish(capabilities);
    if !opens_slot && !opens_to_members && !(call.slot.allows_joining(false) && members_may_publish)
    {
        return Err(HubError::new(
            ErrorCode::Forbidden,
            "The power levels don't allow opening this room for calls",
        ));
    }
    if opens_slot {
        send_state(
            &session,
            &room,
            super::calls_view::slot_event_type(),
            CALL_SLOT_ID,
            open_slot_content(call.room_encrypted),
        )
        .await
        .map_err(|error| error.to_hub("Failed to open the room for calls"))?;
    }
    let opened = match call.power_levels.as_ref().and_then(opened_to_members) {
        Some(opened) if opens_to_members => {
            send_state(
                &session,
                &room,
                StateEventType::RoomPowerLevels,
                "",
                Value::Object(opened),
            )
            .await
            .map_err(|error| error.to_hub("Failed to let members join calls"))?;
            true
        }
        _ => false,
    };
    session.calls.rooms_changed(BTreeSet::from([room]));
    Ok(CallSlotOpenedData {
        members_may_publish: members_may_publish || opened,
    })
}

/// A token for the SFU this device is in the room's call on.
pub async fn call_livekit_token(
    account: &Arc<Account>,
    room_id: &str,
) -> Result<CallTokenData, HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let lease = own_lease(&session, &room).await?;
    let token = session
        .rtc
        .livekit
        .token(TokenRequest {
            transport: &lease.transport,
            room_id: &room,
            slot_id: CALL_SLOT_ID,
            member_id: &lease.member_id,
            server_name: None,
            role: SfuRole::Publisher,
        })
        .await
        .map_err(livekit_failure)?;
    Ok(CallTokenData {
        url: token.url,
        jwt: token.jwt,
        identity: token.claims.identity,
        livekit_room: token.claims.room,
    })
}

/// The media keys of the room's call this device knows now; later ones
/// arrive as `call_media_key` events. Empty unless this device is in the
/// call, and in calls of unencrypted rooms.
pub async fn call_media_keys(
    account: &Arc<Account>,
    room_id: &str,
) -> Result<Vec<CallMediaKeyData>, HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    Ok(session
        .calls
        .media_keys()
        .get(&room)
        .map(|(_, keys)| keys.clone())
        .unwrap_or_default())
}

/// The media of the room's call connected to the SFU, which can take over
/// the delayed leave from here on.
pub async fn call_media_connected(account: &Arc<Account>, room_id: &str) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let control = session
        .calls
        .own_calls()
        .get(&room)
        .and_then(|call| call.control.clone())
        .ok_or_else(not_in_call)?;
    let (done, done_rx) = oneshot::channel();
    control
        .send(Control::MediaConnected(done))
        .map_err(|_| not_in_call())?;
    done_rx.await.unwrap_or_else(|_| Err(not_in_call()))
}

async fn own_lease(session: &Session, room_id: &RoomId) -> Result<Lease, HubError> {
    let control = session
        .calls
        .own_calls()
        .get(room_id)
        .and_then(|call| call.control.clone())
        .ok_or_else(not_in_call)?;
    let (lease, lease_rx) = oneshot::channel();
    control
        .send(Control::Lease(lease))
        .map_err(|_| not_in_call())?;
    lease_rx.await.ok().flatten().ok_or_else(not_in_call)
}

fn not_in_call() -> HubError {
    HubError::new(ErrorCode::NotFound, "This device is not in the room's call")
}

pub(crate) fn livekit_failure(error: LiveKitError) -> HubError {
    match error {
        LiveKitError::Net(error) => error.to_hub("Failed to reach the SFU"),
        LiveKitError::Unsupported => {
            HubError::new(ErrorCode::Unsupported, "The server offers no SFU access")
        }
        other => HubError::new(ErrorCode::Server, other.to_string()),
    }
}

#[cfg(test)]
#[path = "calls_tests.rs"]
mod tests;

/// Tells the calls this device is in of new devices of their rooms' members,
/// for as long as the account runs. On a task of its own, as the stream of the
/// machine drops what isn't read in time.
pub(crate) async fn follow_new_devices(session: Arc<Session>) {
    let crypto = &session.crypto;
    let mut rebuilds = crypto.rebuilds();
    let mut changes = crypto.machine().store().identities_stream_raw().boxed();
    loop {
        let change = tokio::select! {
            change = changes.next() => change,
            rebuilt = rebuilds.changed() => {
                if rebuilt.is_err() {
                    return;
                }
                changes = crypto.machine().store().identities_stream_raw().boxed();
                continue;
            }
        };
        // A machine that was replaced ends its stream, which can be the first
        // thing heard of that.
        let Some((_, devices)) = change else {
            changes = crypto.machine().store().identities_stream_raw().boxed();
            continue;
        };
        let mut owners: BTreeSet<OwnedUserId> = devices
            .new
            .iter()
            .map(|device| device.user_id().to_owned())
            .collect();
        while let Some(Some((_, devices))) = changes.next().now_or_never() {
            owners.extend(devices.new.iter().map(|device| device.user_id().to_owned()));
        }
        if !owners.is_empty() {
            tell_rooms_of(&session, owners).await;
        }
    }
}

async fn tell_rooms_of(session: &Session, owners: BTreeSet<OwnedUserId>) {
    let rooms = session.calls.rooms_with_keepers();
    if rooms.is_empty() {
        return;
    }
    let reached = session
        .store
        .read(move |tx| {
            let mut reached = Vec::new();
            for room_id in rooms {
                for owner in &owners {
                    let membership = tx.member(&room_id, owner)?.map(|member| member.membership);
                    if matches!(
                        membership,
                        Some(MembershipState::Join | MembershipState::Invite)
                    ) {
                        reached.push(room_id);
                        break;
                    }
                }
            }
            Ok(reached)
        })
        .await;
    match reached {
        Ok(reached) => {
            for room_id in reached {
                session.calls.new_key_recipients(&room_id);
            }
        }
        Err(error) => eprintln!("meteor: reading who is in a call's room failed: {error}"),
    }
}
