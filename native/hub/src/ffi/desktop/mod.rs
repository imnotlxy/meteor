//! Meteor on the session bus of a Linux desktop, for the app: the
//! notifications of rooms and ringing calls, and UnifiedPush. D-Bus is spoken
//! by `meteor-dbus`, which the helper that stands in for the app while it
//! does not run shares; here is what the app adds to it, and the commands in
//! `commands/desktop.rs` are how Dart asks for it. What the user does with a
//! notification, and what a distributor says, go to Dart as events.
//!
//! Everything here outlives a hot restart of the Dart side along with the
//! runtime: the connections, the names owned on the bus and the
//! notifications that are up. So starting again finds what is there and
//! takes it over instead of connecting anew, see [`start`].
//!
//! # The order of what changes the desktop
//!
//! What the desktop shows changes on its own tasks: Dart's commands (what it
//! alone knows of the app, a message to show, change or take back, a line the
//! user wrote, a room or all rooms to close, the notification of a call),
//! sync telling of an event, the reads that close a room, the user's clicks,
//! the server's answers and signals, the connection coming and going, and a
//! hot restart. Each of these takes effect in one step, and the steps happen
//! in this order:
//!
//! 1. What Dart asks and what sync tells of takes a turn ([`Issued`]) the
//!    moment it is issued, Dart's as its command is called and sync's as its
//!    event goes out, and takes its first step once every turn before it is
//!    over. That step reads and changes what the next one goes by (what Dart
//!    said of the app, the rooms' conversations, which calls are wanted)
//!    and hands the server what is to go out, all under one lock; then the
//!    turn is over. Nothing waits for the server in its turn.
//! 2. Whatever then waits, for how an event stands, for a picture, for the
//!    mark that tells nobody told of the event yet, carries what it found
//!    out with it and takes effect only if nothing changed it meanwhile: a
//!    room closed since stops it, and the lines it would show are asked
//!    about again right before they go out (`rooms.rs`).
//! 3. The server gets notifications and closes in the order of those steps,
//!    and an answer, the connection coming up or the next notification
//!    waiting for an answer goes out only under a token that a close takes
//!    away in its own step (`meteor_dbus::server`).
//!
//! What the user does with a notification, and what the server says, go to
//! Dart as events and come back as commands, which take their turns then.
//! Sync's events that come before the desktop is started and Dart said what
//! it knows are kept until then, and judged anew.

mod conversation;
mod rooms;

pub(crate) use conversation::{Line, Message};
pub(crate) use rooms::{Ask, Issued, Knows, OwnLine, Rooms};

use super::events::{emit_desktop_call_pressed, emit_desktop_notification, emit_unified_push};
use futures_util::{FutureExt, future::BoxFuture};
use meteor_dbus::{
    Bus, CallLabels, CallPress, CallPressed, NotifiedCall, Record, portal,
    server::{self, Notifications},
    unifiedpush::{self, Connector},
};
use meteor_dto::{
    AccountId, DesktopCallPress, DesktopCallPressData, DesktopNotificationDeed,
    DesktopNotificationEventData, HubError, IncomingCallKindData, NotificationActionData,
    NotificationNewsData, PushNotificationData, UnifiedPushDistributorData,
    UnifiedPushDistributorsData, UnifiedPushEventData, UnifiedPushNews, UnifiedPushReachData,
    UnifiedPushRegistrationData,
};
use meteor_matrix::{
    accounts::{Account, GlobalSettings},
    notify::{self, Mark, NotificationScope},
    ops,
};
use std::{
    collections::VecDeque,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError},
};
use tokio::sync::mpsc::UnboundedReceiver;

/// Where the notifications of calls are written down while they are up, by
/// the way they go out.
const SERVER_CALL_RECORD: &str = "call_notifications.json";
const PORTAL_CALL_RECORD: &str = "portal_call_notifications.json";

/// How many events sync told of before the desktop was ready are kept for
/// then, the latest.
const KEPT_UNTIL_READY: usize = 64;

