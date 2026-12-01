//! The app's side of UnifiedPush while it runs: it owns the service name,
//! registers with the distributor the user chose and takes what distributors
//! call it with.
//!
//! A distributor that is neither on the bus nor startable by it is waited
//! for rather than taken for removed: one started at login may come after
//! the app, or be on its way through an update. When it is back, the app
//! hears of it through [`Event::DistributorBack`].
//!
//! What a distributor says is kept before it is answered (`calls.rs`), and
//! what the app registers is kept before the distributor is asked: a token
//! that could not be kept is one no call would be taken with.

use super::{
    DISTRIBUTOR_INTERFACE, DISTRIBUTOR_PATH, DISTRIBUTOR_PREFIX, Registration,
    calls::{self, Call},
    failure, name,
};
use crate::{
    APP_NAME, Bus,
    link::is_gone,
    wire::{self, BUS, BUS_PATH},
};
use futures_util::StreamExt;
use std::{
    collections::{BTreeSet, HashMap},
    io::Read,
    path::PathBuf,
    sync::{Arc, Mutex, PoisonError},
};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use zbus::{Connection, Message, MessageStream, OwnedVariant, Variant, message::Type};

/// An app on the bus that delivers UnifiedPush messages.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Distributor {
    /// Its name on the bus.
    pub id: String,
    /// What the user knows it by.
    pub name: String,
}

/// What a distributor tells the app, and what becomes of a registration.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    /// The registration has an endpoint, new or the one it had.
    NewEndpoint(String),
    /// The distributor ended the registration.
    Unregistered,
    /// The app could not be registered, for the specification's reason where
    /// the distributor gave one, or one of [`failure`].
    RegistrationFailed(Option<String>),
    /// The chosen distributor is on the bus again after a registration that
    /// could not reach it.
    DistributorBack,
    /// A push, as the application server sent it.
    Message(Vec<u8>),
}

/// The session bus can't be reached.
#[derive(Debug)]
pub struct Unavailable(pub zbus::Error);

impl std::fmt::Display for Unavailable {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "the session bus can't be reached: {}", self.0)
    }
}

impl std::error::Error for Unavailable {}

/// What the connector holds while the app uses UnifiedPush.
struct Open {
    connection: Connection,
    owns_name: bool,
    serving: JoinHandle<()>,
    closed: CancellationToken,
    /// The serial of the `ReleaseName` sent on closing, whose answer is the
    /// last thing served.
    released: Arc<Mutex<Option<std::num::NonZeroU32>>>,
}

pub struct Connector {
    inner: Arc<Inner>,
    /// One attempt at a time, and none kept that failed, so that the next
    /// call tries again.
    open: tokio::sync::Mutex<Option<Open>>,
    /// Holds a close back right before it lets go of the name: the first is
    /// cancelled once it is held, the second lets it go on.
    #[cfg(test)]
    held_release: std::sync::Mutex<Option<(CancellationToken, CancellationToken)>>,
}

struct Inner {
    bus: Bus,
    service: String,
    data_dir: PathBuf,
    events: UnboundedSender<Event>,
    /// The distributor a registration could not reach, until it is back.
    awaited: Mutex<Option<String>>,
}

impl Connector {
    /// What distributors say comes on the receiver. The registration is kept
    /// in `data_dir`, the app's data directory.
    pub fn new(
        bus: Bus,
        service: impl Into<String>,
        data_dir: impl Into<PathBuf>,
    ) -> (Self, UnboundedReceiver<Event>) {
        let (events, receiver) = unbounded_channel();
        let inner = Arc::new(Inner {
            bus,
            service: service.into(),
            data_dir: data_dir.into(),
            events,
            awaited: Mutex::default(),
        });
        let connector = Self {
            inner,
            open: tokio::sync::Mutex::new(None),
            #[cfg(test)]
            held_release: std::sync::Mutex::default(),
        };
        (connector, receiver)
    }

    /// The registration as the file has it: read again on every call, as the
    /// helper may have written it since.
    pub fn registration(&self) -> Registration {
        Registration::load(&self.inner.data_dir)
    }

