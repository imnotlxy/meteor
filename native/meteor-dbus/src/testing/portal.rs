use super::{Gate, TestBus, Watched, round_trip};
use crate::portal::{PORTAL, PORTAL_INTERFACE, PORTAL_PATH};
use futures_util::StreamExt;
use std::{collections::HashMap, sync::Arc};
use tokio::task::JoinHandle;
use zbus::{Connection, MessageStream, OwnedVariant, Variant, message::Type};

const PROPERTIES: &str = "org.freedesktop.DBus.Properties";

/// An `AddNotification` call as the portal got it.
pub struct PortalNotification {
    pub id: String,
    pub fields: HashMap<String, OwnedVariant>,
}

impl PortalNotification {
    fn field<T: TryFrom<OwnedVariant>>(&self, name: &str) -> Option<T> {
        T::try_from(self.fields.get(name)?.try_clone().ok()?).ok()
    }

    pub fn field_names(&self) -> Vec<&str> {
        let mut names: Vec<&str> = self.fields.keys().map(String::as_str).collect();
        names.sort_unstable();
        names
    }

    pub fn string(&self, name: &str) -> Option<String> {
        self.field(name)
    }

    /// The target of the default action where it names a message:
    /// account, room, event.
    pub fn message_target(&self) -> Option<(String, String, String)> {
        self.field("default-action-target")
    }

    /// Each button, as the strings of its fields.
    pub fn buttons(&self) -> Vec<HashMap<String, String>> {
        let buttons: Vec<HashMap<String, OwnedVariant>> = self.field("buttons").unwrap_or_default();
        buttons
            .into_iter()
            .map(|button| {
                button
                    .into_iter()
                    .filter_map(|(name, value)| Some((name, String::try_from(value).ok()?)))
                    .collect()
            })
            .collect()
    }
}

struct State {
    added: Vec<Arc<PortalNotification>>,
    removed: Vec<String>,
    property_reads: Vec<String>,
    reply_gate: Option<Gate>,
    property_gate: Option<Gate>,
}

/// A notification portal of a version and with the `SupportedOptions` a test
/// gives it.
pub struct FakePortal {
    connection: Connection,
    version: u32,
    shared: Arc<Watched<State>>,
    serving: JoinHandle<()>,
}

impl FakePortal {
    /// `supported_options` are the lists `SupportedOptions` names, such as
    /// `category` and `button-purpose`.
    pub async fn start(bus: &TestBus, version: u32, supported_options: &[(&str, &[&str])]) -> Self {
        let connection = bus.connect().await;
        let shared = Arc::new(Watched::new(State {
            added: Vec::new(),
            removed: Vec::new(),
            property_reads: Vec::new(),
            reply_gate: None,
            property_gate: None,
        }));
        let options: HashMap<String, Vec<String>> = supported_options
            .iter()
            .map(|(name, listed)| {
                let listed = listed.iter().map(|&value| value.to_owned()).collect();
                ((*name).to_owned(), listed)
            })
            .collect();
        let incoming = MessageStream::from(&connection);
        let serving = tokio::spawn(serve(
            connection.clone(),
            incoming,
            Arc::clone(&shared),
            version,
            options,
        ));
        if let Err(error) = connection.request_name(PORTAL).await {
            panic!("the fake portal did not get its name: {error}");
        }
        Self {
            connection,
            version,
            shared,
            serving,
        }
    }

    pub fn hold_replies(&self) -> Gate {
        let gate = Gate::new();
        self.shared
            .change(|state| state.reply_gate = Some(gate.clone()));
        gate
    }

    pub fn hold_properties(&self) -> Gate {
        let gate = Gate::new();
        self.shared
            .change(|state| state.property_gate = Some(gate.clone()));
        gate
    }

    pub fn added(&self) -> Vec<Arc<PortalNotification>> {
        self.shared.read().added.clone()
    }

    pub fn removed(&self) -> Vec<String> {
        self.shared.read().removed.clone()
    }

    pub async fn addition(&self, index: usize) -> Arc<PortalNotification> {
        self.shared
            .until(|state| state.added.get(index).cloned())
            .await
    }

    pub async fn removal(&self, index: usize) -> String {
        self.shared
            .until(|state| state.removed.get(index).cloned())
            .await
    }

