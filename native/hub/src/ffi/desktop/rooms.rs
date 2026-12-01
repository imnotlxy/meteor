//! The notifications of rooms on Linux: each a conversation of the room's
//! latest messages, shown by Rust from the moment an event is to be told of.
//!
//! [`Rooms::show`] is one step where the other systems take three. It asks
//! how the event stands, as the room may have been read, left or muted since
//! sync told of it; fetches the room's picture unless there is one; takes the
//! event's mark (`notify/told.rs`), so that nothing else tells of it as well;
//! and only then has the notification server show it.
//!
//! What goes out is decided in one step under the lock of the state, which
//! also hands the notification to the server ([`Notifications::show_now`]),
//! so the server gets them in the order they were decided, and a close
//! decided later always comes after:
//!
//! - A line Rust told of is added at once, unconfirmed: nothing shows it yet.
//!   Whatever is about to alert the user, the show of this line or of a
//!   newer one, first asks again about every unconfirmed line, after every
//!   wait of its own, and leaves out those read or muted by then. So a
//!   line goes out only as Rust has it right before, whoever sends it.
//! - Every show and close of a room moves it on. A show that finds its room
//!   moved on before its line was added gives way, to the newer event or the
//!   close; once added, only a close stops it, and a newer show sends the
//!   line along with its own.
//! - What changes lines already shown, a decrypted line or one taken back,
//!   shows only what was shown before, without alerting anyone.

use super::conversation::{Conversation, Line, Message, Stage};
use futures_util::future::{BoxFuture, join_all};
use meteor_dbus::{
    Image,
    server::{Notifications, RoomLabels},
};
use meteor_dto::{
    DesktopNotificationTargetData, DesktopShownData, HubError, IncomingCallKindData,
    PushNotificationData, PushNotificationStatus,
};
use meteor_matrix::ops::Turn as IssueTurn;
use std::{
    collections::HashMap,
    path::Path,
    sync::{Arc, Mutex, MutexGuard, PoisonError},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio_util::sync::CancellationToken;

/// How long a notification waits for the picture of its room, without which
/// it then goes.
const PICTURE_TIMEOUT: Duration = Duration::from_secs(4);

/// What showing a room's notification asks of the account it is of.
pub(crate) trait Knows: Send + Sync {
    /// The account in front, which a notification that names none is of.
    fn account_id(&self) -> Option<String>;

    /// What there is to tell of the event right now.
    fn standing<'a>(
        &'a self,
        room_id: &'a str,
        event_id: &'a str,
    ) -> BoxFuture<'a, Result<PushNotificationData, HubError>>;

    /// Whether the app has nothing against showing a message of the room at
    /// this moment: the switches for notifications as it has them, and
    /// whether it shows the room in front.
    fn may_show(&self, room_id: &str, is_mention: bool) -> bool;

    /// The file of a small picture of `avatar_url`, fetched unless it is
    /// kept already.
    fn picture<'a>(&'a self, avatar_url: &'a str) -> BoxFuture<'a, Option<String>>;

    /// Marks the event as told of, and says whether nothing told of it
    /// before.
    fn is_first_to_tell<'a>(&'a self, room_id: &'a str, event_id: &'a str) -> BoxFuture<'a, bool>;
}

/// The place of a change of what the desktop shows among all of them, in the
/// order they were issued: by Dart, or by Rust as sync told of an event. Each
/// runs as a task of its own, so each waits for its turn before its first
/// step, the one that changes what the next one goes by, and lets the next
/// one go right after; none waits for an answer of the server meanwhile.
pub(crate) struct Issued(Option<IssueTurn>);

impl Issued {
    pub(crate) fn at(turn: Option<IssueTurn>) -> Self {
        Self(turn)
    }

    /// For a test, where nothing else is asked meanwhile.
    #[cfg(test)]
    pub(crate) fn now() -> Self {
        Self(None)
    }

    /// Takes a place after everything asked of the notifications so far, for
    /// what Rust does on its own.
    pub(crate) fn after_dart() -> Self {
        Self(Some(crate::ffi::commands::desktop_issue_turn()))
    }

    pub(crate) async fn turn(&self) {
        if let Some(turn) = &self.0 {
            turn.wait().await;
        }
    }
}

