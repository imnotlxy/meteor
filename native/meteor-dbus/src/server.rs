//! Desktop notifications over `org.freedesktop.Notifications`, one per room,
//! each with a button to mark the room as read and, on a server declaring
//! `inline-reply`, a field to reply to it; and one per ringing call, with
//! buttons to answer and decline it.
//!
//! Nothing here fails when notifications cannot be shown. Without a session
//! bus or a notification server each attempt is simply dropped, and one that
//! appears later is used from then on, see [`crate::link`].
//!
//! The server's answers are never needed to move on. [`Notifications::close`]
//! and [`Notifications::close_all`] take effect locally at once, so signing
//! out or quitting does not wait for a server that hangs or a bus that went
//! away with a call on it. Only a room's next notification waits for its
//! previous one, whose ID it replaces.
//!
//! Every change of what is to be shown happens in one step under the lock of
//! the state: a notification is put behind the one on its way, among those
//! waiting for the connection, or given a token to go out under. Whatever
//! goes out later, once connected or once the answer before it is in, gets
//! its token in that same step, and a close takes the token away in its own,
//! so a notification closed before its `Notify` went out never goes. The
//! `*_now` methods take that step before they return, for a caller that has
//! to order it with changes of its own.
//!
//! The notifications of calls, which never expire, are written down in the
//! record while they are up, by their server and ID, and those an earlier run
//! left are taken back on connecting to the same server.

use crate::{
    APP_ID, APP_NAME, Bus, CallLabels, CallPress, CallPressed, Image, NotifiedCall, Record,
    link::{Link, Peer},
    record::Leftovers,
    wire,
};
use futures_util::{
    FutureExt,
    future::{BoxFuture, Shared},
};
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};
use tokio_util::sync::CancellationToken;
use zbus::{Connection, Message, Variant};

pub const SERVER: &str = "org.freedesktop.Notifications";
pub const SERVER_PATH: &str = "/org/freedesktop/Notifications";
pub const MESSAGE_CATEGORY: &str = "im.received";
const CALL_CATEGORY: &str = "call.incoming";
const OPEN_ACTION: &str = "default";
const MARK_READ_ACTION: &str = "mark-read";
const ANSWER_ACTION: &str = "call-accept";
const DECLINE_ACTION: &str = "call-decline";
const CRITICAL_URGENCY: u8 = 2;
const NEVER_EXPIRES: i32 = 0;
pub const SERVER_DEFAULT_TIMEOUT: i32 = -1;
const INLINE_REPLY: &str = "inline-reply";
const CLOSED_BY_USER: u32 = 2;

/// The words on a room's notification.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RoomLabels {
    pub open: String,
    pub mark_read: String,
    pub reply: String,
    pub reply_placeholder: String,
}

/// What the user did with a notification.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    Opened {
        room_id: String,
    },
    MarkedRead {
        room_id: String,
    },
    Replied {
        room_id: String,
        text: String,
    },
    /// The user closed the notification without doing anything with it.
    Dismissed {
        room_id: String,
    },
    Call(CallPressed),
}

/// Rooms and calls each have a notification of their own.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
enum Key {
    Room(String),
    Call(String),
}

/// What was asked to be shown: a room's, with its labels, or a call's.
#[derive(Clone)]
struct Shown {
    key: Key,
    call: Option<NotifiedCall>,
    title: String,
    body: String,
    room_labels: Option<RoomLabels>,
    call_labels: Option<CallLabels>,
    image: Option<Image>,
    silently: bool,
}

/// A `Notify` call on its way, or given its token to go out next.
struct Sending {
    token: u64,
    /// The latest notification waiting for this call's ID.
    next: Option<Shown>,
    /// Ends once the call is no longer on its way, answered or not.
    ended: CancellationToken,
}

impl Drop for Sending {
    fn drop(&mut self) {
        self.ended.cancel();
    }
}

type Capabilities = Shared<BoxFuture<'static, Option<Arc<HashSet<String>>>>>;

#[derive(Default)]
struct State {
    /// The bus name of the running server, the only one whose signals count.
    server_owner: Option<String>,
    /// Advanced whenever the server changes: IDs are only unique per server,
    /// so a restarted one hands out the same IDs for other notifications.
    server_generation: u64,
    /// What the running server declared it can do, asked once per server.
    capabilities: Option<(u64, Capabilities)>,
    /// The server's ID of each room's or call's visible notification. Lives
    /// only as long as the process: a room's notification left by an earlier
    /// run is not replaced, and a call's is taken back.
    ids: HashMap<Key, u32>,
    /// The server each call's notification is up on.
    call_servers: HashMap<Key, String>,
    /// The ID of the bus the connection is to, asked once per connection.
    bus_id: Option<String>,
    /// Each latest notification waiting for the connection, which nothing
    /// here waits for: it may never come up.
    waiting: Vec<Shown>,
    /// The `Notify` call each notification is waiting on. A call taken out
    /// of here is disowned, so its answer can no longer become a
    /// notification.
    calls: HashMap<Key, Sending>,
    /// The calls whose notifications the server shows, by their IDs. One the
    /// app took back stays until the server tells it closed, as a press may
    /// have come before the server heard of it.
    shown_calls: HashMap<u32, NotifiedCall>,
    /// The activation token the server handed along with the user's last
    /// click on a notification, until the click itself arrives.
    activation_tokens: HashMap<u32, String>,
    /// The `Notify` calls sent whose answer has not been taken in yet. A
    /// server may never answer, so the account changing and the server or
    /// the connection going end the wait.
    answers_due: HashSet<u64>,
    /// Presses on notifications whose `Notify` answer is not taken in yet:
    /// the server shows a notification as it answers, and the press may be
    /// taken in before that answer. Kept until the answers due are in.
    early_actions: HashMap<u32, (String, Option<String>)>,
    /// Like `early_actions` for the server telling a notification closed, as
    /// it does right after a press, by the reason it gives. Taken in after
    /// the answer, it would leave the notification's ID as if it were up.
    early_closes: HashMap<u32, u32>,
    /// The rooms whose notification the user closed, until whoever keeps
    /// what it showed takes that in ([`Notifications::take_dismissed`]).
    dismissed: HashSet<String>,
    counted: u64,
}

