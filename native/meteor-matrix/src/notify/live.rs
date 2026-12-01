//! Telling of what sync brings, event by event, for the account the app
//! shows: the app's own notifications while it is open. What is told of goes
//! out with all that shows of it, so that the app only presents it.
//!
//! Whether an event is unread and notifies is not worked out here. The walk
//! that counts a room's unread events says it ([`UnreadRoom::walk`]): the
//! account's rules, receipts, the echo of what the user just read, their own
//! messages, threads, the ignore list and redactions count for a
//! notification exactly as they do for the room's badge. This only picks
//! among the events it is asked about:
//!
//! - An event is asked about once it is new to the store, in a room the user
//!   was in before the response that brought it. The history a room comes
//!   with when it is joined is not news, nor is what paging back finds.
//! - Of the events asked about in a room, the newest that is unread and
//!   notifies is told of, and all before it are settled with it. A response
//!   that brings many events thus tells of one, and a sync that catches up
//!   tells of every room once at most.
//! - While a newer event waits for its key nothing older is told of: the
//!   newest decides, as soon as it reads or its wait is over
//!   ([`News::Waited`]). One whose wait ended without the key is told of as
//!   unreadable if the rules notify for it as it is, and stays asked about
//!   otherwise, as its key may show it to mention the user.
//! - What can be read and does not notify by the rules and the device's
//!   switches at that moment is settled, and so is everything while
//!   notifications are switched off: a switch flipped or a rule changed
//!   later brings nothing up again.
//! - A room the user followed to its new version tells of nothing, like any
//!   room the room list has no row for.
//!
//! Whether an event was told of by another way already, such as a push, is
//! for whoever shows it to find out with the event's mark ([`super::told`]),
//! right before showing. The app being in front, or showing the event's room,
//! is the app's to know at that moment, so it holds that back itself. What
//! is told of may be read or switched off by the time the app gets to it,
//! which it asks [`standing`] about before it shows anything.
//!
//! The event told of last in a room is remembered, for what comes after: a
//! key that makes it readable, a call that starts or stops ringing. A
//! redaction is passed on for whatever it takes away, told of here or not:
//! the system may show a notification of it from a push or an earlier run.

use super::{
    NotificationSettings,
    avatar::kept_avatar,
    conclude,
    resolve::{Pushed, Way, is_call_notification, shown},
};
use crate::accounts::{Account, AccountEvent};
use crate::crypto::pause;
use crate::ops::ringing_worked_out;
use crate::rooms::{RoomsModel, UnreadRoom, event_log::is_undecrypted, unread::Counted};
use crate::runtime::Session;
use meteor_dto::{
    MessagePreviewData, NotificationActionData, NotificationNewsData, PushNotificationData,
    PushNotificationStatus,
};
use meteor_rules::verdict::Role;
use meteor_store::{StoreError, StoredEvent};
use ruma::{EventId, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId};
use std::{
    collections::{BTreeMap, VecDeque},
    ops::ControlFlow,
    path::PathBuf,
    sync::Arc,
};
use tokio::sync::{broadcast::error::RecvError, mpsc};

/// How many events of a room are asked about at a time. More than these
/// only pile up where they come without their keys and the rules don't
/// notify for what can't be read; the oldest are then let go.
const ASKED_PER_ROOM: usize = 64;
/// How far back from a room's newest event the events asked about are
/// looked for.
const WALK_DEPTH: usize = 512;

/// What a response did to a room's timeline.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Arrival {
    pub(crate) room_id: OwnedRoomId,
    /// New to the timeline, oldest first.
    pub(crate) event_ids: Vec<OwnedEventId>,
    /// Those of them that lack their key, which the session still expects.
    pub(crate) waiting: Vec<OwnedEventId>,
    /// Events a redaction took away.
    pub(crate) taken_back: Vec<OwnedEventId>,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum News {
    Arrived(Arrival),
    /// The wait for the keys of these events is over, whether they came.
    Waited(OwnedRoomId, Vec<OwnedEventId>),
}