pub(crate) struct Desktop {
    notifications: Arc<Notifications>,
    pub(crate) rooms: Arc<Rooms>,
    /// In a Flatpak sandbox the notifications of calls go through the
    /// portal, which can show them as calls; elsewhere through the
    /// notification server the messages use.
    portal_calls: Option<portal::CallNotifications>,
}

/// An event sync told of, kept until the desktop is ready for it.
type Kept = (AccountId, NotificationNewsData);

/// The desktop of the process, and what Dart said of the app.
pub(crate) struct Shell {
    desktop: OnceLock<Desktop>,
    presence: Mutex<Option<Presence>>,
    kept: Mutex<VecDeque<Kept>>,
}

static SHELL: Shell = Shell::new();
static UNIFIED_PUSH: Mutex<Option<Arc<Connector>>> = Mutex::new(None);

pub(crate) fn shell() -> &'static Shell {
    &SHELL
}

/// Brings the notifications up for the Dart side that asks, which must run on
/// the runtime. The first time connects, ahead of the first notification and
/// without waiting for the bus. Every later time is a hot restart: the
/// connection, its signals and the notifications of rooms that are up stay
/// as they are, and only the notifications of calls are taken back, as the
/// calls of the Dart side before are not this one's, which shows those that
/// still ring anew. They are taken out at once, before the new side can show
/// any; only telling the server goes on after.
pub(crate) fn start(data_dir: &str) {
    if let Some(desktop) = SHELL.desktop.get() {
        tokio::spawn(desktop.take_back_calls_now());
        return;
    }
    let mut started = None;
    let desktop = SHELL.desktop.get_or_init(|| {
        let data_dir = Path::new(data_dir);
        let bus = Bus::session();
        let through_portal = meteor_dbus::in_flatpak();
        // The record of the way that is not used stays unread: nothing of
        // it can be up.
        let server_record =
            (!through_portal).then(|| Record::at(data_dir.join(SERVER_CALL_RECORD)));
        let (notifications, events) = Notifications::new(bus.clone(), server_record);
        let (portal_calls, presses) = match through_portal {
            true => {
                let record = Record::at(data_dir.join(PORTAL_CALL_RECORD));
                let (calls, presses) = portal::CallNotifications::new(bus, Some(record));
                (Some(calls), Some(presses))
            }
            false => (None, None),
        };
        started = Some((events, presses));
        Desktop::over(Arc::new(notifications), portal_calls)
    });
    if let Some((events, presses)) = started {
        tokio::spawn(pass_on(events, Arc::clone(&desktop.rooms)));
        if let Some(presses) = presses {
            tokio::spawn(pass_on_presses(presses));
        }
        // A bus that never answers must not hold up the launch.
        tokio::spawn(desktop.notifications.start());
        if let Some(calls) = &desktop.portal_calls {
            tokio::spawn(calls.start());
        }
        tell_again(SHELL.take_kept_if_ready());
    }
}

/// The desktop as [`start`] brought it up.
pub(crate) fn started() -> Result<&'static Desktop, HubError> {
    SHELL.started()
}

impl Desktop {
    pub(crate) fn over(
        notifications: Arc<Notifications>,
        portal_calls: Option<portal::CallNotifications>,
    ) -> Self {
        Self {
            rooms: Arc::new(Rooms::new(Arc::clone(&notifications))),
            notifications,
            portal_calls,
        }
    }

