//! One sliding sync connection.

use crate::{
    Backoff, BatchId, EarliestRetry, Recovery, StateSelectors, SyncBatch, SyncFailure,
    batch::{AskedState, ExchangeId},
    config::{
        ALL_ROOMS_LIST, E2EE_CONNECTION, LIST_TIMELINE_LIMIT, NETWORK_TIMEOUT, POLL_TIMEOUT,
        PUSH_KEY_NEWS_CONNECTION, PUSH_KEYS_CONNECTION, PUSH_ROOM_CONNECTION,
        PUSH_ROOM_TIMELINE_LIMIT, RING_WATCH_CONNECTION, ROOMS_CONNECTION, SHARE_ROOMS_CONNECTION,
        SUBSCRIPTION_TIMELINE_LIMIT, WINDOW_LIFESPAN, e2ee_extensions, list_required_state,
        push_keys_extensions, push_room_extensions, room_choice_extensions, rooms_extensions,
        subscription_required_state,
    },
    subscriptions::Subscriptions,
    window::ListWindow,
};
use ruma::{OwnedRoomId, RoomId, UInt, UserId, api::client::sync::sync_events::v5};
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt,
    time::Duration,
};

/// How often sync has to fail against a reachable server to call that
/// lasting rather than a blip. It only decides what the user is told: nothing
/// that happens to the position depends on it.
const KEEPS_FAILING_AFTER: u32 = 2;

/// What only the caller can know about the next request.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RequestInput {
    /// The crypto store's `next_batch_token`. Only for the e2ee connection.
    pub to_device_since: Option<String>,
    /// The time since the connection last heard from the server.
    pub quiet_for: Duration,
}

/// Tells the connection instances of an account apart. The runtime gives each
/// new pair of connections a generation no earlier pair had, which makes the
/// late callbacks of a replaced instance [`Stale`] for its successor.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Generation(pub u64);

impl Generation {
    pub fn next(self) -> Self {
        Self(self.0 + 1)
    }
}

/// Names a request for the calls that answer it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct RequestToken(ExchangeId);

/// A request to send.
#[derive(Clone, Debug)]
pub struct Outgoing {
    pub token: RequestToken,
    pub request: v5::Request,
    /// When to give up on the answer, however long the server may hold it.
    pub deadline: Duration,
}

impl Outgoing {
    /// The server will treat this as a new session. On the e2ee connection
    /// the caller has to mark all tracked users dirty before sending: a new
    /// session reports no device list changes from before it.
    pub fn starts_new_session(&self) -> bool {
        self.request.pos.is_none()
    }

    /// For someone waiting on what the server holds by now: it answers right
    /// away, news or not.
    pub fn at_once(mut self) -> Self {
        self.request.timeout = Some(Duration::ZERO);
        self.deadline = NETWORK_TIMEOUT;
        self
    }
}

/// The exchange going on rules out a new request.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Busy {
    AwaitingAnswer(RequestToken),
    AwaitingCommit(BatchId),
}

/// The token or batch is not the exchange going on, e.g. a request cancelled
/// meanwhile. Whatever it came with has to be dropped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Stale;

impl fmt::Display for Busy {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "an exchange is going on: {self:?}")
    }
}

impl std::error::Error for Busy {}

impl fmt::Display for Stale {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("not the exchange going on")
    }
}

impl std::error::Error for Stale {}

/// What changing the subscriptions takes.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SubscriptionChange {
    /// Rooms that were not subscribed before. Their member lists may have
    /// gone stale and have to be fetched again.
    pub added: Vec<OwnedRoomId>,
    /// A request that should not hold the change back: the runtime aborts it
    /// and calls [`Connection::cancel`], so that the next request carries the
    /// change at once.
    pub interrupt: Option<RequestToken>,
}

#[derive(Debug)]
enum Exchange {
    Idle,
    AwaitingAnswer {
        token: RequestToken,
        sent: Sent,
    },
    AwaitingCommit {
        batch: BatchId,
        requested_end: Option<u32>,
        pos: String,
        list_count: Option<u32>,
    },
}

/// What a request asked for, as its answer has to be read against that.
#[derive(Debug)]
struct Sent {
    requested_end: Option<u32>,
    subscribed: BTreeSet<OwnedRoomId>,
    carried_pos: bool,
}

/// The part of a connection that only the rooms connection has.
#[derive(Debug)]
struct RoomsState {
    /// Only the subscriptions: a look at a room rather than a room list.
    single_look: bool,
    /// The look goes on: after the first answer the server holds each
    /// request until the room has news.
    keeps_looking: bool,
    /// Asks for what the server has by now and never waits for more.
    catches_up: bool,
    list_state: StateSelectors,
    subscription_state: StateSelectors,
    window: ListWindow,
    list_count: Option<u32>,
    subscriptions: Subscriptions,
    /// An answer to the grown window is in, so the room list is up.
    running: bool,
}