impl State {
    fn key_of(&self, id: u32) -> Option<Key> {
        self.ids
            .iter()
            .find(|(_, shown)| **shown == id)
            .map(|(key, _)| key.clone())
    }

    fn forget_ids(&mut self) {
        self.server_generation += 1;
        self.ids.clear();
        self.shown_calls.clear();
        self.activation_tokens.clear();
        self.answers_due.clear();
        self.early_actions.clear();
        self.early_closes.clear();
        self.capabilities = None;
    }

    /// Gives `key` a call of its own to go out under, in place of any it had.
    fn register(&mut self, key: &Key) -> u64 {
        self.counted += 1;
        let token = self.counted;
        self.calls.insert(
            key.clone(),
            Sending {
                token,
                next: None,
                ended: CancellationToken::new(),
            },
        );
        token
    }

    fn is_sending(&self, key: &Key, token: u64) -> bool {
        self.calls
            .get(key)
            .is_some_and(|sending| sending.token == token)
    }
}

/// The notifications of the app on the desktop's notification server.
pub struct Notifications {
    inner: Arc<Inner>,
}

impl Drop for Notifications {
    fn drop(&mut self) {
        self.inner.link.end();
    }
}

struct Inner {
    link: Link,
    state: Mutex<State>,
    /// Held while a `Notify` is checked against its token and sent, and
    /// while a `CloseNotification` is sent: a close decided after a
    /// notification was checked reaches the server after it.
    writing: tokio::sync::Mutex<()>,
    events: UnboundedSender<Event>,
    leftovers: Leftovers,
    /// Holds back the next question of which server answered, so that what
    /// the server sends meanwhile arrives first.
    #[cfg(test)]
    held_server_question: Mutex<Option<tests::HeldQuestion>>,
    /// Holds back the next notification that goes out after it waited, for
    /// the connection or for the answer to the one before it.
    #[cfg(test)]
    held_send: Mutex<Option<tests::HeldQuestion>>,
    /// The `Notify` calls being made, from before they are sent until their
    /// answer is in, for a test to wait for.
    #[cfg(any(test, feature = "testing"))]
    notifying: std::sync::atomic::AtomicUsize,
    /// The `CloseNotification` calls decided on and not answered yet.
    #[cfg(any(test, feature = "testing"))]
    closing: std::sync::atomic::AtomicUsize,
}

impl Notifications {
    /// What the user does with the notifications comes on the receiver.
    /// `call_record` is where the notifications of calls are written down
    /// while they are up.
    pub fn new(bus: Bus, call_record: Option<Record>) -> (Self, UnboundedReceiver<Event>) {
        let (events, receiver) = unbounded_channel();
        let inner = Arc::new(Inner {
            link: Link::new(bus, SERVER),
            state: Mutex::default(),
            writing: tokio::sync::Mutex::new(()),
            events,
            leftovers: Leftovers::new(call_record),
            #[cfg(test)]
            held_server_question: Mutex::default(),
            #[cfg(test)]
            held_send: Mutex::default(),
            #[cfg(any(test, feature = "testing"))]
            notifying: std::sync::atomic::AtomicUsize::new(0),
            #[cfg(any(test, feature = "testing"))]
            closing: std::sync::atomic::AtomicUsize::new(0),
        });
        (Self { inner }, receiver)
    }

    /// Connects ahead of the first notification. The future covers that
    /// attempt, which a peer that never answers keeps from ending, so the
    /// app must not wait for it to come up.
    pub async fn start(&self) {
        self.inner.link.open(&self.inner).await;
    }

    /// Whether the user closed the room's notification since this was last
    /// asked, in the step its signal was taken in: what it showed is not to
    /// be shown again, and whoever keeps that asks before showing more.
    pub fn take_dismissed(&self, room_id: &str) -> bool {
        self.inner.state().dismissed.remove(room_id)
    }

    /// Whether the room has a notification up or on its way to the server.
    pub fn shows(&self, room_id: &str) -> bool {
        let key = Key::Room(room_id.to_owned());
        let state = self.inner.state();
        state.ids.contains_key(&key)
            || state.calls.contains_key(&key)
            || state.waiting.iter().any(|waiting| waiting.key == key)
    }