    /// Takes the notifications of the calls there are now out of what is
    /// shown at once; the future tells the server.
    pub(crate) fn take_back_calls_now(&self) -> BoxFuture<'static, ()> {
        let from_server = self.notifications.close_calls_now();
        let from_portal = self
            .portal_calls
            .as_ref()
            .map(|calls| calls.close_all_now());
        async move {
            from_server.await;
            if let Some(from_portal) = from_portal {
                from_portal.await;
            }
        }
        .boxed()
    }

    /// Whether the desktop took the notification; one it refused, or that
    /// could not reach it, is not up. Wanted before it returns.
    fn show_call_now(
        &self,
        call: NotifiedCall,
        title: &str,
        body: &str,
        labels: CallLabels,
        rings_here: bool,
    ) -> BoxFuture<'static, bool> {
        match &self.portal_calls {
            Some(calls) => calls.show_call_now(call, title, body, labels, rings_here),
            None => self
                .notifications
                .show_call_now(call, title, body, labels, rings_here),
        }
    }

    fn close_call_now(&self, call_id: &str) -> BoxFuture<'static, ()> {
        match &self.portal_calls {
            Some(calls) => calls.close_call_now(call_id),
            None => self.notifications.close_call_now(call_id),
        }
    }
}

impl Shell {
    const fn new() -> Self {
        Self {
            desktop: OnceLock::new(),
            presence: Mutex::new(None),
            kept: Mutex::new(VecDeque::new()),
        }
    }

    /// One of a test's own, over `desktop`.
    #[cfg(test)]
    pub(crate) fn over(desktop: Desktop) -> Self {
        let shell = Self::new();
        let _ = shell.desktop.set(desktop);
        shell
    }

    pub(crate) fn started(&self) -> Result<&Desktop, HubError> {
        self.desktop
            .get()
            .ok_or_else(|| HubError::invalid("The desktop notifications are not started"))
    }

    fn presence_now(&self) -> MutexGuard<'_, Option<Presence>> {
        self.presence.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// What Dart said last, and before it said anything, that nothing shows.
    pub(crate) fn presence(&self) -> Presence {
        self.presence_now().clone().unwrap_or_default()
    }

    /// The events sync told of before now, once both the desktop is started
    /// and Dart said what it knows.
    fn take_kept_if_ready(&self) -> Vec<Kept> {
        if self.desktop.get().is_none() || self.presence_now().is_none() {
            return Vec::new();
        }
        self.kept
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .drain(..)
            .collect()
    }

    fn keep(&self, account_id: &AccountId, news: &NotificationNewsData) {
        let mut kept = self.kept.lock().unwrap_or_else(PoisonError::into_inner);
        if kept.len() == KEPT_UNTIL_READY {
            kept.pop_front();
        }
        kept.push_back((account_id.clone(), news.clone()));
    }

    /// Takes what Dart says in its turn. A room opened in front loses its
    /// notification in that same turn, before whatever comes next. The
    /// events sync told of while it was not ready are given back, to be told
    /// of again now.
    pub(crate) async fn set_presence(&self, presence: Presence, issued: Issued) -> Vec<Kept> {
        issued.turn().await;
        let opened = presence
            .open_room_id
            .clone()
            .filter(|_| presence.in_front && presence.shows);
        *self.presence_now() = Some(presence);
        let closing = match (opened, self.desktop.get()) {
            (Some(room_id), Some(desktop)) => Some(desktop.rooms.close_now(&room_id)),
            _ => None,
        };
        let kept = self.take_kept_if_ready();
        drop(issued);
        if let Some(closing) = closing {
            closing.await;
        }
        kept
    }

