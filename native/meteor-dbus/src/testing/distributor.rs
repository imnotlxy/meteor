use super::{TestBus, Watched};
use crate::unifiedpush::{
    CONNECTOR_INTERFACE, CONNECTOR_PATH, DISTRIBUTOR_INTERFACE, DISTRIBUTOR_PATH,
};
use futures_util::StreamExt;
use std::{collections::HashMap, sync::Arc};
use tokio::task::JoinHandle;
use zbus::{Connection, Message, MessageStream, OwnedVariant, Variant, message::Type};

struct State {
    calls: Vec<String>,
    service: Option<String>,
    token: Option<String>,
    answer: String,
}

/// A distributor after UnifiedPush's D-Bus specification, which answers each
/// registration with an endpoint made of its token.
pub struct FakeDistributor {
    connection: Connection,
    shared: Arc<Watched<State>>,
    serving: JoinHandle<()>,
}

impl FakeDistributor {
    pub const SUCCEEDED: &str = "REGISTRATION_SUCCEEDED";

    /// Owns `name`, one under `org.unifiedpush.Distributor.`, on `bus`.
    pub async fn start(bus: &TestBus, name: &str) -> Self {
        let connection = bus.connect().await;
        let shared = Arc::new(Watched::new(State {
            calls: Vec::new(),
            service: None,
            token: None,
            answer: Self::SUCCEEDED.to_owned(),
        }));
        let incoming = MessageStream::from(&connection);
        let serving = tokio::spawn(serve(connection.clone(), incoming, Arc::clone(&shared)));
        if let Err(error) = connection.request_name(name).await {
            panic!("the fake distributor did not get its name: {error}");
        }
        Self {
            connection,
            shared,
            serving,
        }
    }

    /// What `Register` answers as its `success` from now on.
    pub fn answer_with(&self, answer: &str) {
        self.shared.change(|state| state.answer = answer.to_owned());
    }

    /// Each call it got, as `Method token`.
    pub fn calls(&self) -> Vec<String> {
        self.shared.read().calls.clone()
    }

    /// The token of the registration made last.
    pub fn token(&self) -> Option<String> {
        self.shared.read().token.clone()
    }

    /// Leaves the bus, and its name with it.
    pub async fn stop(&self) {
        self.serving.abort();
        let _ = self.connection.clone().close().await;
    }

    /// Calls `method` of the connector it registered, with `args` and the
    /// registration's token unless another is given.
    pub async fn send(
        &self,
        method: &str,
        args: HashMap<&str, Variant<'_>>,
        token: Option<&str>,
    ) -> zbus::Result<Message> {
        let (service, own_token) = {
            let state = self.shared.read();
            (state.service.clone(), state.token.clone())
        };
        let (Some(service), Some(own_token)) = (service, own_token) else {
            panic!("nothing registered with the fake distributor yet");
        };
        send(
            &self.connection,
            &service,
            method,
            args,
            token.unwrap_or(&own_token),
        )
        .await
    }
}

impl Drop for FakeDistributor {
    fn drop(&mut self) {
        self.serving.abort();
    }
}

async fn send(
    connection: &Connection,
    service: &str,
    method: &str,
    mut args: HashMap<&str, Variant<'_>>,
    token: &str,
) -> zbus::Result<Message> {
    args.insert("token", Variant::from(token));
    connection
        .call_method(
            Some(service),
            CONNECTOR_PATH,
            Some(CONNECTOR_INTERFACE),
            method,
            &(args,),
        )
        .await
}

async fn serve(connection: Connection, mut incoming: MessageStream, shared: Arc<Watched<State>>) {
    while let Some(Ok(message)) = incoming.next().await {
        if message.message_type() != Type::MethodCall {
            continue;
        }
        let header = message.header();
        let at_distributor = header
            .path()
            .is_some_and(|path| path.as_str() == DISTRIBUTOR_PATH)
            && header
                .interface()
                .is_some_and(|interface| interface.as_str() == DISTRIBUTOR_INTERFACE);
        let Some(method) = header.member().map(|member| member.as_str().to_owned()) else {
            continue;
        };
        let args = message
            .body()
            .deserialize::<(HashMap<String, OwnedVariant>,)>();
        let (true, Ok((mut args,))) = (at_distributor, args) else {
            let unknown = zbus::fdo::Error::UnknownMethod("No such method".to_owned());
            if connection.reply_dbus_error(&header, unknown).await.is_err() {
                return;
            }
            continue;
        };
        let mut string = |name: &str| {
            args.remove(name)
                .and_then(|value| String::try_from(value).ok())
        };
        let token = string("token");
        let service = string("service");
        let answer = shared.change(|state| {
            state
                .calls
                .push(format!("{method} {}", token.clone().unwrap_or_default()));
            if method == "Register" {
                state.service = service.clone();
                state.token = token.clone();
            }
            state.answer.clone()
        });
        let mut answered: HashMap<&str, Variant<'_>> = HashMap::new();
        let succeeded = answer == FakeDistributor::SUCCEEDED;
        if method == "Register" {
            answered.insert("success", Variant::from(answer.as_str()));
            if !succeeded {
                answered.insert("reason", Variant::from("NETWORK"));
            }
        }
        if connection.reply(&header, &(answered,)).await.is_err() {
            return;
        }
        if let ("Register", true, Some(service), Some(token)) =
            (method.as_str(), succeeded, service, token)
        {
            let connection = connection.clone();
            tokio::spawn(async move {
                let endpoint = format!("http://127.0.0.1:9/up/{token}");
                let args = HashMap::from([("endpoint", Variant::from(endpoint.as_str()))]);
                let _ = send(&connection, &service, "NewEndpoint", args, &token).await;
            });
        }
    }
}