    /// Shows a notification, in place of the room's previous one if that is
    /// still up. `image` is the picture of whoever the message is from.
    ///
    /// While the room's previous notification is still on its way, this one
    /// waits for its ID and only the latest of those waiting is shown, and so
    /// does one finding no connection, which goes out when one is made. A bus
    /// that has gone would leave that wait unanswered, so it is asked
    /// something as well, which is what reveals the loss and ends the call.
    pub async fn show(
        &self,
        room_id: &str,
        title: &str,
        body: &str,
        labels: RoomLabels,
        image: Option<Image>,
        silently: bool,
    ) {
        self.show_now(room_id, title, body, labels, image, silently)
            .await;
    }

    /// Like [`Self::show_now`], unless a notification of the room is on its
    /// way: then nothing is taken in, and the future of the error ends once
    /// it no longer is. For a notification that alerts, which is to say what
    /// it says as it stands when it goes out, not when the one before it is
    /// answered.
    pub fn show_now_unless_sending(
        &self,
        room_id: &str,
        title: &str,
        body: &str,
        labels: RoomLabels,
        image: Option<Image>,
    ) -> Result<BoxFuture<'static, ()>, BoxFuture<'static, ()>> {
        let key = Key::Room(room_id.to_owned());
        let ended = self
            .inner
            .state()
            .calls
            .get(&key)
            .map(|sending| sending.ended.clone());
        match ended {
            Some(ended) => Err(self.inner.until_ended(ended)),
            None => Ok(self.show_now(room_id, title, body, labels, image, false)),
        }
    }

    /// Like [`Self::show`], having taken the notification in before it
    /// returns: whatever is asked after this call comes after it.
    pub fn show_now(
        &self,
        room_id: &str,
        title: &str,
        body: &str,
        labels: RoomLabels,
        image: Option<Image>,
        silently: bool,
    ) -> BoxFuture<'static, ()> {
        let shown = Shown {
            key: Key::Room(room_id.to_owned()),
            call: None,
            title: title.to_owned(),
            body: body.to_owned(),
            room_labels: Some(labels),
            call_labels: None,
            image,
            silently,
        };
        self.inner.show_now(shown)
    }

    /// Shows the notification of `call` ringing. `rings_here` is for a call
    /// the app rings for itself, which the server is not to add a sound to.
    ///
    /// The notification server answers later, if at all; nothing waits on it,
    /// as these notifications do not ring.
    pub async fn show_call(
        &self,
        call: NotifiedCall,
        title: &str,
        body: &str,
        labels: CallLabels,
        rings_here: bool,
    ) -> bool {
        self.show_call_now(call, title, body, labels, rings_here)
            .await
    }

    /// Like [`Self::show_call`], having taken the notification in before it
    /// returns.
    pub fn show_call_now(
        &self,
        call: NotifiedCall,
        title: &str,
        body: &str,
        labels: CallLabels,
        rings_here: bool,
    ) -> BoxFuture<'static, bool> {
        let shown = Shown {
            key: Key::Call(call.call_id.clone()),
            call: Some(call),
            title: title.to_owned(),
            body: body.to_owned(),
            room_labels: None,
            call_labels: Some(labels),
            image: None,
            silently: rings_here,
        };
        self.inner.show_now(shown).map(|()| true).boxed()
    }

    /// Takes the room's notification away, at once as far as clicks and
    /// later notifications go. The future only covers telling the server.
    pub async fn close(&self, room_id: &str) {
        self.close_now(room_id).await;
    }

    /// Like [`Self::close`], having taken the notification away before it
    /// returns.
    pub fn close_now(&self, room_id: &str) -> BoxFuture<'static, ()> {
        self.inner.close_now(Key::Room(room_id.to_owned()))
    }

    pub async fn close_call(&self, call_id: &str) {
        self.close_call_now(call_id).await;
    }

    pub fn close_call_now(&self, call_id: &str) -> BoxFuture<'static, ()> {
        self.inner.close_now(Key::Call(call_id.to_owned()))
    }

    /// Takes back the notification of every call, for when whoever showed
    /// them is gone without having done so, as after a hot restart of the
    /// app's interface, which ends no process a server could tell of. Only
    /// those there are as this is called: the future only tells the server.
    pub fn close_calls_now(&self) -> BoxFuture<'static, ()> {
        let calls: Vec<Key> = {
            let state = self.inner.state();
            let up = state.ids.keys();
            let on_their_way = state.calls.keys();
            let waiting = state.waiting.iter().map(|waiting| &waiting.key);
            up.chain(on_their_way)
                .chain(waiting)
                .filter(|key| matches!(key, Key::Call(_)))
                .cloned()
                .collect::<HashSet<Key>>()
                .into_iter()
                .collect()
        };
        let closing: Vec<_> = calls
            .into_iter()
            .map(|key| self.inner.close_now(key))
            .collect();
        futures_util::future::join_all(closing).map(|_| ()).boxed()
    }

    pub async fn close_calls(&self) {
        self.close_calls_now().await;
    }

    /// Like [`Self::close`] for every room and call, for when the account
    /// changes: clicks on a room's notification still up must not reach the
    /// next account. Those on a call's name the call's account.
    pub async fn close_all(&self) {
        self.close_all_now().await;
    }

    pub fn close_all_now(&self) -> BoxFuture<'static, ()> {
        let ids: Vec<u32> = {
            let mut state = self.inner.state();
            let ids = state.ids.drain().map(|(_, id)| id).collect();
            state.waiting.clear();
            state.calls.clear();
            state.answers_due.clear();
            state.early_actions.clear();
            state.early_closes.clear();
            ids
        };
        self.inner.save_calls();
        let closing: Vec<_> = ids
            .into_iter()
            .map(|id| self.inner.close_notification_later(id))
            .collect();
        futures_util::future::join_all(closing).map(|_| ()).boxed()
    }

    /// Holds back the next notification that goes out after it waited, and
    /// says when it is held.
    #[cfg(test)]
    fn hold_next_send(&self) -> tests::HeldQuestion {
        let held = tests::HeldQuestion {
            asked: tokio_util::sync::CancellationToken::new(),
            released: tokio_util::sync::CancellationToken::new(),
        };
        *self
            .inner
            .held_send
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Some(held.clone());
        held
    }

    /// How many presses are kept for answers that are still due.
    #[cfg(any(test, feature = "testing"))]
    pub fn early_action_count(&self) -> usize {
        self.inner.state().early_actions.len()
    }

    /// Returns once everything the bus sent so far is taken in.
    #[cfg(any(test, feature = "testing"))]
    pub async fn settled(&self) {
        self.inner.link.settled().await;
    }

    /// Returns once the server took in everything sent to it so far: it is
    /// asked something on the same connection, which it answers in turn.
    #[cfg(any(test, feature = "testing"))]
    pub async fn reached_server(&self) {
        self.inner
            .link
            .run_if_connected(self.inner.as_ref(), |connection| async move {
                wire::call(
                    &connection,
                    SERVER,
                    SERVER_PATH,
                    SERVER,
                    "GetServerInformation",
                    &(),
                )
                .await
            })
            .await;
    }

    /// How many `Notify` calls are being made: sent, or about to be, and
    /// not answered yet.
    #[cfg(any(test, feature = "testing"))]
    pub fn notifying(&self) -> usize {
        self.inner
            .notifying
            .load(std::sync::atomic::Ordering::SeqCst)
    }

    /// How many `CloseNotification` calls were decided on and are not
    /// answered yet.
    #[cfg(any(test, feature = "testing"))]
    pub fn closing(&self) -> usize {
        self.inner.closing.load(std::sync::atomic::Ordering::SeqCst)
    }

    #[cfg(any(test, feature = "testing"))]
    pub fn is_connected(&self) -> bool {
        self.inner.link.is_connected()
    }
}