    /// Tells of what sync brought the moment Rust says to, which on Linux is
    /// Rust's to show from the first step to the last: the app shows nothing
    /// of it itself. What Dart said of the app is read in its turn.
    pub(crate) async fn tell(
        &self,
        knows: &dyn Knows,
        account_id: &AccountId,
        news: &NotificationNewsData,
        issued: Issued,
    ) {
        issued.turn().await;
        let presence = self.presence_now().clone();
        let (Some(desktop), Some(presence)) = (self.desktop.get(), presence) else {
            self.keep(account_id, news);
            return;
        };
        let Some(labels) = presence.labels.clone().filter(|_| presence.shows) else {
            return;
        };
        let rooms = &desktop.rooms;
        let content = &news.notification;
        let room_id = content.room_id.clone();
        match news.action {
            NotificationActionData::Tell => {
                if presence.in_front && presence.open_room_id.as_deref() == Some(&room_id) {
                    rooms.close(&room_id, issued).await;
                    return;
                }
                let ask = Ask {
                    room_id,
                    event_id: Some(content.event_id.clone()),
                    message: None,
                    standing: Some(presence.alerted_calls.clone()),
                    in_place_of_withdrawn: false,
                    labels,
                };
                if let Err(error) = rooms.show(knows, ask, issued).await {
                    eprintln!("meteor: a notification was not shown: {}", error.message);
                }
            }
            NotificationActionData::Replace => {
                let message = Message::of(content, rooms::now_millis());
                let rings_with_alerts = content
                    .ringing
                    .as_ref()
                    .is_some_and(|call| presence.alerted_calls.contains(&call.kind));
                if rings_with_alerts {
                    // The call's alerts tell of it now, a key or the
                    // caller's membership having come after its message
                    // was shown.
                    rooms
                        .withdraw(&room_id, &message.line, labels, issued)
                        .await;
                } else if !message.is_unreadable {
                    rooms.replace(&message, labels, issued).await;
                }
            }
            NotificationActionData::Withdraw => {
                let message = Message::of(content, rooms::now_millis());
                rooms
                    .withdraw(&room_id, &message.line, labels, issued)
                    .await;
            }
        }
    }

    /// Shows the notification of a ringing call, in its turn among what is
    /// asked of the desktop.
    pub(crate) async fn show_call(
        &self,
        call: NotifiedCall,
        title: &str,
        body: &str,
        labels: CallLabels,
        rings_here: bool,
        issued: Issued,
    ) -> Result<bool, HubError> {
        issued.turn().await;
        let showing = self
            .started()?
            .show_call_now(call, title, body, labels, rings_here);
        drop(issued);
        Ok(showing.await)
    }

    pub(crate) async fn close_call(&self, call_id: &str, issued: Issued) -> Result<(), HubError> {
        issued.turn().await;
        let closing = self.started()?.close_call_now(call_id);
        drop(issued);
        closing.await;
        Ok(())
    }
}

/// Takes what Dart says of the app, and tells of what sync told of while
/// the desktop was not ready.
pub(crate) async fn set_presence(presence: Presence, issued: Issued) {
    let kept = SHELL.set_presence(presence, issued).await;
    tell_again(kept);
}

fn tell_again(kept: Vec<Kept>) {
    for (account_id, news) in kept {
        tell_of(&account_id, &news);
    }
}

fn call_event(pressed: CallPressed) -> DesktopCallPressData {
    DesktopCallPressData {
        account_id: pressed.call.account_id,
        room_id: pressed.call.room_id,
        call_id: pressed.call.call_id,
        press: match pressed.press {
            CallPress::Open => DesktopCallPress::Open,
            CallPress::Answer => DesktopCallPress::Answer,
            CallPress::Decline => DesktopCallPress::Decline,
        },
        activation_token: pressed.activation_token,
    }
}

/// Hands what the user does with the notifications to Dart, each press on a
/// room's with what its notification leads to by now.
async fn pass_on(mut events: UnboundedReceiver<server::Event>, rooms: Arc<Rooms>) {
    while let Some(event) = events.recv().await {
        let (deed, room_id, text) = match event {
            server::Event::Opened { room_id } => (DesktopNotificationDeed::Opened, room_id, None),
            server::Event::MarkedRead { room_id } => {
                (DesktopNotificationDeed::MarkedRead, room_id, None)
            }
            server::Event::Replied { room_id, text } => {
                (DesktopNotificationDeed::Replied, room_id, Some(text))
            }
            server::Event::Dismissed { room_id } => {
                rooms.dismissed(&room_id);
                continue;
            }
            server::Event::Call(pressed) => {
                emit_desktop_call_pressed(call_event(pressed));
                continue;
            }
        };
        let (target, conversation) = rooms.target_of(&room_id);
        emit_desktop_notification(DesktopNotificationEventData {
            deed,
            target,
            text,
            conversation,
        });
    }
}