/// A message to show.
pub(crate) struct Ask {
    pub(crate) room_id: String,
    pub(crate) event_id: Option<String>,
    /// The message as the caller has it. `None` to show the event as it
    /// stands, for which `standing` has to be given.
    pub(crate) message: Option<Message>,
    /// Asks how the event stands before showing it, and leaves it to the
    /// alerts of a call where it rings with one of these kinds.
    pub(crate) standing: Option<Vec<IncomingCallKindData>>,
    /// Tells of a message again that was taken back, which still marks it
    /// for the ways that come after.
    pub(crate) in_place_of_withdrawn: bool,
    pub(crate) labels: RoomLabels,
}

/// Which notification a line the user wrote from one goes to.
pub(crate) struct OwnLine {
    pub(crate) account_id: Option<String>,
    pub(crate) room_id: String,
    /// The conversation the user wrote in, as its event named it.
    pub(crate) conversation: Option<u64>,
    pub(crate) text: String,
}

/// The picture last made of a room's avatar.
struct Prepared {
    path: String,
    avatar_url: String,
    image: Image,
}

#[derive(Default)]
struct State {
    conversations: HashMap<String, Conversation>,
    /// Advanced by every show and close of a room. A show still asking how
    /// its event stands gives way once it moved on.
    generations: HashMap<String, u64>,
    /// Advanced by every close of a room, which stops whatever show of it
    /// is under way.
    closes: HashMap<String, u64>,
    close_all_generation: u64,
    /// Ends when the latest show of each room that is yet to end does.
    under_way: HashMap<String, CancellationToken>,
    /// The event each room's show under way has yet to find standing.
    asked: HashMap<String, String>,
    prepared: HashMap<String, Prepared>,
    latest_loads: HashMap<String, u64>,
    counted: u64,
}

impl State {
    fn next_id(&mut self) -> u64 {
        self.counted += 1;
        self.counted
    }

    fn conversation(&mut self, room_id: &str) -> &mut Conversation {
        if !self.conversations.contains_key(room_id) {
            let id = self.next_id();
            self.conversations
                .insert(room_id.to_owned(), Conversation::new(id));
        }
        match self.conversations.get_mut(room_id) {
            Some(conversation) => conversation,
            None => unreachable!("inserted above"),
        }
    }
}

pub(crate) struct Rooms {
    notifications: Arc<Notifications>,
    state: Mutex<State>,
    /// Holds back the next read of a picture from its file: the first
    /// cancelled once it is held, the second to let it go.
    #[cfg(test)]
    held_load: Mutex<Option<(CancellationToken, CancellationToken)>>,
}

/// One show's place among its room's.
struct Turn<'a> {
    rooms: &'a Rooms,
    room_id: String,
    generation: u64,
    closes: Option<u64>,
    close_all_generation: u64,
    done: CancellationToken,
}

impl Turn<'_> {
    fn is_superseded(&self, state: &State) -> bool {
        state.generations.get(&self.room_id) != Some(&self.generation) || self.is_closed(state)
    }

    fn is_closed(&self, state: &State) -> bool {
        state.closes.get(&self.room_id).copied() != self.closes
            || state.close_all_generation != self.close_all_generation
    }
}

impl Drop for Turn<'_> {
    fn drop(&mut self) {
        self.done.cancel();
        let mut state = self.rooms.state();
        // A later show of the room put its own in place of these.
        if state
            .under_way
            .get(&self.room_id)
            .is_some_and(CancellationToken::is_cancelled)
        {
            state.under_way.remove(&self.room_id);
        }
        if state.generations.get(&self.room_id) == Some(&self.generation) {
            state.asked.remove(&self.room_id);
        }
    }
}

fn shows(content: &PushNotificationData) -> bool {
    matches!(
        content.status,
        PushNotificationStatus::Event | PushNotificationStatus::Failed
    ) && content.title.is_some()
        && content.body.is_some()
}

pub(super) fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|since| i64::try_from(since.as_millis()).ok())
        .unwrap_or(0)
}

fn not_shown(standing: Option<PushNotificationData>) -> DesktopShownData {
    DesktopShownData {
        shown: false,
        standing,
    }
}

/// What a conversation shows, for the server.
struct Showing {
    title: String,
    body: String,
    image: Option<Image>,
}