    /// The name of the property read number `index`, once it was asked for.
    pub async fn property_read(&self, index: usize) -> String {
        self.shared
            .until(|state| state.property_reads.get(index).cloned())
            .await
    }

    /// Leaves the bus, and its name with it.
    pub async fn stop(&self) {
        self.serving.abort();
        let _ = self.connection.clone().close().await;
    }

    /// The user pressed `action` of the notification `id`. `target` is the
    /// action's, and `token` what a portal of version 2 hands along for
    /// raising the app's window.
    pub async fn invoke(&self, id: &str, action: &str, target: Option<&str>, token: Option<&str>) {
        let mut parameters: Vec<Variant<'_>> = Vec::new();
        if let Some(target) = target {
            parameters.push(Variant::from(target));
        }
        if self.version >= 2 {
            let mut platform_data: HashMap<&str, Variant<'_>> = HashMap::new();
            if let Some(token) = token {
                platform_data.insert("activation-token", Variant::from(token));
            }
            parameters.push(Variant::from(platform_data));
        }
        let emitted = self
            .connection
            .emit_signal(
                None::<&str>,
                PORTAL_PATH,
                PORTAL_INTERFACE,
                "ActionInvoked",
                &(id, action, parameters),
            )
            .await;
        if let Err(error) = emitted {
            panic!("the fake portal could not emit ActionInvoked: {error}");
        }
        round_trip(&self.connection).await;
    }
}

impl Drop for FakePortal {
    fn drop(&mut self) {
        self.serving.abort();
    }
}

async fn serve(
    connection: Connection,
    mut incoming: MessageStream,
    shared: Arc<Watched<State>>,
    version: u32,
    options: HashMap<String, Vec<String>>,
) {
    let options = Arc::new(options);
    while let Some(Ok(message)) = incoming.next().await {
        if message.message_type() != Type::MethodCall {
            continue;
        }
        let header = message.header();
        let interface = header.interface().map(|name| name.as_str().to_owned());
        let member = header.member().map(|name| name.as_str().to_owned());
        let answered = match (interface.as_deref(), member.as_deref()) {
            (Some(PROPERTIES), Some("Get")) => {
                let Ok((of, name)) = message.body().deserialize::<(String, String)>() else {
                    continue;
                };
                let gate = shared.change(|state| {
                    state.property_reads.push(name.clone());
                    state.property_gate.clone()
                });
                let (connection, message) = (connection.clone(), message.clone());
                let options = Arc::clone(&options);
                tokio::spawn(async move {
                    if let Some(gate) = gate {
                        gate.cancelled().await;
                    }
                    let header = message.header();
                    let value = match (of.as_str(), name.as_str()) {
                        (PORTAL_INTERFACE, "version") => Some(Variant::from(version)),
                        (PORTAL_INTERFACE, "SupportedOptions") if version >= 2 => {
                            let listed: HashMap<&str, Variant<'_>> = options
                                .iter()
                                .map(|(name, values)| {
                                    (name.as_str(), Variant::from(values.clone()))
                                })
                                .collect();
                            Some(Variant::from(listed))
                        }
                        _ => None,
                    };
                    let _ = match value {
                        Some(value) => connection.reply(&header, &(value,)).await,
                        None => {
                            let unknown =
                                zbus::fdo::Error::UnknownProperty("No such property".to_owned());
                            connection.reply_dbus_error(&header, unknown).await
                        }
                    };
                });
                Ok(())
            }
            (Some(PORTAL_INTERFACE), Some("AddNotification")) => {
                let Ok((id, fields)) = message
                    .body()
                    .deserialize::<(String, HashMap<String, OwnedVariant>)>()
                else {
                    continue;
                };
                let gate = shared.change(|state| {
                    state
                        .added
                        .push(Arc::new(PortalNotification { id, fields }));
                    state.reply_gate.clone()
                });
                let (connection, message) = (connection.clone(), message.clone());
                tokio::spawn(async move {
                    if let Some(gate) = gate {
                        gate.cancelled().await;
                    }
                    let _ = connection.reply(&message.header(), &()).await;
                });
                Ok(())
            }
            (Some(PORTAL_INTERFACE), Some("RemoveNotification")) => {
                let Ok(id) = message.body().deserialize::<String>() else {
                    continue;
                };
                shared.change(|state| state.removed.push(id));
                connection.reply(&header, &()).await
            }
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
