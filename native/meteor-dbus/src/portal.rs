//! Notifications through the notification portal, which is how an app in a
//! Flatpak sandbox is meant to reach the desktop's: those of ringing calls
//! ([`CallNotifications`]), and a message's that has to outlive the process
//! that shows it ([`show_message`]).
//!
//! Version 2 of the portal knows calls: a `call.incoming` category and the
//! `call.accept` and `call.decline` purposes of buttons, which a desktop can
//! show as a call. Neither is used unless the portal lists it in its
//! `SupportedOptions`, read once per portal, and every button carries its
//! label, so that a desktop that ignores the purpose still shows a button
//! anyone understands.
//!
//! As with [`crate::server`], nothing here fails when there is no bus or no
//! portal, and nothing waits for the portal to answer before going on.
//!
//! The IDs of the calls with a notification up are written down in the
//! record, and those an earlier run left are taken back on connecting: the
//! portal knows the app's notifications by the IDs the app gave them,
//! whichever run of it that was.
//!
//! As the IDs are the app's, a call shown again under the ID of one being
//! taken back must not lose its notification to the take-back. Which calls
//! are wanted changes at once, as each call is made; a removal goes out only
//! while the call is not wanted again, and an addition of the same ID waits
//! for a removal on its way.

use crate::{
    Bus, CallLabels, CallPress, CallPressed, NotifiedCall, Record,
    link::{Link, Peer},
    record::Leftovers,
    wire,
};
use futures_util::{
    FutureExt,
    future::{BoxFuture, Shared},
};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};
use zbus::{Connection, Message, OwnedVariant, Variant};

pub const PORTAL: &str = "org.freedesktop.portal.Desktop";
pub const PORTAL_PATH: &str = "/org/freedesktop/portal/desktop";
pub const PORTAL_INTERFACE: &str = "org.freedesktop.portal.Notification";
const PROPERTIES: &str = "org.freedesktop.DBus.Properties";
const OPEN_CALL_ACTION: &str = "call-open";
const ANSWER_ACTION: &str = "call-accept";
const DECLINE_ACTION: &str = "call-decline";
const CALL_CATEGORY: &str = "call.incoming";
const ANSWER_PURPOSE: &str = "call.accept";
const DECLINE_PURPOSE: &str = "call.decline";
const ACTIVATION_TOKEN: &str = "activation-token";
/// The action of the app's GApplication that opens a notification's room
/// (`linux/runner/notification_activation.cc`).
pub const OPEN_MESSAGE_ACTION: &str = "app.open-notification";

/// What a notification portal offers beyond version 1, as far as calls go.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Features {
    pub call_category: bool,
    pub answer_purpose: bool,
    pub decline_purpose: bool,
    /// Whether `sound` takes `silent`, which version 2 brought.
    pub named_sounds: bool,
}

impl Features {
    /// `supported_options` is the portal's `SupportedOptions` property.
    fn of(version: u32, supported_options: Option<OwnedVariant>) -> Self {
        if version < 2 {
            return Self::default();
        }
        let mut options = supported_options
            .and_then(|options| HashMap::<String, OwnedVariant>::try_from(options).ok())
            .unwrap_or_default();
        let mut listed = |option: &str| {
            options
                .remove(option)
                .and_then(|values| Vec::<String>::try_from(values).ok())
                .unwrap_or_default()
        };
        let categories = listed("category");
        let purposes = listed("button-purpose");
        Self {
            call_category: categories.iter().any(|category| category == CALL_CATEGORY),
            answer_purpose: purposes.iter().any(|purpose| purpose == ANSWER_PURPOSE),
            decline_purpose: purposes.iter().any(|purpose| purpose == DECLINE_PURPOSE),
            named_sounds: true,
        }
    }
}

type Asked = Shared<BoxFuture<'static, Features>>;

#[derive(Default)]
struct State {
    /// The bus name of the running portal, the only one whose signals count.
    portal_owner: Option<String>,
    /// What the running portal offers, asked once per portal.
    features: Option<Asked>,
    /// The calls whose notification should be up, in the order they came.
    /// The portal takes the IDs from the app, so taking one back needs
    /// nothing the portal answered.
    wanted: Vec<NotifiedCall>,
    /// Held while the removal of an ID's notification goes out, which an
    /// addition waits for.
    sending: HashMap<String, Arc<tokio::sync::Mutex<()>>>,
}