impl Rooms {
    pub(crate) fn new(notifications: Arc<Notifications>) -> Self {
        Self {
            notifications,
            state: Mutex::default(),
            #[cfg(test)]
            held_load: Mutex::default(),
        }
    }

    #[cfg(test)]
    pub(super) fn hold_next_load(&self) -> (CancellationToken, CancellationToken) {
        let held = (CancellationToken::new(), CancellationToken::new());
        *self
            .held_load
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Some(held.clone());
        held
    }

    async fn load(&self, path: &str) -> Option<Image> {
        #[cfg(test)]
        {
            let held = self
                .held_load
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .take();
            if let Some((reached, released)) = held {
                reached.cancel();
                released.cancelled().await;
            }
        }
        load(path).await
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Takes the next turn of the room, and gives the show that had it.
    fn take_turn(
        &self,
        room_id: &str,
        asked: Option<&str>,
    ) -> (Turn<'_>, Option<CancellationToken>) {
        let done = CancellationToken::new();
        let mut state = self.state();
        let generation = state.generations.entry(room_id.to_owned()).or_insert(0);
        *generation += 1;
        let generation = *generation;
        let before = state.under_way.insert(room_id.to_owned(), done.clone());
        match asked {
            Some(event_id) => state.asked.insert(room_id.to_owned(), event_id.to_owned()),
            None => state.asked.remove(room_id),
        };
        let turn = Turn {
            rooms: self,
            room_id: room_id.to_owned(),
            generation,
            closes: state.closes.get(room_id).copied(),
            close_all_generation: state.close_all_generation,
            done,
        };
        (turn, before)
    }

    /// Tells of the message of `ask`, unless something told of it before:
    /// this process or another, such as the helper pushes come to while the
    /// app does not run. A message that reads better now than when it was
    /// told of is then shown as [`Self::replace`] does.
    pub(crate) async fn show(
        &self,
        knows: &dyn Knows,
        ask: Ask,
        issued: Issued,
    ) -> Result<DesktopShownData, HubError> {
        let Ask {
            room_id,
            event_id,
            message,
            standing: confirms,
            in_place_of_withdrawn,
            labels,
        } = ask;
        let asked = confirms.as_ref().and(event_id.as_deref());
        issued.turn().await;
        let (turn, before) = self.take_turn(&room_id, asked);
        drop(issued);

        let mut standing = None;
        let message = match (&confirms, message) {
            (Some(alerted), _) => {
                let Some(event_id) = event_id.as_deref() else {
                    return Err(HubError::invalid("No event to ask about"));
                };
                // Nothing can be said of the event where this fails, the
                // session gone or the store unreadable, and nothing is shown
                // on a guess.
                let content = knows.standing(&room_id, event_id).await?;
                let rings_with_alerts = content
                    .ringing
                    .as_ref()
                    .is_some_and(|call| alerted.contains(&call.kind));
                if !shows(&content)
                    || !knows.may_show(&room_id, content.is_mention)
                    || rings_with_alerts
                {
                    return Ok(not_shown(Some(content)));
                }
                let message = Message::of(&content, now_millis());
                standing = Some(content);
                message
            }
            (None, Some(message)) => message,
            (None, None) => return Err(HubError::invalid("No message to show")),
        };

        let shown_before = {
            let mut state = self.state();
            if turn.is_superseded(&state) {
                return Ok(not_shown(standing));
            }
            let conversation = state.conversation(&room_id);
            // A line on the desktop already stays as it is, unless what it
            // turns out to say replaces it below.
            let shown_before = conversation.stage_of(&message.line) == Some(Stage::Shown);
            if !shown_before {
                // Right away: the next message may overtake this one, and
                // then shows it, once it is confirmed.
                let stage = match confirms {
                    Some(_) => Stage::Unconfirmed,
                    None => Stage::Ready,
                };
                conversation.add(&message, knows.account_id(), stage);
            }
            shown_before
        };

        let image = self.picture_of(knows, &message).await;

        // Before it may turn out superseded: the show that superseded it
        // shows its line too.
        let is_first = match message.event_id.as_deref() {
            Some(event_id) => knows.is_first_to_tell(&room_id, event_id).await,
            None => true,
        };
        if shown_before || !(is_first || in_place_of_withdrawn) {
            if !shown_before {
                self.remove_line(&room_id, &message.line);
            }
            if !message.is_unreadable {
                if let Some(before) = before {
                    before.cancelled().await;
                }
                self.replace_line(&message, labels).await;
            }
            return Ok(not_shown(standing));
        }
        let shown = self.alert(knows, &turn, &message.line, image, labels).await;
        Ok(DesktopShownData { shown, standing })
    }

    /// Has the notification of the room show `own` with what else is ready
    /// by now, unless a close stopped it or a newer show sent it along.
    /// Every unconfirmed line is asked about first, after every wait the
    /// show had, and the notification goes to the server in that same step,
    /// so that it says what stands as it goes out: while the room's last one
    /// awaits its answer, this one waits for it and asks again.
    async fn alert(
        &self,
        knows: &dyn Knows,
        turn: &Turn<'_>,
        own: &Line,
        image: Option<Image>,
        labels: RoomLabels,
    ) -> bool {
        let room_id = turn.room_id.as_str();
        loop {
            let unconfirmed = self
                .state()
                .conversations
                .get(room_id)
                .map(Conversation::unconfirmed)
                .unwrap_or_default();
            let answers = join_all(unconfirmed.into_iter().map(|event_id| async move {
                let still_shows = knows
                    .standing(room_id, &event_id)
                    .await
                    .is_ok_and(|content| {
                        shows(&content) && knows.may_show(room_id, content.is_mention)
                    });
                (event_id, still_shows)
            }))
            .await;

            let sending = {
                let mut state = self.state();
                if turn.is_closed(&state) {
                    return false;
                }
                self.follow_dismissal(&mut state, room_id);
                let Some(conversation) = state.conversations.get_mut(room_id) else {
                    return false;
                };
                let confirmed: Vec<String> = answers
                    .into_iter()
                    .filter(|(event_id, still_shows)| conversation.confirm(event_id, *still_shows))
                    .map(|(event_id, _)| event_id)
                    .collect();
                // Gone, taken back, or sent along by a newer show.
                if conversation.stage_of(own) != Some(Stage::Ready) {
                    return false;
                }
                // Lines yet to be confirmed, of shows that came meanwhile,
                // are left to those.
                let sent = self.notifications.show_now_unless_sending(
                    room_id,
                    &conversation.room_name,
                    &conversation.body(true),
                    labels.clone(),
                    image.clone(),
                );
                match sent.is_ok() {
                    true => {
                        conversation.image = image.clone();
                        conversation.alerted();
                    }
                    false => conversation.unconfirm(&confirmed),
                }
                sent
            };
            match sending {
                Ok(sending) => {
                    sending.await;
                    return true;
                }
                // Asked about again once it is time to go out.
                Err(answered) => answered.await,
            }
        }
    }

    /// Hands what the room shows to the server. Called under the lock of the
    /// state, so that the server gets it in its place among the changes.
    fn send(
        &self,
        room_id: &str,
        showing: Showing,
        labels: RoomLabels,
        silently: bool,
    ) -> BoxFuture<'static, ()> {
        self.notifications.show_now(
            room_id,
            &showing.title,
            &showing.body,
            labels,
            showing.image,
            silently,
        )
    }