impl Peer for Inner {
    fn link(&self) -> &Link {
        &self.link
    }

    /// By interface and path, without the server's name: the sender is held
    /// against the server's owner here, also for a server that starts later.
    fn rules(&self) -> Vec<String> {
        vec![
            wire::owner_rule(SERVER),
            format!("type='signal',interface='{SERVER}',path='{SERVER_PATH}'"),
        ]
    }

    fn connected(self: Arc<Self>, connection: Connection) -> BoxFuture<'static, zbus::Result<()>> {
        async move {
            let owner = wire::name_owner(&connection, SERVER).await?;
            self.state().server_owner = owner;
            self.send_waiting();
            let this = Arc::clone(&self);
            tokio::spawn(async move {
                let peer = Arc::clone(&this);
                this.link
                    .run_if_connected(this.as_ref(), move |connection| {
                        let peer = Arc::clone(&peer);
                        async move { peer.close_leftovers(&connection).await }
                    })
                    .await;
            });
            Ok(())
        }
        .boxed()
    }

    /// A lost connection's calls end by themselves, and what is queued
    /// behind them still goes out on the next connection. What was waiting
    /// for this one would only be out of date by the time another comes up.
    fn lost(&self) {
        let mut state = self.state();
        state.forget_ids();
        state.waiting.clear();
        state.bus_id = None;
    }

    fn signal(self: &Arc<Self>, message: &Message) {
        if let Some((name, owner)) = wire::owner_change(message) {
            if name == SERVER {
                let mut state = self.state();
                state.server_owner = owner;
                state.forget_ids();
                state.calls.clear();
            }
            return;
        }
        let is_servers = |member| wire::is_signal(message, SERVER, SERVER_PATH, member);
        let mut state = self.state();
        if state.server_owner.is_none() || wire::sender_of(message) != state.server_owner {
            return;
        }
        let body = message.body();
        let mut saves = false;
        if is_servers("ActivationToken") {
            if let Ok((id, token)) = body.deserialize::<(u32, String)>() {
                state.activation_tokens.insert(id, token);
            }
        } else if is_servers("ActionInvoked") {
            if let Ok((id, action)) = body.deserialize::<(u32, String)>() {
                let token = state.activation_tokens.remove(&id);
                self.act(&mut state, id, &action, token);
            }
        } else if is_servers("NotificationReplied") {
            if let Ok((id, text)) = body.deserialize::<(u32, String)>()
                && let Some(Key::Room(room_id)) = state.key_of(id)
            {
                self.tell(Event::Replied { room_id, text });
            }
        } else if is_servers("NotificationClosed")
            && let Ok((id, reason)) = body.deserialize::<(u32, u32)>()
        {
            saves = self.closed(&mut state, id, reason);
        }
        drop(state);
        if saves {
            self.save_calls();
        }
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn tell(&self, event: Event) {
        // Nobody listening is the app shutting down.
        let _ = self.events.send(event);
    }

    fn act(&self, state: &mut State, id: u32, action: &str, token: Option<String>) {
        if let Some(Key::Room(room_id)) = state.key_of(id) {
            match action {
                OPEN_ACTION => self.tell(Event::Opened { room_id }),
                MARK_READ_ACTION => self.tell(Event::MarkedRead { room_id }),
                _ => {}
            }
        } else if let Some(call) = state.shown_calls.get(&id) {
            let press = match action {
                OPEN_ACTION => CallPress::Open,
                ANSWER_ACTION => CallPress::Answer,
                DECLINE_ACTION => CallPress::Decline,
                _ => return,
            };
            self.tell(Event::Call(CallPressed {
                call: call.clone(),
                press,
                // Declining brings nothing forward.
                activation_token: token.filter(|_| press != CallPress::Decline),
            }));
        } else if !state.answers_due.is_empty() && !state.early_closes.contains_key(&id) {
            state.early_actions.insert(id, (action.to_owned(), token));
        }
    }

    /// Whether the calls up have to be written down anew.
    fn closed(&self, state: &mut State, closed_id: u32, reason: u32) -> bool {
        let key = state.key_of(closed_id);
        if key.is_none()
            && !state.shown_calls.contains_key(&closed_id)
            && !state.answers_due.is_empty()
        {
            state.early_closes.insert(closed_id, reason);
            return false;
        }
        state.ids.retain(|_, id| *id != closed_id);
        state.shown_calls.remove(&closed_id);
        state.activation_tokens.remove(&closed_id);
        match key {
            Some(Key::Room(room_id)) => {
                if reason == CLOSED_BY_USER {
                    state.dismissed.insert(room_id.clone());
                    self.tell(Event::Dismissed { room_id });
                }
                false
            }
            Some(Key::Call(_)) => true,
            None => false,
        }
    }

    /// Takes the answer of the call `token`, the notification `id`, as in: a
    /// press on it that came first acts now, a close that came first closes
    /// it, and what is left once no answer is due was about none of these.
    /// Whether the calls up have to be written down anew.
    fn answer_taken_in(&self, state: &mut State, token: u64, id: Option<u32>) -> bool {
        state.answers_due.remove(&token);
        let mut saves = false;
        if let Some(id) = id {
            if let Some((action, activation)) = state.early_actions.remove(&id) {
                self.act(state, id, &action, activation);
            }
            if let Some(reason) = state.early_closes.remove(&id) {
                saves = self.closed(state, id, reason);
            }
        }
        if state.answers_due.is_empty() {
            state.early_actions.clear();
            state.early_closes.clear();
        }
        saves
    }

    /// Takes back the notifications of calls an earlier run left up on the
    /// server running now. Those on another are gone with it, and an ID of
    /// theirs may now be another app's notification.
    async fn close_leftovers(self: &Arc<Self>, connection: &Connection) -> zbus::Result<()> {
        let leftovers = self.leftovers.take().await;
        let server = match leftovers.is_empty() {
            true => None,
            false => self.server_of(connection).await?,
        };
        for entry in &leftovers {
            let id = entry
                .rsplit_once(' ')
                .and_then(|(on, id)| Some((on, id.parse::<u32>().ok()?)));
            if let (Some((on, id)), Some(server)) = (id, &server)
                && on == server
            {
                tokio::spawn(self.close_notification_later(id));
            }
        }
        self.save_calls();
        Ok(())
    }

    /// Names the running server so that no other bus or server shares the
    /// name: the bus's own ID and the server's unique name on it. `None`
    /// when none is running.
    async fn server_of(&self, connection: &Connection) -> zbus::Result<Option<String>> {
        #[cfg(test)]
        {
            let held = self
                .held_server_question
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .take();
            if let Some(held) = held {
                held.asked.cancel();
                held.released.cancelled().await;
            }
        }
        let known = self.state().bus_id.clone();
        let bus_id = match known {
            Some(bus_id) => bus_id,
            None => {
                let Some(bus_id) = wire::bus_id(connection).await? else {
                    return Ok(None);
                };
                self.state().bus_id = Some(bus_id.clone());
                bus_id
            }
        };
        let owner = wire::name_owner(connection, SERVER).await?;
        Ok(owner.map(|owner| format!("{bus_id} {owner}")))
    }

    fn save_calls(self: &Arc<Self>) {
        let changed = {
            let mut state = self.state();
            let State {
                call_servers, ids, ..
            } = &mut *state;
            call_servers.retain(|key, _| ids.contains_key(key));
            let mut entries: Vec<String> = call_servers
                .iter()
                .filter_map(|(key, server)| Some(format!("{server} {}", ids.get(key)?)))
                .collect();
            entries.sort();
            self.leftovers.note(entries)
        };
        if changed {
            let this = Arc::clone(self);
            tokio::spawn(async move { this.leftovers.flush().await });
        }
    }

    /// Has what waited for the connection go out, each with its token taken
    /// in the step that takes it from the waiting.
    fn send_waiting(self: &Arc<Self>) {
        let ready: Vec<(u64, Shown)> = {
            let mut state = self.state();
            let waiting = std::mem::take(&mut state.waiting);
            let mut ready = Vec::new();
            for shown in waiting {
                // Whatever got through in the meantime is newer.
                if !state.calls.contains_key(&shown.key) {
                    ready.push((state.register(&shown.key), shown));
                }
            }
            ready
        };
        for (token, shown) in ready {
            let this = Arc::clone(self);
            tokio::spawn(async move {
                this.pause_send().await;
                this.notify(token, shown).await;
            });
        }
    }

    /// A server that does not answer declares nothing. That is not
    /// remembered: most often none is running yet.
    async fn capabilities_of(&self, connection: &Connection) -> Arc<HashSet<String>> {
        let (serial, asked) = {
            let mut state = self.state();
            match &state.capabilities {
                Some((serial, asked)) => (*serial, asked.clone()),
                None => {
                    let connection = connection.clone();
                    let asked: Capabilities = async move {
                        let reply = wire::call(
                            &connection,
                            SERVER,
                            SERVER_PATH,
                            SERVER,
                            "GetCapabilities",
                            &(),
                        )
                        .await
                        .ok()??;
                        let declared: Vec<String> = reply.body().deserialize().ok()?;
                        Some(Arc::new(declared.into_iter().collect()))
                    }
                    .boxed()
                    .shared();
                    state.counted += 1;
                    let serial = state.counted;
                    state.capabilities = Some((serial, asked.clone()));
                    (serial, asked)
                }
            }
        };
        if let Some(declared) = asked.await {
            return declared;
        }
        let mut state = self.state();
        if state
            .capabilities
            .as_ref()
            .is_some_and(|(current, _)| *current == serial)
        {
            state.capabilities = None;
        }
        Arc::default()
    }

    /// Takes `shown` in at once: behind the notification of its room or call
    /// on its way, among those waiting for the connection, or with a token to
    /// go out under now. The future does the rest.
    ///
    /// While the room's previous notification is still on its way, this one
    /// waits for its ID and only the latest of those waiting is shown. A bus
    /// that has gone would leave that wait unanswered, so it is asked
    /// something as well, which is what reveals the loss and ends the call.
    /// Ends once `ended` does. A bus that has gone would leave the call it
    /// is of unanswered, so it is asked something as well, which is what
    /// reveals the loss and ends the call.
    fn until_ended(self: &Arc<Self>, ended: CancellationToken) -> BoxFuture<'static, ()> {
        let this = Arc::clone(self);
        async move {
            this.link
                .run_if_connected(this.as_ref(), |connection| async move {
                    wire::name_has_owner(&connection, SERVER).await
                })
                .await;
            ended.cancelled().await;
        }
        .boxed()
    }

    fn show_now(self: &Arc<Self>, shown: Shown) -> BoxFuture<'static, ()> {
        enum Step {
            Behind,
            Send(u64, Box<Shown>),
            Wait,
        }
        let step = {
            let mut state = self.state();
            if let Some(sending) = state.calls.get_mut(&shown.key) {
                sending.next = Some(shown);
                Step::Behind
            } else if self.link.is_connected() {
                state.waiting.retain(|waiting| waiting.key != shown.key);
                Step::Send(state.register(&shown.key), Box::new(shown))
            } else {
                state.waiting.retain(|waiting| waiting.key != shown.key);
                state.waiting.push(shown);
                Step::Wait
            }
        };
        let this = Arc::clone(self);
        async move {
            match step {
                Step::Behind => {
                    this.link
                        .run_if_connected(this.as_ref(), |connection| async move {
                            wire::name_has_owner(&connection, SERVER).await
                        })
                        .await;
                }
                Step::Send(token, shown) => this.notify(token, *shown).await,
                Step::Wait => {
                    let opening = Arc::clone(&this);
                    tokio::spawn(async move { opening.link.open(&opening).await });
                    // The attempt gets to start before this returns, so that
                    // a bus that is not there fails it now, taking along what
                    // waited for it, rather than one that comes back later
                    // finding it.
                    tokio::task::yield_now().await;
                }
            }
        }
        .boxed()
    }

    async fn notify(self: &Arc<Self>, token: u64, first: Shown) {
        let mut sending = (token, first);
        loop {
            let Some(next) = self.send(sending.0, &sending.1).await else {
                return;
            };
            self.pause_send().await;
            sending = next;
        }
    }

    /// Sends `shown` under `token` and takes in the server's answer. The
    /// notification that came for the same room or call meanwhile, to go out
    /// next under the token it has been given.
    async fn send(self: &Arc<Self>, token: u64, shown: &Shown) -> Option<(u64, Shown)> {
        let key = shown.key.clone();
        let is_call = shown.call_labels.is_some();
        // The server the call last went to.
        let sent_under: Arc<Mutex<Option<u64>>> = Arc::default();
        let attempt = {
            let sent_under = Arc::clone(&sent_under);
            let this = Arc::clone(self);
            let shown = shown.clone();
            let key = key.clone();
            move |connection: Connection| {
                let sent_under = Arc::clone(&sent_under);
                let this = Arc::clone(&this);
                let shown = shown.clone();
                let key = key.clone();
                async move {
                    #[cfg(any(test, feature = "testing"))]
                    let _notifying = Counted::of(&this, Count::Notifying);
                    // Reconnecting takes a while, and the room may be read
                    // by then.
                    if !this.state().is_sending(&key, token) {
                        return Ok(None);
                    }
                    let capabilities = this.capabilities_of(&connection).await;
                    let decide = || {
                        let mut state = this.state();
                        if !state.is_sending(&key, token) {
                            return None;
                        }
                        // Worked out per attempt: a new connection means the
                        // old ID is void.
                        *sent_under.lock().unwrap_or_else(PoisonError::into_inner) =
                            Some(state.server_generation);
                        state.answers_due.insert(token);
                        let replaces = state.ids.get(&key).copied().unwrap_or(0);
                        Some((
                            APP_NAME,
                            replaces,
                            APP_ID,
                            shown.title.clone(),
                            shown.body.clone(),
                            actions_of(&shown, &capabilities),
                            hints_of(&shown, &capabilities),
                            // A call rings until it stops, which the app
                            // tells the server of.
                            if is_call {
                                NEVER_EXPIRES
                            } else {
                                SERVER_DEFAULT_TIMEOUT
                            },
                        ))
                    };
                    let reply = wire::call_in_order(
                        &this.link,
                        &this.writing,
                        decide,
                        &connection,
                        SERVER,
                        SERVER_PATH,
                        SERVER,
                        "Notify",
                    )
                    .await?;
                    let Some(id) = reply.and_then(|reply| reply.body().deserialize::<u32>().ok())
                    else {
                        return Ok(None);
                    };
                    // The server that answered, unless it has just gone, in
                    // which case the ID is forgotten with it.
                    let server = match is_call {
                        true => this.server_of(&connection).await?,
                        false => None,
                    };
                    Ok(Some((id, server)))
                }
            }
        };
        let reply = self.link.run(self, attempt).await.flatten();

        let mut state = self.state();
        if !state.is_sending(&key, token) {
            // Cancelled while on its way, so it must not stay up, and above
            // all not answer clicks once another account is signed in. Of a
            // server that has since gone, the ID means nothing. A call's
            // buttons name its account, so they still act until the server
            // tells it closed, as those of one taken back after it arrived
            // do.
            let went_to = *sent_under.lock().unwrap_or_else(PoisonError::into_inner);
            let id = reply
                .map(|(id, _)| id)
                .filter(|_| went_to == Some(state.server_generation));
            if let (Some(id), Some(call)) = (id, &shown.call) {
                state.shown_calls.insert(id, call.clone());
            }
            let saves = self.answer_taken_in(&mut state, token, id);
            drop(state);
            if let Some(id) = id {
                tokio::spawn(self.close_notification_later(id));
            }
            if saves {
                self.save_calls();
            }
            return None;
        }
        let next = state
            .calls
            .remove(&key)
            .and_then(|mut sending| sending.next.take());
        let mut saves = false;
        if let Some((id, server)) = &reply {
            state.ids.insert(key.clone(), *id);
            if let Some(call) = &shown.call {
                state.shown_calls.insert(*id, call.clone());
            }
            if let Some(server) = server {
                state.call_servers.insert(key.clone(), server.clone());
                saves = true;
            }
        }
        saves = self.answer_taken_in(&mut state, token, reply.map(|(id, _)| id)) || saves;
        // In this same step, so that a close from now on finds it.
        let mut opens = false;
        let next = next.and_then(|next| {
            if self.link.is_connected() {
                Some((state.register(&key), next))
            } else {
                state.waiting.push(next);
                opens = true;
                None
            }
        });
        drop(state);
        if saves {
            self.save_calls();
        }
        if opens {
            let this = Arc::clone(self);
            tokio::spawn(async move { this.link.open(&this).await });
        }
        next
    }

    #[cfg(test)]
    async fn pause_send(&self) {
        let held = self
            .held_send
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(held) = held {
            held.asked.cancel();
            held.released.cancelled().await;
        }
    }

    #[cfg(not(test))]
    async fn pause_send(&self) {}

    /// Takes the notification of `key` away at once, also one on its way or
    /// waiting to go. The future tells the server.
    fn close_now(self: &Arc<Self>, key: Key) -> BoxFuture<'static, ()> {
        let id = {
            let mut state = self.state();
            state.waiting.retain(|waiting| waiting.key != key);
            state.calls.remove(&key);
            state.ids.remove(&key)
        };
        if matches!(key, Key::Call(_)) {
            self.save_calls();
        }
        match id {
            Some(id) => self.close_notification_later(id),
            None => Box::pin(std::future::ready(())),
        }
    }

    /// Takes back the notification `id` on the server, as decided now.
    fn close_notification_later(self: &Arc<Self>, id: u32) -> BoxFuture<'static, ()> {
        #[cfg(any(test, feature = "testing"))]
        let counted = Counted::of(self, Count::Closing);
        let this = Arc::clone(self);
        async move {
            #[cfg(any(test, feature = "testing"))]
            let _counted = counted;
            this.close_notification(id).await;
        }
        .boxed()
    }

    async fn close_notification(&self, id: u32) {
        self.link
            .run_if_connected(self, |connection| async move {
                wire::call_in_order(
                    &self.link,
                    &self.writing,
                    || Some((id,)),
                    &connection,
                    SERVER,
                    SERVER_PATH,
                    SERVER,
                    "CloseNotification",
                )
                .await
            })
            .await;
    }
}