/// Where the timelines tell of what arrived, in the order it did.
pub(crate) struct Arrivals {
    sender: mpsc::UnboundedSender<News>,
    receiver: std::sync::Mutex<Option<mpsc::UnboundedReceiver<News>>>,
}

impl Default for Arrivals {
    fn default() -> Self {
        let (sender, receiver) = mpsc::unbounded_channel();
        Self {
            sender,
            receiver: std::sync::Mutex::new(Some(receiver)),
        }
    }
}

impl Arrivals {
    pub(crate) fn tell(&self, arrival: Arrival) {
        if !arrival.event_ids.is_empty() || !arrival.taken_back.is_empty() {
            // Nobody listening means the account is going away.
            let _ = self.sender.send(News::Arrived(arrival));
        }
    }

    pub(crate) fn waited(&self, room_id: &RoomId, event_ids: Vec<OwnedEventId>) {
        let _ = self
            .sender
            .send(News::Waited(room_id.to_owned(), event_ids));
    }

    /// For the one who tells of them.
    pub(crate) fn take(&self) -> Option<mpsc::UnboundedReceiver<News>> {
        self.receiver
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
}

/// An event that is asked about.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Asked {
    event_id: OwnedEventId,
    /// The session still expects its key.
    waits: bool,
}

/// The event of a room that was told of last.
struct Standing {
    event_id: OwnedEventId,
    /// As it went out.
    told: PushNotificationData,
}

#[derive(Default)]
struct Watched {
    /// Oldest first, as they arrived.
    asked: VecDeque<Asked>,
    standing: Option<Standing>,
}

/// Runs until the account ends.
pub async fn keep_telling(account: Arc<Account>, session: Arc<Session>) {
    let Some(mut arrivals) = session.timelines.arrivals().take() else {
        return;
    };
    let mut decrypted = session.security.events_decrypted();
    let mut rings = ringing_worked_out(&session);
    let mut teller = Teller {
        account,
        session,
        rooms: BTreeMap::new(),
    };
    loop {
        // In this order, so that a key that came before a response is known
        // to have come by the time the response is looked at.
        tokio::select! {
            biased;
            news = decrypted.recv() => match news {
                Ok(news) => teller.decrypted(&news.room_id, &news.event_ids).await,
                Err(RecvError::Lagged(_)) => teller.look_again_at_everything().await,
                Err(RecvError::Closed) => return,
            },
            news = arrivals.recv() => match news {
                Some(news) => teller.take(news).await,
                None => return,
            },
            changed = rings.changed() => {
                if changed.is_err() {
                    return;
                }
                teller.rings_changed().await;
            }
        }
    }
}

struct Teller {
    account: Arc<Account>,
    session: Arc<Session>,
    rooms: BTreeMap<OwnedRoomId, Watched>,
}

/// What an event is judged with besides what the store says of it.
#[derive(Clone)]
struct Judge {
    rooms: Arc<RoomsModel>,
    settings: NotificationSettings,
    app_dir: Option<PathBuf>,
}

/// What a look at an event came to.
enum Judged {
    Shows(Box<PushNotificationData>),
    Nothing,
    /// The room list has no row for the room.
    RoomUnlisted,
}

/// What became of the events asked about in a room.
enum Looked {
    /// The newest of them waits for its key, and with it all the others.
    Held,
    RoomUnlisted,
    Settled {
        /// What stays asked about.
        asked: VecDeque<Asked>,
        tell: Option<Box<PushNotificationData>>,
    },
}

impl Judge {
    fn of(account: &Account, session: &Arc<Session>) -> Self {
        let app_dir = account.dir().app_dir().map(ToOwned::to_owned);
        let settings = settings_of(account);
        Self {
            rooms: session.rooms.clone(),
            settings,
            app_dir,
        }
    }

    /// The rules' verdict where `counted` is an unread event of the room's
    /// main timeline that the rules and the device's switches notify for.
    fn notifies(&self, counted: &Counted) -> Option<crate::rooms::push::Verdict> {
        let verdict = counted.verdict?;
        let reading = &counted.reading;
        let stands = reading.role == Role::Own && !reading.redacted;
        let settings = &self.settings;
        let wanted = settings.notifications_enabled
            && verdict.notifies
            && (verdict.highlights || !settings.notify_mentions_only);
        (stands && wanted).then_some(verdict)
    }