    fn remove_line(&self, room_id: &str, line: &Line) {
        if let Some(conversation) = self.state().conversations.get_mut(room_id) {
            conversation.remove_line(line);
        }
    }

    /// The picture a message shows with, of its sender where there is a file
    /// of it already and else of its room. A sender's picture is never
    /// fetched for a notification.
    async fn picture_of(&self, knows: &dyn Knows, message: &Message) -> Option<Image> {
        if let Some(path) = message
            .sender_avatar_path
            .as_deref()
            .filter(|path| !path.is_empty())
            && let Some(image) = self.load(path).await
        {
            return Some(image);
        }
        let room_id = &message.room_id;
        let url = message.avatar_url.as_deref().map(str::trim).unwrap_or("");
        let named = message
            .avatar_path
            .as_deref()
            .filter(|path| !path.is_empty());
        if named.is_none() && url.is_empty() {
            return None;
        }
        let load_token = {
            let mut state = self.state();
            if let Some(cached) = state.prepared.get(room_id)
                && match named {
                    Some(path) => cached.path == path,
                    None => cached.avatar_url == url,
                }
            {
                return Some(cached.image.clone());
            }
            let token = state.next_id();
            state.latest_loads.insert(room_id.clone(), token);
            token
        };
        let path = match named {
            Some(path) => Some(path.to_owned()),
            None => {
                let fetched = tokio::time::timeout(PICTURE_TIMEOUT, knows.picture(url)).await;
                fetched.ok().flatten().filter(|path| !path.is_empty())
            }
        };
        let image = match &path {
            Some(path) => self.load(path).await,
            None => None,
        };
        let mut state = self.state();
        if state.latest_loads.get(room_id) == Some(&load_token) {
            state.latest_loads.remove(room_id);
            if let (Some(path), Some(image)) = (path, &image) {
                state.prepared.insert(
                    room_id.clone(),
                    Prepared {
                        path,
                        avatar_url: url.to_owned(),
                        image: image.clone(),
                    },
                );
            }
        }
        image
    }

