//! Who holds the app's UnifiedPush name on the bus, and how it changes hands.
//!
//! The app owns the name while it runs, so the bus starts the helper only
//! while it does not. The two never answer the same call:
//!
//! - The helper asks for the name without queueing and lets it be replaced
//!   ([`take_calls`]). It gives the name back at once, which ends what it has
//!   to do without a wait of any length: every call the bus sends to the
//!   name until it takes the name back comes in before the answer to
//!   `ReleaseName`, as one connection's messages keep their order. A call
//!   after that starts the helper anew, or reaches the app.
//! - The app asks for the name replacing whoever has it ([`own`]), which a
//!   helper still at work lets it, and keeps it for as long as it uses
//!   UnifiedPush. The calls the bus had already sent to the helper stay the
//!   helper's, and every later one is the app's. When the app lets go of
//!   the name while it runs, it takes in every call that comes before the
//!   answer to its `ReleaseName` just as the helper does (`Connector::close`).
//!
//! So each call is taken in by one process only, and none is dropped on the
//! way from one to the other. A helper the app beats to the name has nothing
//! to do. A push both get to tell of, the helper from the call and the app
//! from sync, shows once: whoever shows it takes its mark first
//! (`notify/told.rs` of `meteor-matrix`).

use super::{
    Registration,
    calls::{self, Call},
};
use crate::wire::{BUS, BUS_PATH};
use futures_util::StreamExt;
use std::path::Path;
use zbus::{
    Connection, Message, MessageStream,
    fdo::{RequestNameFlags, RequestNameReply},
    message::Type,
};

/// Takes `service` for the app, from a helper still holding it too. Whether
/// the name is the app's now: not when another process keeps it.
pub(super) async fn own(connection: &Connection, service: &str) -> zbus::Result<bool> {
    let reply = connection
        .request_name_with_flags(
            service,
            RequestNameFlags::DO_NOT_QUEUE | RequestNameFlags::REPLACE_EXISTING,
        )
        .await;
    match reply {
        Ok(RequestNameReply::PrimaryOwner | RequestNameReply::AlreadyOwner) => Ok(true),
        Ok(RequestNameReply::InQueue | RequestNameReply::Exists) | Err(zbus::Error::NameTaken) => {
            Ok(false)
        }
        Err(error) => Err(error),
    }
}

/// The calls sent to `service` while this process held it for the helper,
/// each answered once what it says of the registration in `data_dir` is kept
/// there; `None` if another process holds the name. A call with a token the
/// registration does not have by then is turned down and left out.
pub async fn take_calls(
    connection: &Connection,
    service: &str,
    data_dir: &Path,
) -> zbus::Result<Option<Vec<Call>>> {
    // Made first, so that it sees whatever comes once the name is ours.
    let mut incoming = MessageStream::from(connection);
    let reply = connection
        .request_name_with_flags(
            service,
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
        .build(&(service,))?;
    let released = release.primary_header().serial_num();
    connection.send(&release).await?;

    let mut taken = Vec::new();
    while let Some(message) = incoming.next().await {
        let message = message?;
        match message.message_type() {
            Type::MethodReturn | Type::Error
                if message.header().reply_serial() == Some(released) =>
            {
                return Ok(Some(taken));
            }
            Type::MethodCall => {
                // Read for each call: one before it may have changed it.
                let registration = Registration::load(data_dir);
                let received =
                    calls::take(connection, &message, |token| registration.knows(token)).await?;
                if let Some(received) = received {
                    taken.extend(calls::keep(connection, data_dir, received).await?);
                }
            }
            _ => {}
        }
    }
    Err(zbus::Error::InputOutput(std::sync::Arc::new(
        std::io::ErrorKind::UnexpectedEof.into(),
    )))
}

#[cfg(test)]
#[path = "name_tests.rs"]
mod tests;