async fn pass_on_presses(mut presses: UnboundedReceiver<CallPressed>) {
    while let Some(pressed) = presses.recv().await {
        emit_desktop_call_pressed(call_event(pressed));
    }
}

/// What only Dart knows of whether a notification may show, as it last said:
/// whether it shows notifications at all (it is started and signed in),
/// whether the app is in front and which room it shows, whether the user
/// wants notifications while it is in front, and which calls its own alerts
/// tell of. Nothing shows until Dart said, which it does again after a hot
/// restart.
#[derive(Clone, Default)]
pub(crate) struct Presence {
    pub(crate) shows: bool,
    pub(crate) in_front: bool,
    pub(crate) open_room_id: Option<String>,
    pub(crate) notifies_in_front: bool,
    pub(crate) alerted_calls: Vec<IncomingCallKindData>,
    /// The words on a room's notification, in the language of the app.
    pub(crate) labels: Option<server::RoomLabels>,
}

impl Presence {
    /// Whether the app leaves a message of `room_id` to show.
    fn allows(&self, room_id: &str) -> bool {
        if !self.shows {
            return false;
        }
        if self.in_front {
            return self.open_room_id.as_deref() != Some(room_id) && self.notifies_in_front;
        }
        true
    }
}

/// Tells of what sync brought, as the account `account_id` in front told of
/// it: in its place after whatever was asked of the desktop before.
pub(crate) fn tell_of(account_id: &AccountId, news: &NotificationNewsData) {
    let Ok(runtime) = tokio::runtime::Handle::try_current() else {
        return;
    };
    // Taken now, so that what Dart asks next, such as closing the room once
    // it is read, comes after this.
    let issued = Issued::after_dart();
    let (account_id, news) = (account_id.clone(), news.clone());
    runtime.spawn(async move {
        let manager = super::accounts::manager();
        let Some(account) = manager.account(&account_id) else {
            return;
        };
        let knows = OfAccount::new(&account, manager.settings());
        SHELL.tell(&knows, &account_id, &news, issued).await;
    });
}

/// What showing a room's notification asks of the running account.
pub(crate) struct OfAccount<'a> {
    account: &'a Arc<Account>,
    settings: &'a GlobalSettings,
    shell: &'a Shell,
}

impl<'a> OfAccount<'a> {
    pub(crate) fn new(account: &'a Arc<Account>, settings: &'a GlobalSettings) -> Self {
        Self {
            account,
            settings,
            shell: &SHELL,
        }
    }
}

impl Knows for OfAccount<'_> {
    fn account_id(&self) -> Option<String> {
        self.account.dir().id().map(str::to_owned)
    }

    fn standing<'a>(
        &'a self,
        room_id: &'a str,
        event_id: &'a str,
    ) -> BoxFuture<'a, Result<PushNotificationData, HubError>> {
        async move {
            Ok(ops::standing_notification(self.account, room_id, event_id).await?)
        }
        .boxed()
    }

    fn may_show(&self, room_id: &str, is_mention: bool) -> bool {
        // A process the app never told its switches reads the settings file
        // where the event is judged.
        let switches_allow = self
            .settings
            .notification_switches()
            .is_none_or(|switches| switches.enabled && (is_mention || !switches.mentions_only));
        switches_allow && self.shell.presence().allows(room_id)
    }

    fn picture<'a>(&'a self, avatar_url: &'a str) -> BoxFuture<'a, Option<String>> {
        async move {
            ops::notification_avatar(self.account, avatar_url)
                .await
                .ok()
                .flatten()
        }
        .boxed()
    }

    fn is_first_to_tell<'a>(&'a self, room_id: &'a str, event_id: &'a str) -> BoxFuture<'a, bool> {
        async move {
            let dir = self.account.dir();
            let Some(app_dir) = dir.app_dir() else {
                return true;
            };
            let scope = NotificationScope {
                app_dir: app_dir.to_owned(),
                account_id: dir.id().map(str::to_owned),
            };
            let (room_id, event_id) = (room_id.to_owned(), event_id.to_owned());
            let marked =
                tokio::task::spawn_blocking(move || notify::mark_told(&scope, &room_id, &event_id))
                    .await;
            match marked {
                // Told of as before there were marks where it can't be
                // marked.
                Ok(Ok(mark)) => mark != Some(Mark::Again),
                Ok(Err(error)) => {
                    eprintln!("meteor: marking an event as told of failed: {error}");
                    true
                }
                Err(_) => true,
            }
        }
        .boxed()
    }
}