    /// Ends once the show of the room that was under way when this was
    /// issued has ended.
    async fn show_under_way(&self, room_id: &str, issued: Issued) {
        issued.turn().await;
        let under_way = self.state().under_way.get(room_id).cloned();
        drop(issued);
        if let Some(under_way) = under_way {
            under_way.cancelled().await;
        }
    }

    /// Has the line of `message`, shown before as encrypted and of the same
    /// sender and moment, say what it turned out to say. It came in earlier
    /// to the user, so nothing alerts them, and a notification they took
    /// away stays away. Messages shown since stay as they are, and a click
    /// still leads to the latest of them.
    pub(crate) async fn replace(&self, message: &Message, labels: RoomLabels, issued: Issued) {
        // The key may overtake the notification it opens, which has yet to
        // show and would then look taken away.
        self.show_under_way(&message.room_id, issued).await;
        self.replace_line(message, labels).await;
    }

    async fn replace_line(&self, message: &Message, labels: RoomLabels) {
        let room_id = &message.room_id;
        let sending = {
            let mut state = self.state();
            self.follow_dismissal(&mut state, room_id);
            if !self.notifications.shows(room_id) {
                return;
            }
            let Some(conversation) = state.conversations.get_mut(room_id) else {
                return;
            };
            // A line yet to go out goes as it reads by then.
            if conversation.replace_line(message.line.clone()) != Some(Stage::Shown) {
                return;
            }
            let showing = Showing {
                title: conversation.room_name.clone(),
                body: conversation.body(false),
                image: conversation.image.clone(),
            };
            self.send(room_id, showing, labels, true)
        };
        sending.await;
    }

    /// Takes `line` out of its room's notification, for a message that
    /// turned out to be told of otherwise, as a call is by its own alerts, or
    /// that was redacted. The notification goes once nothing it shows is
    /// left; messages shown since stay, without alerting anyone again, and
    /// one on its way still comes as it would have.
    pub(crate) async fn withdraw(
        &self,
        room_id: &str,
        line: &Line,
        labels: RoomLabels,
        issued: Issued,
    ) {
        issued.turn().await;
        let sending = {
            let mut state = self.state();
            // A show that has yet to find how this very event stands has
            // its answer here.
            let asks_about_it = line
                .event_id
                .as_ref()
                .is_some_and(|event_id| state.asked.get(room_id) == Some(event_id));
            if asks_about_it && let Some(generation) = state.generations.get_mut(room_id) {
                *generation += 1;
            }
            drop(issued);
            self.follow_dismissal(&mut state, room_id);
            let Some(conversation) = state.conversations.get_mut(room_id) else {
                return;
            };
            if conversation.remove_line(line) != Some(Stage::Shown)
                || !self.notifications.shows(room_id)
            {
                return;
            }
            if conversation.is_shown() {
                let showing = Showing {
                    title: conversation.room_name.clone(),
                    body: conversation.body(false),
                    image: conversation.image.clone(),
                };
                self.send(room_id, showing, labels, true)
            } else {
                if conversation.entries.is_empty() {
                    state.conversations.remove(room_id);
                }
                self.notifications.close_now(room_id)
            }
        };
        sending.await;
    }