impl State {
    fn wants(&self, call_id: &str) -> bool {
        self.wanted.iter().any(|call| call.call_id == call_id)
    }

    fn sending_of(&mut self, call_id: &str) -> Arc<tokio::sync::Mutex<()>> {
        self.sending.retain(|_, lock| Arc::strong_count(lock) > 1);
        Arc::clone(self.sending.entry(call_id.to_owned()).or_default())
    }
}

/// The notifications of ringing calls through the portal.
pub struct CallNotifications {
    inner: Arc<Inner>,
}

impl Drop for CallNotifications {
    fn drop(&mut self) {
        self.inner.link.end();
    }
}

struct Inner {
    link: Link,
    state: Mutex<State>,
    presses: UnboundedSender<CallPressed>,
    leftovers: Leftovers,
    /// Cancelled once what an earlier run left is taken back.
    #[cfg(test)]
    leftovers_removed: tokio_util::sync::CancellationToken,
}

impl CallNotifications {
    /// What the user does with the notifications comes on the receiver.
    pub fn new(bus: Bus, record: Option<Record>) -> (Self, UnboundedReceiver<CallPressed>) {
        let (presses, receiver) = unbounded_channel();
        let inner = Arc::new(Inner {
            link: Link::new(bus, PORTAL),
            state: Mutex::default(),
            presses,
            leftovers: Leftovers::new(record),
            #[cfg(test)]
            leftovers_removed: tokio_util::sync::CancellationToken::new(),
        });
        (Self { inner }, receiver)
    }

    /// Connects ahead of the first call, which is when what an earlier run
    /// left is taken back. The app must not wait for it.
    pub async fn start(&self) {
        self.inner.link.open(&self.inner).await;
    }

    /// Whether the portal took the notification; one it refused, or that
    /// could not reach it, is not up.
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

    /// Like [`Self::show_call`], with the call wanted before it returns.
    pub fn show_call_now(
        &self,
        call: NotifiedCall,
        title: &str,
        body: &str,
        labels: CallLabels,
        rings_here: bool,
    ) -> BoxFuture<'static, bool> {
        let inner = Arc::clone(&self.inner);
        let call_id = call.call_id.clone();
        {
            let mut state = inner.state();
            state.wanted.retain(|wanted| wanted.call_id != call_id);
            state.wanted.push(call);
        }
        inner.save();
        let attempt = {
            let this = Arc::clone(&inner);
            let (call_id, title, body) = (call_id.clone(), title.to_owned(), body.to_owned());
            move |connection: Connection| {
                let this = Arc::clone(&this);
                let (call_id, title, body) = (call_id.clone(), title.clone(), body.clone());
                let labels = labels.clone();
                async move {
                    let features = this.features_of(&connection).await;
                    // A removal of the ID that went out first stays first.
                    let sending = this.state().sending_of(&call_id);
                    drop(sending.lock().await);
                    // Taken back while the portal was asked what it offers.
                    if !this.state().wants(&call_id) {
                        return Ok(false);
                    }
                    let notification =
                        call_notification(&call_id, &title, &body, &labels, rings_here, features);
                    let reply = wire::call(
                        &connection,
                        PORTAL,
                        PORTAL_PATH,
                        PORTAL_INTERFACE,
                        "AddNotification",
                        &(call_id.as_str(), notification),
                    )
                    .await?;
                    Ok(reply.is_some())
                }
            }
        };
        async move {
            let added = inner.link.run(&inner, attempt).await == Some(true);
            // Taken back while on its way, after the take-back went out.
            if added && !inner.state().wants(&call_id) {
                inner.remove_unwanted(&call_id).await;
                return false;
            }
            added
        }
        .boxed()
    }

    /// Takes back the notification of every call, for when whoever showed
    /// them is gone without having done so, as after a hot restart of the
    /// app's interface. Only those wanted as this is called; one shown again
    /// meanwhile stays.
    pub async fn close_all(&self) {
        self.close_all_now().await;
    }

    pub fn close_all_now(&self) -> BoxFuture<'static, ()> {
        let taken: Vec<String> = {
            let mut state = self.inner.state();
            state.wanted.drain(..).map(|call| call.call_id).collect()
        };
        self.inner.save();
        let inner = Arc::clone(&self.inner);
        async move {
            futures_util::future::join_all(
                taken.iter().map(|call_id| inner.remove_unwanted(call_id)),
            )
            .await;
        }
        .boxed()
    }

    /// Returns once everything the bus sent so far is taken in.
    #[cfg(any(test, feature = "testing"))]
    pub async fn settled(&self) {
        self.inner.link.settled().await;
    }

    pub async fn close_call(&self, call_id: &str) {
        self.close_call_now(call_id).await;
    }

    /// Like [`Self::close_call`], with the call no longer wanted before it
    /// returns.
    pub fn close_call_now(&self, call_id: &str) -> BoxFuture<'static, ()> {
        let was_wanted = {
            let mut state = self.inner.state();
            let before = state.wanted.len();
            state.wanted.retain(|wanted| wanted.call_id != call_id);
            state.wanted.len() != before
        };
        if was_wanted {
            self.inner.save();
        }
        let (inner, call_id) = (Arc::clone(&self.inner), call_id.to_owned());
        async move {
            if was_wanted {
                inner.remove_unwanted(&call_id).await;
            }
        }
        .boxed()
    }
}