/// The connector of the process, which owns the app's UnifiedPush name on
/// the bus for as long as the app uses UnifiedPush. One Dart side after
/// another uses the same one: after a hot restart the name is still owned,
/// and is not asked for again.
fn unified_push(data_dir: &str) -> Arc<Connector> {
    let mut connector = UNIFIED_PUSH.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some(connector) = connector.as_ref() {
        return Arc::clone(connector);
    }
    let (made, events) = Connector::new(
        Bus::session(),
        unifiedpush::SERVICE,
        PathBuf::from(data_dir),
    );
    let made = Arc::new(made);
    tokio::spawn(pass_on_unified_push(events));
    *connector = Some(Arc::clone(&made));
    made
}

async fn pass_on_unified_push(mut events: UnboundedReceiver<unifiedpush::Event>) {
    while let Some(event) = events.recv().await {
        let (news, endpoint, reason) = match event {
            unifiedpush::Event::NewEndpoint(endpoint) => {
                (UnifiedPushNews::NewEndpoint, Some(endpoint), None)
            }
            unifiedpush::Event::Unregistered => (UnifiedPushNews::Unregistered, None, None),
            unifiedpush::Event::RegistrationFailed(reason) => {
                (UnifiedPushNews::RegistrationFailed, None, reason)
            }
            unifiedpush::Event::DistributorBack => (UnifiedPushNews::DistributorBack, None, None),
            // The app is running, so sync tells of the event already.
            unifiedpush::Event::Message(_) => continue,
        };
        emit_unified_push(UnifiedPushEventData {
            news,
            endpoint,
            reason,
        });
    }
}

pub(crate) async fn unified_push_distributors(data_dir: &str) -> UnifiedPushDistributorsData {
    match unified_push(data_dir).distributors().await {
        Ok(distributors) => UnifiedPushDistributorsData {
            available: true,
            distributors: distributors
                .into_iter()
                .map(|distributor| UnifiedPushDistributorData {
                    id: distributor.id,
                    name: distributor.name,
                })
                .collect(),
        },
        Err(error) => {
            eprintln!("meteor: {error}");
            UnifiedPushDistributorsData::default()
        }
    }
}

pub(crate) fn unified_push_registration(data_dir: &str) -> UnifiedPushRegistrationData {
    let registration = unified_push(data_dir).registration();
    UnifiedPushRegistrationData {
        distributor: registration.distributor,
        endpoint: registration.endpoint,
        ended: registration.ended,
    }
}

fn reach(result: Result<(), unifiedpush::Unavailable>) -> UnifiedPushReachData {
    if let Err(error) = &result {
        eprintln!("meteor: {error}");
    }
    UnifiedPushReachData {
        available: result.is_ok(),
    }
}

pub(crate) async fn unified_push_register(
    data_dir: &str,
    distributor: &str,
) -> UnifiedPushReachData {
    reach(unified_push(data_dir).register(distributor).await)
}

pub(crate) async fn unified_push_unregister(data_dir: &str) -> UnifiedPushReachData {
    reach(unified_push(data_dir).unregister().await)
}

/// Lets go of the name on the bus, which the next call takes again.
pub(crate) async fn unified_push_close() {
    let connector = UNIFIED_PUSH
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone();
    if let Some(connector) = connector {
        connector.close().await;
    }
}

#[cfg(test)]
#[path = "mod_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "interleaved_tests.rs"]
mod interleaved;