    /// The distributors on the bus, and those it can start.
    pub async fn distributors(&self) -> Result<Vec<Distributor>, Unavailable> {
        let (connection, _) = self.opened().await?;
        let listed = async {
            let running = wire::names(&connection, "ListNames").await?;
            // An installed distributor that is not running is started by
            // the bus.
            let activatable = wire::names(&connection, "ListActivatableNames").await?;
            Ok::<_, zbus::Error>(running.into_iter().chain(activatable))
        };
        let names: BTreeSet<String> = listed.await.map_err(Unavailable)?.collect();
        Ok(names
            .into_iter()
            .filter_map(|id| {
                let name = id.strip_prefix(DISTRIBUTOR_PREFIX)?.to_owned();
                Some(Distributor { id, name })
            })
            .collect())
    }

    /// Chooses `distributor` and asks it for an endpoint, which comes as an
    /// [`Event::NewEndpoint`]. Registering again with the same distributor is
    /// how the app tells it that it is still there.
    pub async fn register(&self, distributor: &str) -> Result<(), Unavailable> {
        let inner = &self.inner;
        let (connection, owns_name) = self.opened().await?;
        if !owns_name {
            inner.tell(Event::RegistrationFailed(Some(
                failure::NAME_TAKEN.to_owned(),
            )));
            return Ok(());
        }
        let before = self.registration();
        let other_distributor = before.distributor.as_deref() != Some(distributor);
        if other_distributor && before.token.is_some() {
            inner.unregister_from(&connection, &before).await?;
        }
        let Some(fresh) = new_token() else {
            inner.tell(Event::RegistrationFailed(None));
            return Ok(());
        };
        let kept = Registration::update(&inner.data_dir, |current| {
            let same = current.distributor.as_deref() == Some(distributor);
            let token = current.token.clone().filter(|_| same).unwrap_or(fresh);
            Some(Registration {
                distributor: Some(distributor.to_owned()),
                endpoint: current.endpoint.clone().filter(|_| same),
                token: Some(token),
                ended: false,
            })
        });
        let token = match kept {
            Ok(Some(Registration {
                token: Some(token), ..
            })) => token,
            other => {
                if let Err(error) = other {
                    eprintln!("meteor: the UnifiedPush registration was not kept: {error}");
                }
                inner.tell(Event::RegistrationFailed(None));
                return Ok(());
            }
        };
        inner.set_awaited(None);
        let asked: HashMap<&str, Variant<'_>> = HashMap::from([
            ("service", Variant::from(inner.service.as_str())),
            ("token", Variant::from(token.as_str())),
            ("description", Variant::from(APP_NAME)),
        ]);
        let reply = connection
            .call_method(
                Some(distributor),
                DISTRIBUTOR_PATH,
                Some(DISTRIBUTOR_INTERFACE),
                "Register",
                &(asked,),
            )
            .await;
        let answer = match reply {
            Ok(reply) => reply
                .body()
                .deserialize::<HashMap<String, OwnedVariant>>()
                .ok(),
            Err(zbus::Error::FDO(error))
                if matches!(*error, zbus::fdo::Error::ServiceUnknown(_)) =>
            {
                inner.set_awaited(Some(distributor.to_owned()));
                inner.tell(Event::RegistrationFailed(Some(
                    failure::UNREACHABLE.to_owned(),
                )));
                return Ok(());
            }
            Err(error) if is_gone(&error) || connection.is_closed() => {
                return Err(Unavailable(error));
            }
            Err(error) => {
                eprintln!("meteor: {distributor} did not register: {error}");
                None
            }
        };
        let Some(mut answer) = answer else {
            inner.tell(Event::RegistrationFailed(None));
            return Ok(());
        };
        let mut string = |name: &str| {
            answer
                .remove(name)
                .and_then(|value| String::try_from(value).ok())
        };
        if string("success").as_deref() != Some("REGISTRATION_SUCCEEDED") {
            inner.tell(Event::RegistrationFailed(string("reason")));
        }
        Ok(())
    }

    /// Ends the registration, so that its endpoint delivers no more, and
    /// keeps the choice of distributor.
    pub async fn unregister(&self) -> Result<(), Unavailable> {
        self.inner.set_awaited(None);
        let registration = self.registration();
        if registration.token.is_none() {
            return Ok(());
        }
        let (connection, _) = self.opened().await?;
        self.inner
            .unregister_from(&connection, &registration)
            .await?;
        let token = registration.token;
        let kept = Registration::update(&self.inner.data_dir, |current| {
            (current.token == token).then_some(Registration {
                token: None,
                endpoint: None,
                ..current
            })
        });
        if let Err(error) = kept {
            eprintln!("meteor: the UnifiedPush registration was not kept: {error}");
        }
        Ok(())
    }

    /// Lets go of the name on the bus and the connection. The next call
    /// takes them again, once this is done.
    ///
    /// Every call the bus sends to the name until it lets the name go comes
    /// in before the answer to `ReleaseName`, as one connection's messages
    /// keep their order, so they are taken in until that answer, as the
    /// helper does: none goes to a process that no longer listens.
    pub async fn close(&self) {
        self.inner.set_awaited(None);
        let mut open = self.open.lock().await;
        let Some(current) = open.take() else {
            return;
        };
        self.pause_release().await;
        let released = match current.owns_name {
            true => self.release(&current).await,
            false => false,
        };
        if !released {
            current.closed.cancel();
        }
        let _ = current.serving.await;
        if let Err(error) = current.connection.close().await {
            eprintln!("meteor: the bus connection did not close: {error}");
        }
    }

    /// Whether `ReleaseName` went out, whose answer then ends the serving.
    async fn release(&self, open: &Open) -> bool {
        let release = Message::method_call(BUS_PATH, "ReleaseName")
            .destination(BUS)
            .interface(BUS)
            .build(&(self.inner.service.as_str(),));
        let release = match release {
            Ok(release) => release,
            Err(error) => {
                eprintln!("meteor: the UnifiedPush name was not given back: {error}");
                return false;
            }
        };
        *open.released.lock().unwrap_or_else(PoisonError::into_inner) =
            Some(release.primary_header().serial_num());
        match open.connection.send(&release).await {
            Ok(()) => true,
            Err(error) => {
                if !is_gone(&error) {
                    eprintln!("meteor: the UnifiedPush name was not given back: {error}");
                }
                false
            }
        }
    }

    #[cfg(test)]
    fn hold_release(&self) -> (CancellationToken, CancellationToken) {
        let held = (CancellationToken::new(), CancellationToken::new());
        *self
            .held_release
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Some(held.clone());
        held
    }

    #[cfg(test)]
    async fn pause_release(&self) {
        let held = self
            .held_release
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some((reached, released)) = held {
            reached.cancel();
            released.cancelled().await;
        }
    }

    #[cfg(not(test))]
    async fn pause_release(&self) {}

    /// The connection, made and with the name asked for unless that is done,
    /// and whether the name is the app's.
    async fn opened(&self) -> Result<(Connection, bool), Unavailable> {
        let mut open = self.open.lock().await;
        if let Some(current) = open.as_ref()
            && !current.connection.is_closed()
        {
            return Ok((current.connection.clone(), current.owns_name));
        }
        if let Some(gone) = open.take() {
            gone.closed.cancel();
        }
        let made = self
            .inner
            .connect_and_take_name()
            .await
            .map_err(Unavailable)?;
        let opened = (made.connection.clone(), made.owns_name);
        *open = Some(made);
        Ok(opened)
    }
}