impl RoomsState {
    fn back_to_priming(&mut self) {
        self.window = ListWindow::Priming;
        self.running = false;
    }

    fn fill_single_look(&self, request: &mut v5::Request) {
        let mut subscription = v5::request::RoomSubscription::default();
        subscription.required_state = self.subscription_state.as_slice().to_vec();
        subscription.timeline_limit = UInt::from(PUSH_ROOM_TIMELINE_LIMIT);
        request.room_subscriptions = self
            .subscriptions
            .rooms()
            .into_iter()
            .map(|room_id| (room_id, subscription.clone()))
            .collect();
        request.extensions = push_room_extensions();
        request.timeout = Some(Duration::ZERO);
    }

    fn fill(&self, request: &mut v5::Request, requested_end: u32) {
        if self.single_look {
            return self.fill_single_look(request);
        }
        let mut list = v5::request::List::default();
        list.ranges = vec![(UInt::MIN, UInt::from(requested_end))];
        list.room_details.required_state = self.list_state.as_slice().to_vec();
        list.room_details.timeline_limit = UInt::from(LIST_TIMELINE_LIMIT);
        list.filters = Some(v5::request::ListFilters::default());
        request.lists = BTreeMap::from([(ALL_ROOMS_LIST.to_owned(), list)]);

        let mut subscription = v5::request::RoomSubscription::default();
        subscription.required_state = self.subscription_state.as_slice().to_vec();
        subscription.timeline_limit = UInt::from(SUBSCRIPTION_TIMELINE_LIMIT);
        request.room_subscriptions = self
            .subscriptions
            .rooms()
            .into_iter()
            .map(|room_id| (room_id, subscription.clone()))
            .collect();

        request.extensions = match self.catches_up {
            true => room_choice_extensions(),
            false => rooms_extensions(),
        };
        request.timeout = Some(if self.window.covers_all() && !self.catches_up {
            POLL_TIMEOUT
        } else {
            Duration::ZERO
        });
    }
}

/// The failures since the connection last moved forward.
#[derive(Debug, Default)]
struct Failures {
    /// Lengthens the delay of the next retry.
    retries: u32,
    /// The last exchange failed without showing whether the server is there.
    pending: bool,
    /// Failures with the server there, by its answer or a later probe.
    while_reachable: u32,
    last: Option<SyncFailure>,
}

/// A sliding sync connection. See the crate documentation for how to drive it.
#[derive(Debug)]
pub struct Connection {
    conn_id: &'static str,
    /// Tells apart connections of one kind that run at once, which the
    /// server knows by name.
    instance: Option<u32>,
    generation: Generation,
    pos: Option<String>,
    exchange: Exchange,
    serial: u64,
    failures: Failures,
    rooms: Option<RoomsState>,
}

impl Connection {
    /// The connection for the room list, subscriptions and the extensions
    /// that go with rooms, going on from `pos` if a previous run stored one.
    pub fn rooms(user_id: &UserId, pos: Option<String>, generation: Generation) -> Self {
        Self::new(
            ROOMS_CONNECTION,
            pos,
            generation,
            Some(RoomsState {
                single_look: false,
                keeps_looking: false,
                catches_up: false,
                list_state: StateSelectors::new(list_required_state(user_id)),
                subscription_state: StateSelectors::new(subscription_required_state(user_id)),
                window: ListWindow::Priming,
                list_count: None,
                subscriptions: Subscriptions::default(),
                running: false,
            }),
        )
    }

    /// The connection for to-device messages and device lists, apart from
    /// the rooms one so that a heavy room response cannot hold them back.
    pub fn e2ee(pos: Option<String>, generation: Generation) -> Self {
        Self::new(E2EE_CONNECTION, pos, generation, None)
    }

    /// One look at `room_id` for a process that resolves a push: nothing of
    /// it is kept, so it starts from no position and sends one request.
    pub fn push_room(user_id: &UserId, room_id: &RoomId, generation: Generation) -> Self {
        let mut connection = Self::new(
            PUSH_ROOM_CONNECTION,
            None,
            generation,
            Some(RoomsState {
                single_look: true,
                keeps_looking: false,
                catches_up: false,
                list_state: StateSelectors::new(Vec::new()),
                subscription_state: StateSelectors::new(subscription_required_state(user_id)),
                window: ListWindow::Priming,
                list_count: None,
                subscriptions: Subscriptions::default(),
                running: false,
            }),
        );
        connection.open_room(room_id);
        connection
    }

