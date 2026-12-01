use super::{Gate, TestBus, Watched, round_trip};
use crate::server::{SERVER, SERVER_PATH};
use futures_util::StreamExt;
use std::{collections::HashMap, sync::Arc};
use tokio::task::JoinHandle;
use zbus::{Connection, Message, MessageStream, OwnedVariant, message::Type};

const CLOSED_BY_APP: u32 = 3;
const DISMISSED: u32 = 2;
const EXPIRED: u32 = 1;

/// An `image-data` hint, `(iiibiiay)`: width, height, row stride, whether it
/// has alpha, bits per sample, channels and the pixels.
pub type ImageData = (i32, i32, i32, bool, i32, i32, Vec<u8>);

/// A `Notify` call as the server got it.
pub struct Received {
    pub id: u32,
    pub app_name: String,
    pub replaces_id: u32,
    pub app_icon: String,
    pub summary: String,
    pub body: String,
    pub actions: Vec<String>,
    pub hints: HashMap<String, OwnedVariant>,
    pub expire_timeout: i32,
}

impl Received {
    fn hint<T: TryFrom<OwnedVariant>>(&self, name: &str) -> Option<T> {
        T::try_from(self.hints.get(name)?.try_clone().ok()?).ok()
    }

    pub fn hint_names(&self) -> Vec<&str> {
        let mut names: Vec<&str> = self.hints.keys().map(String::as_str).collect();
        names.sort_unstable();
        names
    }

    pub fn string_hint(&self, name: &str) -> Option<String> {
        self.hint(name)
    }

    pub fn bool_hint(&self, name: &str) -> Option<bool> {
        self.hint(name)
    }

    pub fn byte_hint(&self, name: &str) -> Option<u8> {
        self.hint(name)
    }

    /// The `image-data` hint.
    pub fn image(&self) -> Option<ImageData> {
        self.hint("image-data")
    }
}

/// One thing the server was asked or told of, in the order it came.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Logged {
    Notify {
        id: u32,
        summary: String,
        body: String,
        silent: bool,
    },
    Close(u32),
    /// The user closed it, as [`FakeServer::dismiss`] has them.
    Dismissed(u32),
}

struct State {
    received: Vec<Arc<Received>>,
    log: Vec<Logged>,
    /// How many `Notify` calls were answered.
    answered: usize,
    closed_ids: Vec<u32>,
    last_id: u32,
    capabilities: Vec<String>,
    reply_gate: Option<Gate>,
    capabilities_gate: Option<Gate>,
    capability_questions: usize,
    tells_closes: bool,
    refuses: bool,
}

/// A notification server that records what it is asked and lets a test say
/// what it declares, when it answers and what its user does.
pub struct FakeServer {
    connection: Connection,
    shared: Arc<Watched<State>>,
    serving: JoinHandle<()>,
}

impl FakeServer {
    /// Owns the server's name on `bus`.
    pub async fn start(bus: &TestBus) -> Self {
        let server = Self::impostor(bus).await;
        if let Err(error) = server.connection.request_name(SERVER).await {
            panic!("the fake server did not get its name: {error}");
        }
        server
    }

    /// A peer that sends the server's signals without owning its name.
    pub async fn impostor(bus: &TestBus) -> Self {
        let connection = bus.connect().await;
        let shared = Arc::new(Watched::new(State {
            received: Vec::new(),
            log: Vec::new(),
            answered: 0,
            closed_ids: Vec::new(),
            last_id: 0,
            capabilities: Vec::new(),
            reply_gate: None,
            capabilities_gate: None,
            capability_questions: 0,
            tells_closes: true,
            refuses: false,
        }));
        let incoming = MessageStream::from(&connection);
        let serving = tokio::spawn(serve(connection.clone(), incoming, Arc::clone(&shared)));
        Self {
            connection,
            shared,
            serving,
        }
    }

    /// What `GetCapabilities` answers from now on.
    pub fn declare(&self, capabilities: &[&str]) {
        self.shared.change(|state| {
            state.capabilities = capabilities.iter().map(|&name| name.to_owned()).collect();
        });
    }

