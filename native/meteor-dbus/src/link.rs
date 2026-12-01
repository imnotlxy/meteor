//! A connection to the session bus, made when there is something to send and
//! replaced when it turns out to be gone.
//!
//! Nothing here fails for a missing bus: the work at hand is dropped, and the
//! next work tries again, which is also how a bus that starts late gets
//! noticed without polling. GTK's own connection ends the app along with the
//! bus, so a connection lost here is one that went on its own.
//!
//! A connection that failed is never kept: every attempt makes a new one.

use futures_util::{StreamExt, future::BoxFuture};
use std::{
    collections::HashMap,
    future::Future,
    num::NonZeroU32,
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;
use zbus::{Connection, Message, MessageStream, connection::Builder, message::Type};

use crate::wire;

/// Which bus to talk on: the session's, or the one at an address.
#[derive(Clone, Debug, Default)]
pub struct Bus {
    address: Option<String>,
    /// Holds each attempt to connect back until a test lets it go, as on a
    /// slow bus.
    #[cfg(any(test, feature = "testing"))]
    gate: Option<crate::testing::ConnectGate>,
}

impl Bus {
    /// The bus of the user's session, as its environment names it.
    pub fn session() -> Self {
        Self::default()
    }

    pub fn at(address: impl Into<String>) -> Self {
        Self {
            address: Some(address.into()),
            #[cfg(any(test, feature = "testing"))]
            gate: None,
        }
    }

    /// Like [`Self::at`], with every attempt to connect held at `gate`.
    #[cfg(any(test, feature = "testing"))]
    pub fn gated(address: impl Into<String>, gate: crate::testing::ConnectGate) -> Self {
        Self {
            address: Some(address.into()),
            gate: Some(gate),
        }
    }

    pub async fn connect(&self) -> zbus::Result<Connection> {
        #[cfg(any(test, feature = "testing"))]
        if let Some(gate) = &self.gate {
            gate.pass().await;
        }
        match &self.address {
            Some(address) => Builder::address(address.as_str()).build().await,
            None => Connection::session().await,
        }
    }
}

/// Who a [`Link`] connects for.
pub(crate) trait Peer: Send + Sync + 'static {
    /// The link the peer connects through, for the reader of a connection to
    /// tell it gone.
    fn link(&self) -> &Link;

    /// The match rules of the signals [`Peer::signal`] is to get.
    fn rules(&self) -> Vec<String>;

    /// Sets up a new connection, whose signals already come in.
    fn connected(self: Arc<Self>, connection: Connection) -> BoxFuture<'static, zbus::Result<()>>;

    /// Follows the end of a connection, or a failed attempt at one.
    fn lost(&self);

    /// A signal that came on the connection, in the order the bus sent them.
    fn signal(self: &Arc<Self>, message: &Message);
}

pub(crate) struct Link {
    bus: Bus,
    /// What the first call of a connection asks the bus about, which has to
    /// be a name a Flatpak bus proxy lets through.
    probed: &'static str,
    state: Mutex<State>,
    /// Ends the readers of every connection once nobody uses the link.
    ended: CancellationToken,
    /// Where the answers to calls sent with [`Link::send_call`] go, by the
    /// serial of their call.
    awaited: Mutex<HashMap<NonZeroU32, oneshot::Sender<Message>>>,
}

#[derive(Default)]
struct State {
    live: Option<Live>,
    is_opening: bool,
    made: u64,
}

#[derive(Clone)]
struct Live {
    serial: u64,
    connection: Connection,
    /// Ends the calls left unanswered once this connection is gone.
    lost: CancellationToken,
}

/// Lets the next attempt through however this one ends, also when the task
/// that makes it is dropped halfway.
struct Opening<'a>(&'a Link);

impl Drop for Opening<'_> {
    fn drop(&mut self) {
        self.0.state().is_opening = false;
    }
}

pub(crate) fn is_gone(error: &zbus::Error) -> bool {
    matches!(error, zbus::Error::InputOutput(_))
}