    /// The room list for a process beside the app that offers the rooms to
    /// choose from. It has its own name, so the server keeps it apart from
    /// [`Self::rooms`] and neither moves the other's position. It brings no
    /// receipts, typing or encryption news, and never holds a request open:
    /// the caller asks until [`Self::has_whole_list`] and stops.
    pub fn share_rooms(user_id: &UserId, pos: Option<String>, generation: Generation) -> Self {
        let mut connection = Self::rooms(user_id, pos, generation);
        connection.conn_id = SHARE_ROOMS_CONNECTION;
        if let Some(rooms) = connection.rooms.as_mut() {
            rooms.catches_up = true;
        }
        connection
    }

    /// Keeps looking at `room_id` for a process that watches a call ring:
    /// the first request answers at once, and each one after waits for news
    /// of the room. Nothing of it is kept, so it starts from no position.
    /// Watches that run at once each have an `instance` of their own.
    pub fn ring_watch(
        user_id: &UserId,
        room_id: &RoomId,
        instance: u32,
        generation: Generation,
    ) -> Self {
        let mut connection = Self::push_room(user_id, room_id, generation);
        connection.conn_id = RING_WATCH_CONNECTION;
        connection.instance = Some(instance);
        if let Some(rooms) = connection.rooms.as_mut() {
            rooms.keeps_looking = true;
        }
        connection
    }

    /// The to-device messages waiting on the server, without holding a
    /// request open for more. Goes through the token of the crypto store like
    /// [`Self::e2ee`], so each message reaches one of the two.
    pub fn push_keys(generation: Generation) -> Self {
        Self::new(PUSH_KEYS_CONNECTION, None, generation, None)
    }

    /// Holds a request open until the server has to-device messages past the
    /// token. Nothing it brings is to be taken in: the token only ever is one
    /// the crypto store holds, and an answer with messages is set aside, not
    /// committed, as some servers take a position as acknowledging what it
    /// was given out with. So listening acknowledges nothing that isn't
    /// stored, and the messages stay for whoever takes them in.
    pub fn key_news(generation: Generation) -> Self {
        Self::new(PUSH_KEY_NEWS_CONNECTION, None, generation, None)
    }

    fn new(
        conn_id: &'static str,
        pos: Option<String>,
        generation: Generation,
        rooms: Option<RoomsState>,
    ) -> Self {
        Self {
            conn_id,
            instance: None,
            generation,
            pos,
            exchange: Exchange::Idle,
            serial: 0,
            failures: Failures::default(),
            rooms,
        }
    }

    /// The committed position, which the next request continues from.
    pub fn pos(&self) -> Option<&str> {
        self.pos.as_deref()
    }

    /// The room list has been answered past its first small window since the
    /// connection last started over. Always false on the e2ee connection.
    pub fn is_running(&self) -> bool {
        self.rooms.as_ref().is_some_and(|rooms| rooms.running)
    }

    /// The last answer committed since the connection last started over
    /// reached the end of the room list as the server counted it then, which
    /// the first answers of a growing window do not. Always false on the e2ee
    /// connection.
    pub fn has_whole_list(&self) -> bool {
        self.rooms
            .as_ref()
            .is_some_and(|rooms| !rooms.single_look && rooms.window.covers_all())
    }

    /// Sync fails although the server proved reachable after each failure,
    /// which waiting on the network will not fix.
    pub fn keeps_failing(&self) -> bool {
        self.failures.while_reachable >= KEEPS_FAILING_AFTER
    }

    /// What went wrong last since the connection last moved forward, for the
    /// runtime to report. Diagnostics only: the recovery has been decided.
    pub fn last_failure(&self) -> Option<&SyncFailure> {
        self.failures.last.as_ref()
    }