    /// Holds the answer to every `Notify` from now on until the gate is
    /// cancelled.
    pub fn hold_replies(&self) -> Gate {
        let gate = Gate::new();
        self.shared
            .change(|state| state.reply_gate = Some(gate.clone()));
        gate
    }

    /// Answers every `Notify` from now on right away.
    pub fn answer_at_once(&self) {
        self.shared.change(|state| state.reply_gate = None);
    }

    pub fn hold_capabilities(&self) -> Gate {
        let gate = Gate::new();
        self.shared
            .change(|state| state.capabilities_gate = Some(gate.clone()));
        gate
    }

    /// Whether closing a notification is followed by `NotificationClosed`,
    /// as it is unless a test says otherwise.
    pub fn tell_closes(&self, tells: bool) {
        self.shared.change(|state| state.tells_closes = tells);
    }

    /// Whether `Notify` is answered with an error from now on, as a server
    /// does that has no room for more.
    pub fn refuse(&self, refuses: bool) {
        self.shared.change(|state| state.refuses = refuses);
    }

    pub fn received(&self) -> Vec<Arc<Received>> {
        self.shared.read().received.clone()
    }

    pub fn closed_ids(&self) -> Vec<u32> {
        self.shared.read().closed_ids.clone()
    }

    /// How many `Notify` calls came that are not answered yet.
    pub fn unanswered(&self) -> usize {
        let state = self.shared.read();
        state.received.len() - state.answered
    }

    /// Everything the server was asked and told of, in the order it came.
    pub fn log(&self) -> Vec<Logged> {
        self.shared.read().log.clone()
    }

    /// The `Notify` call number `index`, once it came.
    pub async fn arrival(&self, index: usize) -> Arc<Received> {
        self.shared
            .until(|state| state.received.get(index).cloned())
            .await
    }

    /// The `CloseNotification` number `index`, once it came.
    pub async fn close(&self, index: usize) -> u32 {
        self.shared
            .until(|state| state.closed_ids.get(index).copied())
            .await
    }

    /// Returns once `GetCapabilities` was asked `times` times.
    pub async fn asked_what_it_can_do(&self, times: usize) {
        self.shared
            .until(|state| (state.capability_questions >= times).then_some(()))
            .await;
    }

    /// Leaves the bus, and its name with it.
    pub async fn stop(&self) {
        self.serving.abort();
        let _ = self.connection.clone().close().await;
    }

    /// Gives the name up and stays on the bus.
    pub async fn resign(&self) {
        if let Err(error) = self.connection.release_name(SERVER).await {
            panic!("the fake server kept its name: {error}");
        }
    }

    async fn emit<B>(&self, signal: &str, body: &B)
    where
        B: serde::Serialize + zbus::DynamicType,
    {
        let emitted = self
            .connection
            .emit_signal(None::<&str>, SERVER_PATH, SERVER, signal, body)
            .await;
        if let Err(error) = emitted {
            panic!("the fake server could not emit {signal}: {error}");
        }
        round_trip(&self.connection).await;
    }

    /// A click on the notification itself, after which it goes.
    pub async fn click(&self, id: u32) {
        self.emit("ActionInvoked", &(id, "default")).await;
        self.expire(id).await;
    }

    pub async fn invoke(&self, id: u32, action: &str) {
        self.emit("ActionInvoked", &(id, action)).await;
    }

    pub async fn activation_token(&self, id: u32, token: &str) {
        self.emit("ActivationToken", &(id, token)).await;
    }

    pub async fn reply(&self, id: u32, text: &str) {
        self.emit("NotificationReplied", &(id, text)).await;
    }

    pub async fn dismiss(&self, id: u32) {
        self.shared
            .change(|state| state.log.push(Logged::Dismissed(id)));
        self.emit("NotificationClosed", &(id, DISMISSED)).await;
    }

    pub async fn expire(&self, id: u32) {
        self.emit("NotificationClosed", &(id, EXPIRED)).await;
    }
}