impl Inner {
    fn tell(&self, event: Event) {
        // Nobody listening is the app shutting down.
        let _ = self.events.send(event);
    }

    fn set_awaited(&self, distributor: Option<String>) {
        *self.awaited.lock().unwrap_or_else(PoisonError::into_inner) = distributor;
    }

    async fn connect_and_take_name(self: &Arc<Self>) -> zbus::Result<Open> {
        let connection = self.bus.connect().await?;
        // Made first, so that it sees whatever comes once the name is ours.
        let incoming = MessageStream::from(&connection);
        wire::add_match(
            &connection,
            &format!(
                "type='signal',sender='{bus}',interface='{bus}',path='{path}',\
                 member='NameOwnerChanged',arg0namespace='{namespace}'",
                bus = wire::BUS,
                path = wire::BUS_PATH,
                namespace = DISTRIBUTOR_PREFIX.trim_end_matches('.'),
            ),
        )
        .await?;
        // The helper started for a call lets the app take the name at once.
        let owns_name = name::own(&connection, &self.service).await?;
        if !owns_name {
            eprintln!("meteor: {} is held elsewhere", self.service);
        }
        let closed = CancellationToken::new();
        let released = Arc::default();
        let serving = tokio::spawn(Arc::clone(self).serve(
            connection.clone(),
            incoming,
            closed.clone(),
            Arc::clone(&released),
        ));
        Ok(Open {
            connection,
            owns_name,
            serving,
            closed,
            released,
        })
    }