impl Peer for Inner {
    fn link(&self) -> &Link {
        &self.link
    }

    fn rules(&self) -> Vec<String> {
        vec![
            wire::owner_rule(PORTAL),
            format!(
                "type='signal',interface='{PORTAL_INTERFACE}',path='{PORTAL_PATH}',\
                 member='ActionInvoked'"
            ),
        ]
    }

    fn connected(self: Arc<Self>, connection: Connection) -> BoxFuture<'static, zbus::Result<()>> {
        async move {
            let owner = wire::name_owner(&connection, PORTAL).await?;
            self.state().portal_owner = owner;
            tokio::spawn(async move { self.remove_leftovers().await });
            Ok(())
        }
        .boxed()
    }

    fn lost(&self) {
        self.state().features = None;
    }

    fn signal(self: &Arc<Self>, message: &Message) {
        if let Some((name, owner)) = wire::owner_change(message) {
            if name == PORTAL {
                let mut state = self.state();
                state.portal_owner = owner;
                state.features = None;
            }
            return;
        }
        if !wire::is_signal(message, PORTAL_INTERFACE, PORTAL_PATH, "ActionInvoked") {
            return;
        }
        let state = self.state();
        if state.portal_owner.is_none() || wire::sender_of(message) != state.portal_owner {
            return;
        }
        let Ok((id, action, parameters)) = message
            .body()
            .deserialize::<(String, String, Vec<OwnedVariant>)>()
        else {
            return;
        };
        let Some(call) = state.wanted.iter().find(|call| call.call_id == id) else {
            return;
        };
        let press = match action.as_str() {
            OPEN_CALL_ACTION => CallPress::Open,
            ANSWER_ACTION => CallPress::Answer,
            DECLINE_ACTION => CallPress::Decline,
            _ => return,
        };
        let _ = self.presses.send(CallPressed {
            call: call.clone(),
            press,
            activation_token: activation_token_of(parameters)
                .filter(|_| press != CallPress::Decline),
        });
    }
}

/// The parameters hold the action's target, then since version 2 the
/// platform data with the token the app may raise its window with.
fn activation_token_of(parameters: Vec<OwnedVariant>) -> Option<String> {
    parameters.into_iter().find_map(|parameter| {
        let mut data = HashMap::<String, OwnedVariant>::try_from(parameter).ok()?;
        String::try_from(data.remove(ACTIVATION_TOKEN)?).ok()
    })
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn remove_leftovers(self: &Arc<Self>) {
        let leftovers = self.leftovers.take().await;
        // Still ringing ones are shown again under the same ID.
        futures_util::future::join_all(
            leftovers
                .iter()
                .map(|call_id| self.remove_unwanted(call_id)),
        )
        .await;
        self.save();
        #[cfg(test)]
        self.leftovers_removed.cancel();
    }

    fn save(self: &Arc<Self>) {
        let entries = self
            .state()
            .wanted
            .iter()
            .map(|call| call.call_id.clone())
            .collect();
        if self.leftovers.note(entries) {
            let this = Arc::clone(self);
            tokio::spawn(async move { this.leftovers.flush().await });
        }
    }

    fn features_of(&self, connection: &Connection) -> Asked {
        let mut state = self.state();
        if let Some(asked) = &state.features {
            return asked.clone();
        }
        let connection = connection.clone();
        let asked: Asked = async move {
            let version = property(&connection, "version")
                .await
                .and_then(|version| u32::try_from(version).ok())
                .unwrap_or(1);
            // Unknown before version 2, where asking for it is an error.
            let options = property(&connection, "SupportedOptions").await;
            Features::of(version, options)
        }
        .boxed()
        .shared();
        state.features = Some(asked.clone());
        asked
    }

    /// Removes the notification of `call_id`, unless the call is wanted by
    /// the time the removal would go out.
    async fn remove_unwanted(&self, call_id: &str) {
        let sending = self.state().sending_of(call_id);
        let _sending = sending.lock().await;
        if self.state().wants(call_id) {
            return;
        }
        self.remove(call_id).await;
    }

    async fn remove(&self, call_id: &str) {
        self.link
            .run_if_connected(self, |connection| async move {
                wire::call(
                    &connection,
                    PORTAL,
                    PORTAL_PATH,
                    PORTAL_INTERFACE,
                    "RemoveNotification",
                    &(call_id,),
                )
                .await
            })
            .await;
    }
}