    fn judge(
        &self,
        room: &UnreadRoom<'_>,
        event: &StoredEvent,
        counted: &Counted,
    ) -> Result<Judged, StoreError> {
        let Some(verdict) = self.notifies(counted) else {
            return Ok(Judged::Nothing);
        };
        let Some(facts) = room.notified(event, verdict)? else {
            return Ok(Judged::RoomUnlisted);
        };
        if facts.room.is_outdated_version {
            return Ok(Judged::RoomUnlisted);
        }
        let ringing = match is_call_notification(event) {
            true => room.ringing(event)?,
            false => None,
        };
        let pushed = Pushed {
            room_id: event.room_id.clone(),
            event_id: event.event_id.clone(),
        };
        let data = match shown(&self.rooms, &pushed, event, facts, ringing, Way::Sync) {
            Ok(data) => conclude(data, &self.settings),
            Err(error) => {
                eprintln!("meteor: wording an event to tell of failed: {error}");
                return Ok(Judged::Nothing);
            }
        };
        if data.status != PushNotificationStatus::Event {
            return Ok(Judged::Nothing);
        }
        Ok(Judged::Shows(Box::new(self.with_kept_avatars(data))))
    }

    /// Only the pictures that are there already: fetching one is for the app
    /// to ask for once it shows the notification.
    fn with_kept_avatars(&self, mut data: PushNotificationData) -> PushNotificationData {
        let Some(app_dir) = &self.app_dir else {
            return data;
        };
        let kept = |url: &Option<String>| {
            let url = url.as_deref().filter(|url| !url.is_empty())?;
            Some(kept_avatar(app_dir, url)?.to_string_lossy().into_owned())
        };
        data.room_avatar_path = kept(&data.room_avatar_url);
        data.sender_avatar_path = kept(&data.sender_avatar_url);
        data
    }

    /// Picks what to tell of among `asked`, see the module's introduction.
    fn look(&self, room: &UnreadRoom<'_>, asked: &VecDeque<Asked>) -> Result<Looked, StoreError> {
        if !self.settings.notifications_enabled {
            // No key changes what the switch says, so none is waited for.
            return Ok(Looked::Settled {
                asked: VecDeque::new(),
                tell: None,
            });
        }
        let mut kept = VecDeque::new();
        let (mut visited, mut met) = (0, 0);
        let mut failed = None;
        let found = room.walk(|event, counted| {
            visited += 1;
            let Some(asked_of) = asked.iter().find(|asked| asked.event_id == event.event_id) else {
                return match visited < WALK_DEPTH {
                    true => ControlFlow::Continue(()),
                    false => ControlFlow::Break(None),
                };
            };
            met += 1;
            let unreadable = is_undecrypted(event);
            if unreadable && asked_of.waits {
                return ControlFlow::Break(Some(Looked::Held));
            }
            match self.judge(room, event, &counted) {
                Ok(Judged::Shows(data)) => {
                    return ControlFlow::Break(Some(Looked::Settled {
                        asked: VecDeque::new(),
                        tell: Some(data),
                    }));
                }
                Ok(Judged::RoomUnlisted) => return ControlFlow::Break(Some(Looked::RoomUnlisted)),
                Ok(Judged::Nothing) => {}
                Err(error) => {
                    failed = Some(error);
                    return ControlFlow::Break(None);
                }
            }
            if unreadable {
                kept.push_front(asked_of.clone());
            }
            match met < asked.len() && visited < WALK_DEPTH {
                true => ControlFlow::Continue(()),
                false => ControlFlow::Break(None),
            }
        })?;
        if let Some(error) = failed {
            return Err(error);
        }
        Ok(match found.flatten() {
            Some(Looked::Settled { tell, .. }) => Looked::Settled { asked: kept, tell },
            Some(looked) => looked,
            None => Looked::Settled {
                asked: kept,
                tell: None,
            },
        })
    }