/// Which calls of `Inner` a test counts.
#[cfg(any(test, feature = "testing"))]
#[derive(Clone, Copy)]
enum Count {
    Notifying,
    Closing,
}

/// Counts a call for as long as it is being made, for a test to wait for.
#[cfg(any(test, feature = "testing"))]
struct Counted(Arc<Inner>, Count);

#[cfg(any(test, feature = "testing"))]
impl Counted {
    fn of(inner: &Arc<Inner>, count: Count) -> Self {
        inner
            .counter(count)
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Self(Arc::clone(inner), count)
    }
}

#[cfg(any(test, feature = "testing"))]
impl Drop for Counted {
    fn drop(&mut self) {
        self.0
            .counter(self.1)
            .fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
    }
}

#[cfg(any(test, feature = "testing"))]
impl Inner {
    fn counter(&self, count: Count) -> &std::sync::atomic::AtomicUsize {
        match count {
            Count::Notifying => &self.notifying,
            Count::Closing => &self.closing,
        }
    }
}

fn can_reply(shown: &Shown, capabilities: &HashSet<String>) -> bool {
    shown.room_labels.is_some() && capabilities.contains(INLINE_REPLY)
}

fn actions_of(shown: &Shown, capabilities: &HashSet<String>) -> Vec<String> {
    if let Some(labels) = &shown.call_labels {
        // Labels on every button, as a server may show the default one too.
        return vec![
            OPEN_ACTION.to_owned(),
            labels.open.clone(),
            DECLINE_ACTION.to_owned(),
            labels.decline.clone(),
            ANSWER_ACTION.to_owned(),
            labels.answer.clone(),
        ];
    }
    let Some(labels) = &shown.room_labels else {
        return Vec::new();
    };
    let mut actions = vec![
        OPEN_ACTION.to_owned(),
        labels.open.clone(),
        MARK_READ_ACTION.to_owned(),
        labels.mark_read.clone(),
    ];
    if can_reply(shown, capabilities) {
        actions.push(INLINE_REPLY.to_owned());
        actions.push(labels.reply.clone());
    }
    actions
}

