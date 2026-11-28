//! The connector side of UnifiedPush's D-Bus specification, for a process
//! the bus starts for one batch of calls and that ends when they are done.
//!
//! The app owns [`SERVICE`] while it runs, so the bus starts this helper only
//! while it does not, and the helper lets the app replace it at any time.
//! The helper takes the name and at once gives it back, which ends what it
//! has to do without a wait of any length: every call the bus sends to the
//! name until it takes the name back comes in before the answer to
//! `ReleaseName`, as one connection's messages keep their order. A call after
//! that starts the helper anew, or reaches the app, so each call is taken in
//! by one process only. A helper the app beats to the name has nothing to do.

use futures_util::StreamExt;
use std::collections::HashMap;
use zbus::{
    Connection, Message, MessageStream, OwnedVariant,
    fdo::{RequestNameFlags, RequestNameReply},
    message::Type,
};

pub const SERVICE: &str = "cc.lxy.meteor.UnifiedPush";
const CONNECTOR_PATH: &str = "/org/unifiedpush/Connector";
const CONNECTOR_INTERFACE: &str = "org.unifiedpush.Connector2";
const BUS: &str = "org.freedesktop.DBus";
const BUS_PATH: &str = "/org/freedesktop/DBus";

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

/// The calls sent to [`SERVICE`] while this process held it, answered as they
/// come; `None` if another process holds the name. `knows` says whether a
/// token is the app's: a call with any other is turned down and left out.
pub async fn take_calls(
    connection: &Connection,
    knows: impl Fn(&str) -> bool,
) -> zbus::Result<Option<Vec<Call>>> {
    // Made first, so that it sees whatever comes once the name is ours.
    let mut incoming = MessageStream::from(connection);
    let reply = connection
        .request_name_with_flags(
            SERVICE,
            RequestNameFlags::DO_NOT_QUEUE | RequestNameFlags::ALLOW_REPLACEMENT,
        )
        .await;
    match reply {
        Ok(RequestNameReply::PrimaryOwner) => {}
        Ok(_) | Err(zbus::Error::NameTaken) => return Ok(None),
        Err(error) => return Err(error),
    }
    let release = Message::method_call(BUS_PATH, "ReleaseName")
        .destination(BUS)
        .interface(BUS)
        .build(&(SERVICE,))?;
    let released = release.primary_header().serial_num();
    connection.send(&release).await?;

    let mut calls = Vec::new();
    while let Some(message) = incoming.next().await {
        let message = message?;
        let header = message.header();
        match message.message_type() {
            Type::MethodReturn | Type::Error if header.reply_serial() == Some(released) => {
                return Ok(Some(calls));
            }
            Type::MethodCall => match call_of(&message) {
                Ok(call) if knows(call.token()) => {
                    connection.reply(&header, &(empty_dict(),)).await?;
                    calls.push(call);
                }
                Ok(_) => {
                    let unknown = zbus::fdo::Error::InvalidArgs("Unknown token".to_owned());
                    connection.reply_dbus_error(&header, unknown).await?;
                }
                Err(error) => connection.reply_dbus_error(&header, error).await?,
            },
            _ => {}
        }
    }
    Err(zbus::Error::InputOutput(std::sync::Arc::new(
        std::io::ErrorKind::UnexpectedEof.into(),
    )))
}

fn empty_dict() -> HashMap<String, OwnedVariant> {
    HashMap::new()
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

// On a session bus `dbus-daemon` starts, as in `crate::testing`.
#[cfg(all(test, target_os = "linux"))]
#[path = "bus_tests.rs"]
mod tests;