    /// `None` once `event_id` is read, or no longer where the walk gets to.
    fn look_at_one(
        &self,
        room: &UnreadRoom<'_>,
        event_id: &EventId,
    ) -> Result<Option<Judged>, StoreError> {
        let mut visited = 0;
        let mut failed = None;
        let found = room.walk(|event, counted| {
            visited += 1;
            if event.event_id != event_id {
                return match visited < WALK_DEPTH {
                    true => ControlFlow::Continue(()),
                    false => ControlFlow::Break(None),
                };
            }
            match self.judge(room, event, &counted) {
                Ok(judged) => ControlFlow::Break(Some(judged)),
                Err(error) => {
                    failed = Some(error);
                    ControlFlow::Break(None)
                }
            }
        })?;
        match failed {
            Some(error) => Err(error),
            None => Ok(found.flatten()),
        }
    }
}

/// The switches as the app last told them, and the rest as its file has it.
fn settings_of(account: &Account) -> NotificationSettings {
    let settings = account
        .dir()
        .app_dir()
        .map(NotificationSettings::load)
        .unwrap_or_default();
    settings.with_switches(account.settings().notification_switches())
}

/// What there is to tell of the event right now, for the app to ask right
/// before it shows what [`keep_telling`] told it of: the event may be read
/// by then, taken back, in a room the user left, or switched off.
/// [`PushNotificationStatus::FilteredOut`] where nothing is to show.
pub async fn standing(
    account: &Account,
    session: &Arc<Session>,
    room_id: &RoomId,
    event_id: &EventId,
) -> PushNotificationData {
    let nothing = |status| PushNotificationData::empty(status, room_id, event_id);
    let judge = Judge::of(account, session);
    let event = event_id.to_owned();
    let looked = session
        .rooms
        .look_at_unread(room_id.to_owned(), move |room| {
            judge.look_at_one(room, &event)
        })
        .await;
    match looked {
        Ok(Some(Some(Judged::Shows(data)))) => *data,
        Ok(Some(_)) => nothing(PushNotificationStatus::FilteredOut),
        Ok(None) => nothing(PushNotificationStatus::NotFound),
        Err(error) => PushNotificationData::failed(room_id, event_id, error.to_string()),
    }
}

/// What looking at `event_ids`, which just arrived readable in the room,
/// tells of, by the app's defaults: for tests that count what a look costs.
#[cfg(test)]
pub(crate) async fn told_of(
    rooms: &Arc<RoomsModel>,
    room_id: &RoomId,
    event_ids: Vec<OwnedEventId>,
) -> Result<Option<OwnedEventId>, StoreError> {
    let judge = Judge {
        rooms: rooms.clone(),
        settings: NotificationSettings::default(),
        app_dir: None,
    };
    let mut asked = VecDeque::new();
    ask_about(&mut asked, event_ids, &[]);
    let looked = rooms
        .look_at_unread(room_id.to_owned(), move |room| judge.look(room, &asked))
        .await?;
    Ok(match looked {
        Some(Looked::Settled { tell, .. }) => tell.map(|data| event_id_of(&data)),
        _ => None,
    })
}

/// Adds what arrived to what is asked about, of which the oldest go where
/// that makes too many.
fn ask_about(asked: &mut VecDeque<Asked>, event_ids: Vec<OwnedEventId>, waiting: &[OwnedEventId]) {
    for event_id in event_ids {
        let waits = waiting.contains(&event_id);
        asked.push_back(Asked { event_id, waits });
    }
    while asked.len() > ASKED_PER_ROOM {
        asked.pop_front();
    }
}

impl Teller {
    async fn take(&mut self, news: News) {
        // Only the account in front has anyone to show what it tells of: one
        // behind it neither reads its rooms for that nor keeps anything to
        // tell of for when it comes to the front.
        let in_front = self.account.is_in_front();
        if !in_front {
            self.rooms.clear();
        }
        match news {
            News::Arrived(arrival) => {
                let room_id = arrival.room_id.clone();
                if in_front {
                    self.arrived(arrival).await;
                }
                pause::at_of("notify.live.looked", || room_id.to_string()).await;
            }
            News::Waited(room_id, event_ids) => {
                if let Some(watched) = self.rooms.get_mut(&room_id) {
                    for asked in &mut watched.asked {
                        asked.waits &= !event_ids.contains(&asked.event_id);
                    }
                }
                self.look(&room_id).await;
                pause::at_of("notify.live.waited", || room_id.to_string()).await;
            }
        }
    }