impl Link {
    pub(crate) fn new(bus: Bus, probed: &'static str) -> Self {
        Self {
            bus,
            probed,
            state: Mutex::default(),
            ended: CancellationToken::new(),
            awaited: Mutex::default(),
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn is_connected(&self) -> bool {
        self.state().live.is_some()
    }

    /// Lets go of the connection and stops reading from it, for good.
    pub(crate) fn end(&self) {
        self.ended.cancel();
        if let Some(live) = self.state().live.take() {
            live.lost.cancel();
        }
    }

    /// Makes a connection unless there is one.
    ///
    /// Returns at once while another attempt is under way: a peer that
    /// accepts the socket and then says nothing would hold everyone waiting
    /// for it forever. The attempt itself has that risk, so nothing that has
    /// to finish, like the app's launch, may wait for it.
    pub(crate) async fn open<P: Peer>(&self, peer: &Arc<P>) {
        {
            let mut state = self.state();
            if state.live.is_some() || state.is_opening || self.ended.is_cancelled() {
                return;
            }
            state.is_opening = true;
        }
        let opening = Opening(self);
        let connection = self.handshake().await;
        let Some(connection) = connection else {
            drop(opening);
            peer.lost();
            return;
        };
        // Made before the rules are, so that it sees whatever follows them.
        let stream = MessageStream::from(&connection);
        let live = {
            let mut state = self.state();
            state.made += 1;
            let live = Live {
                serial: state.made,
                connection: connection.clone(),
                lost: self.ended.child_token(),
            };
            state.live = Some(live.clone());
            live
        };
        drop(opening);
        tokio::spawn(read(stream, live.clone(), Arc::clone(peer)));
        let set_up = async {
            for rule in peer.rules() {
                wire::add_match(&connection, &rule).await?;
            }
            Arc::clone(peer).connected(connection.clone()).await
        };
        let failed = tokio::select! {
            () = live.lost.cancelled() => false,
            result = set_up => result.is_err(),
        };
        if failed {
            self.discard(&live, peer.as_ref());
        }
    }

    /// Connects with a plain call, which is what tells a bus that answers
    /// from a socket that only accepts.
    async fn handshake(&self) -> Option<Connection> {
        let connection = self.bus.connect().await.ok()?;
        wire::name_has_owner(&connection, self.probed).await.ok()?;
        Some(connection)
    }

    /// Runs `action` on the connection, making one if there is none. `None`
    /// when it could not finish: there is no bus, the connection is still
    /// being made, or it went away with the call on it.
    ///
    /// An `action` that finds the connection gone runs once more on a new
    /// one, so whatever reveals a lost connection is not itself lost with it.
    pub(crate) async fn run<P, T, F, Fut>(&self, peer: &Arc<P>, action: F) -> Option<T>
    where
        P: Peer,
        F: Fn(Connection) -> Fut,
        Fut: Future<Output = zbus::Result<T>>,
    {
        self.open(peer).await;
        let (result, found_gone) = self.attempt(peer.as_ref(), &action).await;
        if !found_gone {
            return result;
        }
        self.open(peer).await;
        self.attempt(peer.as_ref(), &action).await.0
    }

    /// Like [`Link::run`] for what only makes sense on the present
    /// connection.
    pub(crate) async fn run_if_connected<P, T, F, Fut>(&self, peer: &P, action: F) -> Option<T>
    where
        P: Peer,
        F: Fn(Connection) -> Fut,
        Fut: Future<Output = zbus::Result<T>>,
    {
        self.attempt(peer, &action).await.0
    }

    async fn attempt<P, T, F, Fut>(&self, peer: &P, action: &F) -> (Option<T>, bool)
    where
        P: Peer,
        F: Fn(Connection) -> Fut,
        Fut: Future<Output = zbus::Result<T>>,
    {
        let live = self.state().live.clone();
        let Some(live) = live else {
            return (None, false);
        };
        let result = tokio::select! {
            () = live.lost.cancelled() => return (None, false),
            result = action(live.connection.clone()) => result,
        };
        match result {
            Ok(value) => (Some(value), false),
            Err(error) if is_gone(&error) || live.connection.is_closed() => {
                self.discard(&live, peer);
                (None, true)
            }
            // Any other failure loses this one piece of work just the same.
            Err(_) => (None, false),
        }
    }

    /// Sends the method call `message` on `connection`, and gives what its
    /// answer comes on, which the reader of the connection hands over. Once
    /// this returns, the call is on its way, ahead of anything sent later;
    /// what waits for the answer need not hold up what goes next.
    pub(crate) async fn send_call(
        &self,
        connection: &Connection,
        message: &Message,
    ) -> zbus::Result<oneshot::Receiver<Message>> {
        let (reached, answer) = oneshot::channel();
        let serial = message.primary_header().serial_num();
        self.awaited().insert(serial, reached);
        if let Err(error) = connection.send(message).await {
            self.awaited().remove(&serial);
            return Err(error);
        }
        Ok(answer)
    }

    fn awaited(&self) -> MutexGuard<'_, HashMap<NonZeroU32, oneshot::Sender<Message>>> {
        self.awaited.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Returns once everything the bus sent before now is taken in, signals
    /// included: the bus answers a question after them, and the reader gets
    /// to that answer last. Right away without a connection.
    #[cfg(any(test, feature = "testing"))]
    pub(crate) async fn settled(&self) {
        let live = self.state().live.clone();
        let Some(live) = live else {
            return;
        };
        let Ok(question) = Message::method_call(wire::BUS_PATH, "GetId")
            .destination(wire::BUS)
            .interface(wire::BUS)
            .build(&())
        else {
            return;
        };
        if let Ok(answer) = self.send_call(&live.connection, &question).await {
            tokio::select! {
                () = live.lost.cancelled() => {}
                _ = answer => {}
            }
        }
    }

    fn answered(&self, message: &Message) {
        if let Some(serial) = message.header().reply_serial()
            && let Some(reached) = self.awaited().remove(&serial)
        {
            let _ = reached.send(message.clone());
        }
    }

    fn discard<P: Peer>(&self, live: &Live, peer: &P) {
        {
            let mut state = self.state();
            if state.live.as_ref().map(|current| current.serial) != Some(live.serial) {
                return;
            }
            state.live = None;
        }
        live.lost.cancel();
        // Their answers went with the connection.
        self.awaited().clear();
        peer.lost();
    }
}

async fn read<P: Peer>(mut stream: MessageStream, live: Live, peer: Arc<P>) {
    loop {
        let message = tokio::select! {
            () = live.lost.cancelled() => return,
            message = stream.next() => message,
        };
        match message {
            Some(Ok(message)) => match message.message_type() {
                Type::Signal => peer.signal(&message),
                Type::MethodReturn | Type::Error => peer.link().answered(&message),
                Type::MethodCall => {}
            },
            Some(Err(_)) | None => break,
        }
    }
    peer.link().discard(&live, peer.as_ref());
}