/// `None` when the portal did not answer with it: there is none, or it is of
/// a version without the property.
async fn property(connection: &Connection, name: &str) -> Option<OwnedVariant> {
    let reply = wire::call(
        connection,
        PORTAL,
        PORTAL_PATH,
        PROPERTIES,
        "Get",
        &(PORTAL_INTERFACE, name),
    )
    .await
    .ok()??;
    reply.body().deserialize::<OwnedVariant>().ok()
}

type Options = HashMap<&'static str, Variant<'static>>;

/// The notification `AddNotification` is given for a call ringing.
fn call_notification(
    call_id: &str,
    title: &str,
    body: &str,
    labels: &CallLabels,
    rings_here: bool,
    features: Features,
) -> Options {
    // Every action names the call, which fills the first parameter of the
    // signal, so that the platform data always comes second.
    let button = |action: &'static str, label: &str, purpose: Option<&'static str>| {
        let mut button: Options = HashMap::from([
            ("label", Variant::from(label.to_owned())),
            ("action", Variant::from(action)),
            ("target", Variant::from(call_id.to_owned())),
        ]);
        if let Some(purpose) = purpose {
            button.insert("purpose", Variant::from(purpose));
        }
        button
    };
    let buttons = vec![
        button(
            DECLINE_ACTION,
            &labels.decline,
            features.decline_purpose.then_some(DECLINE_PURPOSE),
        ),
        button(
            ANSWER_ACTION,
            &labels.answer,
            features.answer_purpose.then_some(ANSWER_PURPOSE),
        ),
    ];
    let mut notification: Options = HashMap::from([
        ("title", Variant::from(title.to_owned())),
        ("body", Variant::from(body.to_owned())),
        (
            "priority",
            Variant::from(if rings_here { "urgent" } else { "high" }),
        ),
        ("default-action", Variant::from(OPEN_CALL_ACTION)),
        ("default-action-target", Variant::from(call_id.to_owned())),
        ("buttons", Variant::from(buttons)),
    ]);
    if features.call_category {
        notification.insert("category", Variant::from(CALL_CATEGORY));
    }
    if rings_here && features.named_sounds {
        notification.insert("sound", Variant::from("silent"));
    }
    notification
}

/// What a click on a message's notification opens, as the app's notification
/// taps name it: account (empty for a push that names none), room, event.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MessageTarget {
    pub account: String,
    pub room: String,
    pub event: String,
}

/// Shows a message under `id`, in place of what that ID showed before. The
/// portal keeps the notification by the app's ID and, on a click, calls
/// `org.freedesktop.Application.ActivateAction` on the app's name, which the
/// bus starts the app for if it does not run: the notification outlives the
/// process that showed it, clicks and all.
pub async fn show_message(
    connection: &Connection,
    id: &str,
    title: &str,
    body: &str,
    target: &MessageTarget,
) -> zbus::Result<()> {
    let opened = (
        target.account.as_str(),
        target.room.as_str(),
        target.event.as_str(),
    );
    let options: HashMap<&str, Variant<'_>> = HashMap::from([
        ("title", Variant::from(title)),
        ("body", Variant::from(body)),
        ("priority", Variant::from("high")),
        ("default-action", Variant::from(OPEN_MESSAGE_ACTION)),
        ("default-action-target", Variant::from(opened)),
    ]);
    connection
        .call_method(
            Some(PORTAL),
            PORTAL_PATH,
            Some(PORTAL_INTERFACE),
            "AddNotification",
            &(id, options),
        )
        .await?;
    Ok(())
}

#[cfg(test)]
#[path = "portal_tests.rs"]
mod tests;