    async fn arrived(&mut self, arrival: Arrival) {
        let Arrival {
            room_id,
            event_ids,
            waiting,
            taken_back,
        } = arrival;
        self.take_back(&room_id, taken_back).await;
        if event_ids.is_empty() {
            return;
        }
        let watched = self.rooms.entry(room_id.clone()).or_default();
        ask_about(&mut watched.asked, event_ids, &waiting);
        self.look(&room_id).await;
    }

    async fn look(&mut self, room_id: &OwnedRoomId) {
        let asked = match self.rooms.get(room_id) {
            Some(watched) if !watched.asked.is_empty() => watched.asked.clone(),
            _ => return,
        };
        let judge = Judge::of(&self.account, &self.session);
        let looked = self
            .session
            .rooms
            .look_at_unread(room_id.clone(), move |room| judge.look(room, &asked))
            .await;
        match looked {
            Ok(Some(Looked::Held)) => {}
            Ok(Some(Looked::Settled { asked, tell })) => {
                let watched = self.rooms.entry(room_id.clone()).or_default();
                watched.asked = asked;
                if let Some(data) = tell {
                    watched.standing = Some(Standing {
                        event_id: event_id_of(&data),
                        told: (*data).clone(),
                    });
                    self.emit(NotificationActionData::Tell, *data);
                }
            }
            Ok(None | Some(Looked::RoomUnlisted)) => {
                self.rooms.remove(room_id);
            }
            // Asked about again with what comes next.
            Err(error) => eprintln!("meteor: looking for events to tell of failed: {error}"),
        }
    }

    fn emit(&self, action: NotificationActionData, notification: PushNotificationData) {
        self.account
            .emit(AccountEvent::Notification(Box::new(NotificationNewsData {
                action,
                notification,
            })));
    }

    async fn decrypted(&mut self, room_id: &RoomId, event_ids: &[OwnedEventId]) {
        let Some(watched) = self.rooms.get(room_id) else {
            return;
        };
        let asked = watched
            .asked
            .iter()
            .any(|asked| event_ids.contains(&asked.event_id));
        if asked {
            self.look(&room_id.to_owned()).await;
        }
        let stands = self.rooms.get(room_id).is_some_and(|watched| {
            let standing = watched.standing.as_ref();
            standing.is_some_and(|standing| event_ids.contains(&standing.event_id))
        });
        if stands {
            self.look_again(room_id).await;
        }
    }

    /// Reads what was told of the room again, and says what changed of it.
    /// Nothing more is known of an event that still can't be read, or can't
    /// be looked at: what was told of it stays. One the user read by now is
    /// let go of, as nothing shows of it any more.
    async fn look_again(&mut self, room_id: &RoomId) {
        let Some(standing) = self
            .rooms
            .get(room_id)
            .and_then(|room| room.standing.as_ref())
        else {
            return;
        };
        let event_id = standing.event_id.clone();
        let judge = Judge::of(&self.account, &self.session);
        let looked = self
            .session
            .rooms
            .look_at_unread(room_id.to_owned(), {
                let event_id = event_id.clone();
                move |room| judge.look_at_one(room, &event_id)
            })
            .await;
        let Some(watched) = self.rooms.get_mut(room_id) else {
            return;
        };
        let standing = match &mut watched.standing {
            Some(standing) if standing.event_id == event_id => standing,
            _ => return,
        };
        match looked {
            Ok(Some(Some(Judged::Shows(mut data)))) => {
                let told = &standing.told;
                if data.is_unreadable && !told.is_unreadable {
                    return;
                }
                let same = data.body == told.body
                    && data.is_unreadable == told.is_unreadable
                    && data.ringing.as_ref().map(|call| call.kind)
                        == told.ringing.as_ref().map(|call| call.kind);
                if same {
                    return;
                }
                data.room_avatar_path = told.room_avatar_path.clone();
                data.sender_avatar_path = told.sender_avatar_path.clone();
                standing.told = (*data).clone();
                self.emit(NotificationActionData::Replace, *data);
            }
            Ok(Some(Some(Judged::Nothing))) => {
                if let Some(standing) = watched.standing.take() {
                    self.emit(NotificationActionData::Withdraw, standing.told);
                }
            }
            Ok(None | Some(None | Some(Judged::RoomUnlisted))) => watched.standing = None,
            Err(error) => eprintln!("meteor: looking at an event told of failed: {error}"),
        }
    }