    /// The request to send next, unless an exchange is still going on.
    pub fn next_request(&mut self, input: RequestInput) -> Result<Outgoing, Busy> {
        match self.exchange {
            Exchange::Idle => {}
            Exchange::AwaitingAnswer { token, .. } => return Err(Busy::AwaitingAnswer(token)),
            Exchange::AwaitingCommit { batch, .. } => return Err(Busy::AwaitingCommit(batch)),
        }

        let mut request = v5::Request::new();
        request.conn_id = Some(match self.instance {
            Some(instance) => format!("{}-{instance}", self.conn_id),
            None => self.conn_id.to_owned(),
        });
        request.pos = self.pos.clone();

        let requested_end = match &mut self.rooms {
            Some(rooms) => {
                if input.quiet_for > WINDOW_LIFESPAN {
                    rooms.back_to_priming();
                }
                let requested_end = rooms.window.requested_end(rooms.list_count);
                rooms.fill(&mut request, requested_end);
                if rooms.keeps_looking && self.pos.is_some() {
                    request.timeout = Some(POLL_TIMEOUT);
                }
                Some(requested_end)
            }
            None if self.conn_id == PUSH_KEYS_CONNECTION => {
                request.extensions = push_keys_extensions(input.to_device_since);
                request.timeout = Some(Duration::ZERO);
                None
            }
            None if self.conn_id == PUSH_KEY_NEWS_CONNECTION => {
                request.extensions = push_keys_extensions(input.to_device_since);
                request.timeout = Some(POLL_TIMEOUT);
                None
            }
            None => {
                request.extensions = e2ee_extensions(input.to_device_since);
                request.timeout = Some(POLL_TIMEOUT);
                None
            }
        };
        let subscribed = request.room_subscriptions.keys().cloned().collect();
        let carried_pos = request.pos.is_some();

        self.serial += 1;
        let token = RequestToken(ExchangeId {
            connection: self.conn_id,
            generation: self.generation,
            serial: self.serial,
        });
        self.exchange = Exchange::AwaitingAnswer {
            token,
            sent: Sent {
                requested_end,
                subscribed,
                carried_pos,
            },
        };
        Ok(Outgoing {
            token,
            request,
            deadline: POLL_TIMEOUT + NETWORK_TIMEOUT,
        })
    }

    /// Takes in the answer to the request `token`. The connection stays where
    /// it is until the batch is [committed](Self::commit).
    pub fn on_response(
        &mut self,
        token: RequestToken,
        response: v5::Response,
    ) -> Result<SyncBatch, Stale> {
        let sent = self.take_answered(token)?;
        let list_count = response
            .lists
            .get(ALL_ROOMS_LIST)
            .map(|list| u32::try_from(list.count).unwrap_or(u32::MAX));
        let batch = BatchId(token.0);
        self.exchange = Exchange::AwaitingCommit {
            batch,
            requested_end: sent.requested_end,
            pos: response.pos.clone(),
            list_count,
        };
        let asked = self.rooms.as_ref().map(|rooms| AskedState {
            list: &rooms.list_state,
            subscription: &rooms.subscription_state,
            subscribed: &sent.subscribed,
        });
        Ok(SyncBatch::new(
            batch,
            response,
            self.pos.is_none(),
            asked,
            list_count,
        ))
    }

    /// The batch is durable: moves the connection forward.
    pub fn commit(&mut self, batch: BatchId) -> Result<(), Stale> {
        match std::mem::replace(&mut self.exchange, Exchange::Idle) {
            Exchange::AwaitingCommit {
                batch: awaited,
                requested_end,
                pos,
                list_count,
            } if awaited == batch => {
                self.pos = Some(pos);
                self.failures = Failures::default();
                if let (Some(rooms), Some(requested_end)) = (&mut self.rooms, requested_end) {
                    rooms.running = rooms.window != ListWindow::Priming;
                    rooms.window = rooms.window.after_answer(requested_end, list_count);
                    rooms.list_count = list_count.or(rooms.list_count);
                }
                Ok(())
            }
            other => {
                self.exchange = other;
                Err(Stale)
            }
        }
    }

    /// The batch was only looked at. Nothing of it is taken in, so the
    /// position stays, and it counts as no step forward: failures that came
    /// before it still add up with those after.
    pub fn set_aside(&mut self, batch: BatchId) -> Result<(), Stale> {
        match self.exchange {
            Exchange::AwaitingCommit { batch: awaited, .. } if awaited == batch => {
                self.exchange = Exchange::Idle;
                Ok(())
            }
            _ => Err(Stale),
        }
    }

    /// The batch could not be stored. The next request repeats the position,
    /// so the server sends its data again.
    pub fn abandon(&mut self, batch: BatchId) -> Result<Recovery, Stale> {
        match self.exchange {
            Exchange::AwaitingCommit { batch: awaited, .. } if awaited == batch => {
                self.exchange = Exchange::Idle;
                if let Some(rooms) = &mut self.rooms {
                    rooms.back_to_priming();
                }
                Ok(Recovery::Retry(self.backoff(None)))
            }
            _ => Err(Stale),
        }
    }