    /// Adds what the user wrote from the notification to what it shows, or
    /// that it was not sent. A notification that is gone by now stays gone,
    /// and so does one of another account or begun since.
    pub(crate) async fn add_own_line(&self, own: OwnLine, labels: RoomLabels, issued: Issued) {
        issued.turn().await;
        let sending = {
            let mut state = self.state();
            drop(issued);
            self.follow_dismissal(&mut state, &own.room_id);
            let Some(conversation) = state.conversations.get_mut(&own.room_id) else {
                return;
            };
            let same = own.conversation.is_none_or(|id| id == conversation.id)
                && (own.account_id.is_none()
                    || conversation.target.account_id.is_none()
                    || own.account_id == conversation.target.account_id);
            if !same || !conversation.is_shown() {
                return;
            }
            conversation.add_line(Line::own(own.text, now_millis()), Stage::Shown);
            let showing = Showing {
                title: conversation.room_name.clone(),
                body: conversation.body(false),
                image: conversation.image.clone(),
            };
            self.send(&own.room_id, showing, labels, false)
        };
        sending.await;
    }

    /// Takes the room's notification away, and with it whatever is on its
    /// way to it. The future only covers telling the server.
    pub(crate) async fn close(&self, room_id: &str, issued: Issued) {
        issued.turn().await;
        let closing = self.close_now(room_id);
        drop(issued);
        closing.await;
    }

    /// The step of [`Self::close`] that takes effect, for a caller in its
    /// turn already.
    pub(crate) fn close_now(&self, room_id: &str) -> BoxFuture<'static, ()> {
        let mut state = self.state();
        *state.generations.entry(room_id.to_owned()).or_insert(0) += 1;
        *state.closes.entry(room_id.to_owned()).or_insert(0) += 1;
        state.conversations.remove(room_id);
        state.asked.remove(room_id);
        self.notifications.close_now(room_id)
    }

    /// Like [`Self::close`] for every room, for when the account changes.
    pub(crate) async fn close_all(&self, issued: Issued) {
        issued.turn().await;
        let closing = {
            let mut state = self.state();
            state.close_all_generation += 1;
            state.generations.clear();
            state.closes.clear();
            state.conversations.clear();
            state.asked.clear();
            state.prepared.clear();
            state.latest_loads.clear();
            self.notifications.close_all_now()
        };
        drop(issued);
        closing.await;
    }

    /// The user closed the room's notification without doing anything with
    /// it: its messages are not shown again with the next one.
    pub(crate) fn dismissed(&self, room_id: &str) {
        self.follow_dismissal(&mut self.state(), room_id);
    }

    /// Takes in that the user closed the room's notification, if they did
    /// since this was last asked: as the server tells it, so that no step
    /// after it shows what they closed, whenever its event gets here.
    fn follow_dismissal(&self, state: &mut State, room_id: &str) {
        if !self.notifications.take_dismissed(room_id) {
            return;
        }
        let id = state.next_id();
        let Some(conversation) = state.conversations.get_mut(room_id) else {
            return;
        };
        conversation.dismissed(id);
        if conversation.entries.is_empty() {
            state.conversations.remove(room_id);
        }
    }

    /// What a click on the room's notification opens, and which of the
    /// room's conversations it showed.
    pub(crate) fn target_of(&self, room_id: &str) -> (DesktopNotificationTargetData, Option<u64>) {
        match self.state().conversations.get(room_id) {
            Some(conversation) => (conversation.target.clone(), Some(conversation.id)),
            None => (
                DesktopNotificationTargetData {
                    room_id: room_id.to_owned(),
                    ..DesktopNotificationTargetData::default()
                },
                None,
            ),
        }
    }

    /// The lines of the room that are on the desktop, for a test to hold
    /// against what the server shows.
    #[cfg(test)]
    pub(super) fn shown_lines(&self, room_id: &str) -> Vec<String> {
        self.state()
            .conversations
            .get(room_id)
            .map(|conversation| {
                conversation
                    .entries
                    .iter()
                    .filter(|entry| entry.stage == Stage::Shown)
                    .map(|entry| entry.line.body.clone())
                    .collect()
            })
            .unwrap_or_default()
    }
}

/// The picture in the file at `path`; `None` for a file that is gone or
/// holds none, without which the notification goes.
async fn load(path: &str) -> Option<Image> {
    let path = Path::new(path).to_owned();
    tokio::task::spawn_blocking(move || Image::from_png_file(&path))
        .await
        .ok()
        .flatten()
}

#[cfg(test)]
#[path = "rooms_tests.rs"]
mod tests;