    /// Passes on that the events were redacted, for whatever shows of them.
    async fn take_back(&mut self, room_id: &OwnedRoomId, event_ids: Vec<OwnedEventId>) {
        if event_ids.is_empty() {
            return;
        }
        let mut stood = None;
        if let Some(watched) = self.rooms.get_mut(room_id) {
            watched
                .asked
                .retain(|asked| !event_ids.contains(&asked.event_id));
            let stands = |standing: &Standing| event_ids.contains(&standing.event_id);
            if watched.standing.as_ref().is_some_and(stands) {
                stood = watched.standing.take();
            }
        }
        let own_user = self.session.rooms.own_user_id().to_owned();
        let room = room_id.clone();
        let read = self.session.store.read(move |tx| {
            let mut redacted = Vec::new();
            for event_id in &event_ids {
                redacted.extend(tx.event(&room, event_id)?);
            }
            Ok(redacted)
        });
        let redacted = match read.await {
            Ok(redacted) => redacted,
            Err(error) => {
                eprintln!("meteor: reading redacted events failed: {error}");
                return;
            }
        };
        for event in redacted {
            if let Some(gone) = taken_back(&event, &own_user, stood.as_ref()) {
                self.emit(NotificationActionData::Withdraw, gone);
            }
        }
    }

    /// A call that starts or stops ringing reads differently to whoever has
    /// alerts of its own for calls, in place of what was told of it.
    async fn rings_changed(&mut self) {
        let calls: Vec<OwnedRoomId> = self
            .rooms
            .iter()
            .filter(|(_, watched)| {
                let standing = watched.standing.as_ref();
                standing.is_some_and(|standing| tells_of_a_call(&standing.told))
            })
            .map(|(room_id, _)| room_id.clone())
            .collect();
        for room_id in calls {
            self.look_again(&room_id).await;
        }
    }

    async fn look_again_at_everything(&mut self) {
        let rooms: Vec<OwnedRoomId> = self.rooms.keys().cloned().collect();
        for room_id in rooms {
            self.look(&room_id).await;
            self.look_again(&room_id).await;
        }
    }
}

fn event_id_of(data: &PushNotificationData) -> OwnedEventId {
    // What told of an event names it as the store does.
    OwnedEventId::try_from(data.event_id.as_str())
        .unwrap_or_else(|_| ruma::owned_event_id!("$unknown"))
}

/// What says that `event` is gone, with what a notification of it is found
/// by: who sent it and when. Nothing for an event of the user's own, which
/// nothing ever told of.
fn taken_back(
    event: &StoredEvent,
    own_user: &OwnedUserId,
    stood: Option<&Standing>,
) -> Option<PushNotificationData> {
    if event.sender == *own_user {
        return None;
    }
    if let Some(stood) = stood.filter(|stood| stood.event_id == event.event_id) {
        return Some(stood.told.clone());
    }
    Some(PushNotificationData {
        sender_id: Some(event.sender.to_string()),
        timestamp_millis: Some(event.ts.get().into()),
        ..PushNotificationData::empty(
            PushNotificationStatus::Redacted,
            &event.room_id,
            &event.event_id,
        )
    })
}

fn tells_of_a_call(told: &PushNotificationData) -> bool {
    told.ringing.is_some()
        || matches!(
            told.preview,
            Some(MessagePreviewData::Call { .. } | MessagePreviewData::IncomingCall)
        )
}