impl Drop for FakeServer {
    fn drop(&mut self) {
        self.serving.abort();
    }
}

type NotifyArgs = (
    String,
    u32,
    String,
    String,
    String,
    Vec<String>,
    HashMap<String, OwnedVariant>,
    i32,
);

async fn serve(connection: Connection, mut incoming: MessageStream, shared: Arc<Watched<State>>) {
    while let Some(Ok(message)) = incoming.next().await {
        if message.message_type() != Type::MethodCall {
            continue;
        }
        let header = message.header();
        let is_servers = header
            .interface()
            .is_some_and(|interface| interface.as_str() == SERVER);
        let member = header.member().map(|member| member.as_str().to_owned());
        let answered = match (is_servers, member.as_deref()) {
            (true, Some("Notify")) => notify(&connection, &message, &shared),
            (true, Some("GetCapabilities")) => {
                let gate = shared.change(|state| {
                    state.capability_questions += 1;
                    state.capabilities_gate.clone()
                });
                let (connection, shared) = (connection.clone(), Arc::clone(&shared));
                let message = message.clone();
                tokio::spawn(async move {
                    if let Some(gate) = gate {
                        gate.cancelled().await;
                    }
                    let declared = shared.read().capabilities.clone();
                    let _ = connection.reply(&message.header(), &(declared,)).await;
                });
                Ok(())
            }
            (true, Some("CloseNotification")) => match message.body().deserialize::<u32>() {
                Ok(id) => {
                    let tells = shared.change(|state| {
                        state.closed_ids.push(id);
                        state.log.push(Logged::Close(id));
                        state.tells_closes
                    });
                    if tells {
                        let _ = connection
                            .emit_signal(
                                None::<&str>,
                                SERVER_PATH,
                                SERVER,
                                "NotificationClosed",
                                &(id, CLOSED_BY_APP),
                            )
                            .await;
                    }
                    connection.reply(&header, &()).await
                }
                Err(error) => {
                    let invalid = zbus::fdo::Error::InvalidArgs(error.to_string());
                    connection.reply_dbus_error(&header, invalid).await
                }
            },
            _ => {
                let unknown = zbus::fdo::Error::UnknownMethod("No such method".to_owned());
                connection.reply_dbus_error(&header, unknown).await
            }
        };
        if answered.is_err() {
            return;
        }
    }
}

fn notify(
    connection: &Connection,
    message: &Message,
    shared: &Arc<Watched<State>>,
) -> zbus::Result<()> {
    let (app_name, replaces_id, app_icon, summary, body, actions, hints, expire_timeout): NotifyArgs =
        message.body().deserialize()?;
    // The gate is taken as the call arrives: whoever hears of the arrival
    // may set another for the next one.
    let (id, gate, refuses) = shared.change(|state| {
        let id = if replaces_id != 0 {
            replaces_id
        } else {
            state.last_id += 1;
            state.last_id
        };
        let silent = hints
            .get("suppress-sound")
            .and_then(|value| value.try_clone().ok())
            .and_then(|value| bool::try_from(value).ok())
            .unwrap_or(false);
        state.log.push(Logged::Notify {
            id,
            summary: summary.clone(),
            body: body.clone(),
            silent,
        });
        state.received.push(Arc::new(Received {
            id,
            app_name,
            replaces_id,
            app_icon,
            summary,
            body,
            actions,
            hints,
            expire_timeout,
        }));
        (id, state.reply_gate.clone(), state.refuses)
    });
    let (connection, message, shared) = (connection.clone(), message.clone(), Arc::clone(shared));
    tokio::spawn(async move {
        if let Some(gate) = gate {
            gate.cancelled().await;
        }
        let header = message.header();
        let _ = if refuses {
            let full = zbus::fdo::Error::LimitsExceeded("No room for more".to_owned());
            connection.reply_dbus_error(&header, full).await
        } else {
            connection.reply(&header, &(id,)).await
        };
        shared.change(|state| state.answered += 1);
    });
    Ok(())
}