    async fn serve(
        self: Arc<Self>,
        connection: Connection,
        mut incoming: MessageStream,
        closed: CancellationToken,
        released: Arc<Mutex<Option<std::num::NonZeroU32>>>,
    ) {
        loop {
            let message = tokio::select! {
                () = closed.cancelled() => return,
                message = incoming.next() => message,
            };
            let Some(Ok(message)) = message else {
                return;
            };
            let release = *released.lock().unwrap_or_else(PoisonError::into_inner);
            if release.is_some() && message.header().reply_serial() == release {
                return;
            }
            match message.message_type() {
                Type::Signal => {
                    if let Some((name, Some(_))) = wire::owner_change(&message) {
                        let mut awaited =
                            self.awaited.lock().unwrap_or_else(PoisonError::into_inner);
                        if awaited.as_deref() == Some(name.as_str()) {
                            *awaited = None;
                            self.tell(Event::DistributorBack);
                        }
                    }
                }
                Type::MethodCall => {
                    // Read for each call: the helper may have written it
                    // since the last one.
                    let registration = Registration::load(&self.data_dir);
                    let taken =
                        calls::take(&connection, &message, |token| registration.knows(token)).await;
                    let kept = match taken {
                        Ok(Some(received)) => {
                            calls::keep(&connection, &self.data_dir, received).await
                        }
                        Ok(None) => Ok(None),
                        Err(error) => Err(error),
                    };
                    match kept {
                        Ok(Some(call)) => self.take_in(call),
                        Ok(None) => {}
                        Err(_) => return,
                    }
                }
                _ => {}
            }
        }
    }

    /// Tells of a call that was kept and answered.
    fn take_in(&self, call: Call) {
        self.tell(match call {
            Call::NewEndpoint { endpoint, .. } => Event::NewEndpoint(endpoint),
            Call::Unregistered { .. } => Event::Unregistered,
            Call::Message { content, .. } => Event::Message(content),
        });
    }

    async fn unregister_from(
        &self,
        connection: &Connection,
        registration: &Registration,
    ) -> Result<(), Unavailable> {
        let (Some(distributor), Some(token)) = (&registration.distributor, &registration.token)
        else {
            return Ok(());
        };
        let asked: HashMap<&str, Variant<'_>> =
            HashMap::from([("token", Variant::from(token.as_str()))]);
        let reply = connection
            .call_method(
                Some(distributor.as_str()),
                DISTRIBUTOR_PATH,
                Some(DISTRIBUTOR_INTERFACE),
                "Unregister",
                &(asked,),
            )
            .await;
        match reply {
            Ok(_) => Ok(()),
            Err(error) if is_gone(&error) || connection.is_closed() => Err(Unavailable(error)),
            Err(error) => {
                // A distributor that is gone forgets the token along with
                // itself.
                eprintln!("meteor: {distributor} did not unregister: {error}");
                Ok(())
            }
        }
    }
}

/// What the distributor knows the app by: 16 bytes nobody can guess, in hex.
/// `None` without the system's source of them.
fn new_token() -> Option<String> {
    let mut bytes = [0_u8; 16];
    std::fs::File::open("/dev/urandom")
        .and_then(|mut source| source.read_exact(&mut bytes))
        .ok()?;
    Some(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

#[cfg(test)]
#[path = "connector_tests.rs"]
mod tests;
