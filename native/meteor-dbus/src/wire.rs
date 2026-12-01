//! The calls everything here makes, and what their answers mean.

use zbus::{Connection, Message};

pub(crate) const BUS: &str = "org.freedesktop.DBus";
pub(crate) const BUS_PATH: &str = "/org/freedesktop/DBus";

/// `None` when the peer did not take the call: most often none is running,
/// and any other error reply loses this one piece of work just the same. An
/// error is a connection that went.
pub(crate) async fn call<B>(
    connection: &Connection,
    destination: &str,
    path: &str,
    interface: &str,
    method: &str,
    body: &B,
) -> zbus::Result<Option<Message>>
where
    B: serde::Serialize + zbus::DynamicType,
{
    let reply = connection
        .call_method(Some(destination), path, Some(interface), method, body)
        .await;
    match reply {
        Ok(message) => Ok(Some(message)),
        Err(error) if crate::link::is_gone(&error) || connection.is_closed() => Err(error),
        Err(_) => Ok(None),
    }
}

/// Sends a call to `destination` through `link` with the body `decide`
/// gives while `writing` is held, unless it gives none, and waits for its
/// answer without holding it: so that what is sent under the same lock goes
/// out in the order it was decided, whatever the answers take. `None` as for
/// [`call`], and also where nothing was to be sent.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn call_in_order<B>(
    link: &crate::link::Link,
    writing: &tokio::sync::Mutex<()>,
    decide: impl FnOnce() -> Option<B>,
    connection: &Connection,
    destination: &str,
    path: &str,
    interface: &str,
    method: &str,
) -> zbus::Result<Option<Message>>
where
    B: serde::Serialize + zbus::DynamicType,
{
    let answer = {
        let _writing = writing.lock().await;
        let Some(body) = decide() else {
            return Ok(None);
        };
        let message = Message::method_call(path, method)
            .destination(destination)
            .interface(interface)
            .build(&body)?;
        link.send_call(connection, &message).await?
    };
    match answer.await {
        Ok(reply) if reply.message_type() == zbus::message::Type::MethodReturn => Ok(Some(reply)),
        Ok(_) => Ok(None),
        // The connection went with the call on it.
        Err(_) => Err(zbus::Error::InputOutput(std::sync::Arc::new(
            std::io::ErrorKind::ConnectionAborted.into(),
        ))),
    }
}

async fn ask_bus<B>(connection: &Connection, method: &str, body: &B) -> zbus::Result<Message>
where
    B: serde::Serialize + zbus::DynamicType,
{
    connection
        .call_method(Some(BUS), BUS_PATH, Some(BUS), method, body)
        .await
}

pub(crate) async fn add_match(connection: &Connection, rule: &str) -> zbus::Result<()> {
    ask_bus(connection, "AddMatch", &(rule,)).await.map(|_| ())
}

pub(crate) async fn name_has_owner(connection: &Connection, name: &str) -> zbus::Result<bool> {
    ask_bus(connection, "NameHasOwner", &(name,))
        .await?
        .body()
        .deserialize()
}

/// The unique name of whoever owns `name`, `None` while nobody does.
pub(crate) async fn name_owner(
    connection: &Connection,
    name: &str,
) -> zbus::Result<Option<String>> {
    match call(connection, BUS, BUS_PATH, BUS, "GetNameOwner", &(name,)).await? {
        Some(reply) => Ok(reply.body().deserialize::<String>().ok()),
        None => Ok(None),
    }
}

/// The ID of the bus itself, which no other bus shares.
pub(crate) async fn bus_id(connection: &Connection) -> zbus::Result<Option<String>> {
    match call(connection, BUS, BUS_PATH, BUS, "GetId", &()).await? {
        Some(reply) => Ok(reply.body().deserialize::<String>().ok()),
        None => Ok(None),
    }
}

pub(crate) async fn names(connection: &Connection, method: &str) -> zbus::Result<Vec<String>> {
    ask_bus(connection, method, &()).await?.body().deserialize()
}

/// The rule of the bus telling who owns `name` now.
pub(crate) fn owner_rule(name: &str) -> String {
    format!(
        "type='signal',sender='{BUS}',interface='{BUS}',path='{BUS_PATH}',\
         member='NameOwnerChanged',arg0='{name}'"
    )
}

/// `(name, new owner)` of a `NameOwnerChanged` of the bus itself.
pub(crate) fn owner_change(message: &Message) -> Option<(String, Option<String>)> {
    let header = message.header();
    let is_change = header.sender().is_some_and(|sender| sender.as_str() == BUS)
        && header
            .interface()
            .is_some_and(|interface| interface.as_str() == BUS)
        && header
            .member()
            .is_some_and(|member| member.as_str() == "NameOwnerChanged");
    if !is_change {
        return None;
    }
    let (name, _old, new): (String, String, String) = message.body().deserialize().ok()?;
    Some((name, (!new.is_empty()).then_some(new)))
}

/// Whether `message` is the signal `member` of `interface` at `path`.
pub(crate) fn is_signal(message: &Message, interface: &str, path: &str, member: &str) -> bool {
    let header = message.header();
    header
        .interface()
        .is_some_and(|name| name.as_str() == interface)
        && header.path().is_some_and(|at| at.as_str() == path)
        && header.member().is_some_and(|name| name.as_str() == member)
}

pub(crate) fn sender_of(message: &Message) -> Option<String> {
    message
        .header()
        .sender()
        .map(|sender| sender.as_str().to_owned())
}