    /// Takes in the failure of the request `token`. Only
    /// [`SyncFailure::UnknownPos`], and a 500 to the e2ee connection's
    /// position, touch the position, however often and however long anything
    /// else goes wrong.
    pub fn on_failure(
        &mut self,
        token: RequestToken,
        failure: SyncFailure,
    ) -> Result<Recovery, Stale> {
        let sent = self.take_answered(token)?;
        if let Some(rooms) = &mut self.rooms {
            rooms.back_to_priming();
        }

        self.failures.last = Some(failure.clone());
        Ok(match failure {
            SyncFailure::UnknownPos => self.reset(),
            // Continuwuity fails every request at a position that falls between
            // a room's create event and the next one with a 500 and never with
            // M_UNKNOWN_POS, and the position outlives restarts here. A new
            // e2ee session loses nothing, as the to-device token is the crypto
            // store's and device lists are queried again for a new session.
            SyncFailure::Unavailable { status: 500 }
                if sent.carried_pos && self.conn_id == E2EE_CONNECTION =>
            {
                self.reset()
            }
            SyncFailure::InvalidSession => Recovery::SessionInvalid,
            SyncFailure::RateLimited { retry_after } => Recovery::Retry(self.backoff(retry_after)),
            SyncFailure::Transport | SyncFailure::Malformed { .. } => {
                self.failures.pending = true;
                Recovery::Offline
            }
            SyncFailure::Unavailable { .. } => {
                self.count_while_reachable();
                Recovery::Retry(self.backoff(None))
            }
            SyncFailure::Rejected { .. } => {
                self.count_while_reachable();
                Recovery::Rejected(self.backoff(None))
            }
        })
    }

    /// The probe after [`Recovery::Offline`] found the server up.
    pub fn on_reachable(&mut self) {
        if std::mem::take(&mut self.failures.pending) {
            self.count_while_reachable();
        }
    }

    /// Gives up on the request `token` without an answer. A request cancelled
    /// this way says nothing about the server, so the window stays.
    pub fn cancel(&mut self, token: RequestToken) -> Result<(), Stale> {
        self.take_answered(token)?;
        Ok(())
    }

    /// Sync was stopped on purpose, e.g. the app went to the background.
    /// Whatever was going on is dropped, so a batch already stored has to be
    /// committed first; a new run starts with the small window, from the
    /// committed position.
    pub fn stop(&mut self) {
        self.exchange = Exchange::Idle;
        if let Some(rooms) = &mut self.rooms {
            rooms.back_to_priming();
        }
    }

    /// Gives `room_id` a room subscription, dropping the one opened longest
    /// ago if too many are open. Does nothing on the e2ee connection.
    pub fn open_room(&mut self, room_id: &RoomId) -> SubscriptionChange {
        self.change_subscriptions(|subscriptions| subscriptions.open(room_id))
    }

    /// Keeps `rooms` subscribed however many others are opened meanwhile.
    /// Does nothing on the e2ee connection.
    pub fn set_pinned_rooms(&mut self, rooms: BTreeSet<OwnedRoomId>) -> SubscriptionChange {
        self.change_subscriptions(|subscriptions| subscriptions.set_pinned(rooms))
    }

    fn change_subscriptions(
        &mut self,
        change: impl FnOnce(&mut Subscriptions),
    ) -> SubscriptionChange {
        let Some(rooms) = &mut self.rooms else {
            return SubscriptionChange::default();
        };
        let before = rooms.subscriptions.rooms();
        change(&mut rooms.subscriptions);
        let after = rooms.subscriptions.rooms();
        if before == after {
            return SubscriptionChange::default();
        }

        // The small window answers at once, so nothing is held back then.
        let interrupt = match self.exchange {
            Exchange::AwaitingAnswer { token, .. } if rooms.window != ListWindow::Priming => {
                Some(token)
            }
            _ => None,
        };
        SubscriptionChange {
            added: after.difference(&before).cloned().collect(),
            interrupt,
        }
    }

    fn take_answered(&mut self, token: RequestToken) -> Result<Sent, Stale> {
        match std::mem::replace(&mut self.exchange, Exchange::Idle) {
            Exchange::AwaitingAnswer {
                token: awaited,
                sent,
            } if awaited == token => Ok(sent),
            other => {
                self.exchange = other;
                Err(Stale)
            }
        }
    }

    fn count_while_reachable(&mut self) {
        let failures = &mut self.failures;
        failures.while_reachable = failures.while_reachable.saturating_add(1);
    }

    fn backoff(&mut self, earliest: Option<EarliestRetry>) -> Backoff {
        let backoff = Backoff::nth(self.failures.retries, earliest);
        self.failures.retries = self.failures.retries.saturating_add(1);
        backoff
    }

    fn reset(&mut self) -> Recovery {
        self.pos = None;
        self.failures = Failures::default();
        if let Some(rooms) = &mut self.rooms {
            rooms.list_count = None;
        }
        Recovery::ResetConnection
    }
}
