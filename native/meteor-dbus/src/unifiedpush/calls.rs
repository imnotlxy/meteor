//! What a distributor calls the connector with, and how each call is
//! answered, whichever process holds the name.
//!
//! A call is answered only once what it says is kept: a distributor that
//! hears the app took a new endpoint or the end of the registration does
//! not say it again, so the answer comes after the file holds it, and a
//! call that could not be kept is answered with an error, which a
//! distributor may try again after.

use super::{CONNECTOR_INTERFACE, CONNECTOR_PATH, Registration};
use std::{collections::HashMap, path::Path};
use zbus::{Connection, Message, OwnedVariant, message::Header};

/// What a distributor called with, its token not checked yet.
#[derive(Debug, PartialEq, Eq)]
pub enum Call {
    NewEndpoint { token: String, endpoint: String },
    Unregistered { token: String },
    Message { token: String, content: Vec<u8> },
}

impl Call {
    pub fn token(&self) -> &str {
        match self {
            Self::NewEndpoint { token, .. }
            | Self::Unregistered { token }
            | Self::Message { token, .. } => token,
        }
    }
}

const INTROSPECTABLE: &str = "org.freedesktop.DBus.Introspectable";
const PEER: &str = "org.freedesktop.DBus.Peer";
const INTROSPECTION: &str = r#"<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <interface name="org.unifiedpush.Connector2">
    <method name="Message">
      <arg type="a{sv}" direction="in"/>
      <arg type="a{sv}" direction="out"/>
    </method>
    <method name="NewEndpoint">
      <arg type="a{sv}" direction="in"/>
      <arg type="a{sv}" direction="out"/>
    </method>
    <method name="Unregistered">
      <arg type="a{sv}" direction="in"/>
      <arg type="a{sv}" direction="out"/>
    </method>
  </interface>
</node>
"#;

/// A call of the connector with a token the app knew, yet to be answered.
#[derive(Debug)]
pub struct Received {
    pub call: Call,
    message: Message,
}

impl Received {
    async fn accept(self, connection: &Connection) -> zbus::Result<Call> {
        let empty: HashMap<String, OwnedVariant> = HashMap::new();
        connection.reply(&self.message.header(), &(empty,)).await?;
        Ok(self.call)
    }

    async fn refuse(self, connection: &Connection, error: zbus::fdo::Error) -> zbus::Result<()> {
        connection
            .reply_dbus_error(&self.message.header(), error)
            .await
    }
}

/// Gives the method call `message` back, unanswered, if it is a call of the
/// connector with a token the app `knows`, for the caller to [`keep`]. Every
/// other call is turned down, or is one any object answers.
pub(super) async fn take(
    connection: &Connection,
    message: &Message,
    knows: impl FnOnce(&str) -> bool,
) -> zbus::Result<Option<Received>> {
    let header = message.header();
    if let Some(answered) = answer_as_any_object(connection, &header).await {
        return answered.map(|()| None);
    }
    match call_of(message) {
        Ok(call) if knows(call.token()) => Ok(Some(Received {
            call,
            message: message.clone(),
        })),
        Ok(_) => {
            connection
                .reply_dbus_error(&header, unknown_token())
                .await?;
            Ok(None)
        }
        Err(error) => {
            connection.reply_dbus_error(&header, error).await?;
            Ok(None)
        }
    }
}

fn unknown_token() -> zbus::fdo::Error {
    zbus::fdo::Error::InvalidArgs("Unknown token".to_owned())
}

/// Keeps what `received` says of the registration in `data_dir`, and only
/// then answers it; a push has nothing to keep. The call, where it was kept
/// and answered so; `None` where the registration has another token by now,
/// or what it says could not be kept, both of which the distributor is told.
pub(super) async fn keep(
    connection: &Connection,
    data_dir: &Path,
    received: Received,
) -> zbus::Result<Option<Call>> {
    let token = received.call.token().to_owned();
    let kept = match &received.call {
        Call::NewEndpoint { endpoint, .. } => {
            let endpoint = endpoint.clone();
            Registration::update(data_dir, |current| {
                current
                    .knows(&token)
                    .then(|| current.with_endpoint(endpoint))
            })
            .map(|kept| kept.is_some())
        }
        Call::Unregistered { .. } => Registration::update(data_dir, |current| {
            current.knows(&token).then(|| current.ended())
        })
        .map(|kept| kept.is_some()),
        // An earlier call of the same batch may have ended the registration.
        Call::Message { .. } => Ok(Registration::load(data_dir).knows(&token)),
    };
    match kept {
        Ok(true) => received.accept(connection).await.map(Some),
        Ok(false) => {
            received.refuse(connection, unknown_token()).await?;
            Ok(None)
        }
        Err(error) => {
            eprintln!("meteor: the UnifiedPush registration was not kept: {error}");
            let failed = zbus::fdo::Error::Failed("Not kept".to_owned());
            received.refuse(connection, failed).await?;
            Ok(None)
        }
    }
}

/// What tools and distributors that look before they call ask of any object.
async fn answer_as_any_object(
    connection: &Connection,
    header: &Header<'_>,
) -> Option<zbus::Result<()>> {
    let at_connector = header
        .path()
        .is_some_and(|path| path.as_str() == CONNECTOR_PATH);
    let interface = header.interface().map(|interface| interface.as_str());
    let member = header.member().map(|member| member.as_str());
    match (interface, member) {
        (Some(INTROSPECTABLE), Some("Introspect")) if at_connector => {
            Some(connection.reply(header, &(INTROSPECTION,)).await)
        }
        (Some(PEER), Some("Ping")) => Some(connection.reply(header, &()).await),
        _ => None,
    }
}

/// A Connector2 call, with each argument of the type the specification gives
/// it; anything else is the caller's mistake.
fn call_of(message: &Message) -> Result<Call, zbus::fdo::Error> {
    let header = message.header();
    let is_connector = header
        .path()
        .is_some_and(|path| path.as_str() == CONNECTOR_PATH)
        && header
            .interface()
            .is_some_and(|interface| interface.as_str() == CONNECTOR_INTERFACE);
    if !is_connector {
        return Err(zbus::fdo::Error::UnknownMethod(
            "Only org.unifiedpush.Connector2 is here".to_owned(),
        ));
    }
    let invalid = |what: &str| zbus::fdo::Error::InvalidArgs(what.to_owned());
    let (mut args,): (HashMap<String, OwnedVariant>,) = message
        .body()
        .deserialize()
        .map_err(|_| invalid("Expected a{sv}"))?;
    let mut string = |name: &str| {
        args.remove(name)
            .and_then(|value| String::try_from(value).ok())
            .ok_or_else(|| invalid(&format!("Expected a string {name}")))
    };
    let token = string("token")?;
    match header.member().map(|member| member.as_str()) {
        Some("NewEndpoint") => Ok(Call::NewEndpoint {
            token,
            endpoint: string("endpoint")?,
        }),
        Some("Unregistered") => Ok(Call::Unregistered { token }),
        Some("Message") => {
            let content = args
                .remove("message")
                .and_then(|value| Vec::<u8>::try_from(value).ok())
                .ok_or_else(|| invalid("Expected the bytes of message"))?;
            Ok(Call::Message { token, content })
        }
        _ => Err(zbus::fdo::Error::UnknownMethod("No such method".to_owned())),
    }
}