fn hints_of(
    shown: &Shown,
    capabilities: &HashSet<String>,
) -> HashMap<&'static str, Variant<'static>> {
    let is_call = shown.call_labels.is_some();
    let mut hints = message_hints(if is_call {
        CALL_CATEGORY
    } else {
        MESSAGE_CATEGORY
    });
    if is_call {
        // Critical ones stay until closed, rather than leaving for the tray.
        hints.insert("urgency", Variant::from(CRITICAL_URGENCY));
    }
    if shown.silently {
        hints.insert("suppress-sound", Variant::from(true));
    }
    if let Some(labels) = shown
        .room_labels
        .as_ref()
        .filter(|_| can_reply(shown, capabilities))
    {
        hints.insert(
            "x-kde-reply-placeholder-text",
            Variant::from(labels.reply_placeholder.clone()),
        );
        hints.insert(
            "x-kde-reply-submit-button-text",
            Variant::from(labels.reply.clone()),
        );
    }
    if let Some(image) = &shown.image {
        hints.insert("image-data", image.hint());
    }
    hints
}

/// What tells the server whose notification it is and of what kind, for
/// every notification of the app, whoever shows it.
pub(crate) fn message_hints(category: &'static str) -> HashMap<&'static str, Variant<'static>> {
    HashMap::from([
        ("desktop-entry", Variant::from(APP_ID)),
        ("category", Variant::from(category)),
    ])
}

/// Shows a message once, for a process that ends right after, such as the
/// helper the bus starts for a push: nothing of it can be replaced or closed
/// later, and its clicks reach nobody, so it has no buttons.
pub async fn show_once(
    connection: &Connection,
    title: &str,
    body: &str,
    image: Option<&Image>,
) -> zbus::Result<()> {
    let mut hints = message_hints(MESSAGE_CATEGORY);
    if let Some(image) = image {
        hints.insert("image-data", image.hint());
    }
    let actions: Vec<&str> = Vec::new();
    connection
        .call_method(
            Some(SERVER),
            SERVER_PATH,
            Some(SERVER),
            "Notify",
            &(
                APP_NAME,
                0_u32,
                APP_ID,
                title,
                body,
                actions,
                hints,
                SERVER_DEFAULT_TIMEOUT,
            ),
        )
        .await?;
    Ok(())
}

#[cfg(test)]
#[path = "server_tests.rs"]
mod tests;
