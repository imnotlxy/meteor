//! MSC4140 delayed events: an event the server sends by itself unless told
//! otherwise in time, which is how a call member that drops out leaves, as a
//! sticky message or, in the older call modes, as an empty state event.
//!
//! Servers take them at unstable paths so far, and Synapse answers the stable
//! ones with 404 even where it advertises the feature, so the unstable paths
//! go first and the stable ones only when a server doesn't know those. Older
//! servers know neither and take the delay as a query parameter of the
//! ordinary endpoints instead. Whichever form answered is used from then on.

use super::requests::{
    DELAY_PARAMETER, DelayedAction, DelayedPaths, LegacyUpdate, Queried, Schedule, Scheduled,
    Stable, Unstable, Update,
};
use crate::crypto::{CryptoError, Security};
use crate::send::MachineMessages;
use futures_util::{FutureExt, future::BoxFuture};
use meteor_net::{AuthInput, EndpointFailure, Net, NetError, PathInput};
use meteor_sync::sticky::STICKY_DURATION_PARAMETER;
use ruma::{
    OwnedRoomId, TransactionId,
    api::{
        FeatureFlag, OutgoingRequest,
        client::{
            discovery::get_capabilities, message::send_message_event, state::send_state_event,
        },
        error::ErrorKind,
    },
    events::{AnyMessageLikeEventContent, AnyStateEventContent, MessageLikeEventType},
    serde::Raw,
};
use serde::Deserialize;
use std::{
    marker::PhantomData,
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};

const UNSTABLE_FEATURE: &str = "org.matrix.msc4140";
const STABLE_FEATURE: &str = "org.matrix.msc4140.stable";
const UNSTABLE_CAPABILITY: &str = "org.matrix.msc4140.delayed_events";
const STABLE_CAPABILITY: &str = "m.delayed_events";

/// Whether the server sends delayed events, for the call to decide what to
/// do without: on a server that doesn't, a member that drops out stays until
/// its sticky membership expires.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DelayedEventSupport {
    Unsupported,
    /// `max_delay` is the longest delay the server takes, if it tells.
    Supported {
        max_delay: Option<Duration>,
    },
}

/// A delayed event to schedule.
#[derive(Clone, Debug)]
pub struct DelayedEvent {
    pub room_id: OwnedRoomId,
    pub event_type: String,
    pub content: Raw<AnyMessageLikeEventContent>,
    pub delay: Duration,
    /// Makes the event, once sent, sticky for this long.
    pub sticky_duration: Option<Duration>,
}

/// A delayed state event to schedule, as the call member events of the older
/// call modes leave. State events are never encrypted, nor sticky.
#[derive(Clone, Debug)]
pub struct DelayedStateEvent {
    pub room_id: OwnedRoomId,
    pub event_type: String,
    pub state_key: String,
    pub content: Raw<AnyStateEventContent>,
    pub delay: Duration,
}

#[derive(Debug, thiserror::Error)]
pub enum DelayedEventError {
    /// The server doesn't advertise delayed events, or knows none of their
    /// forms.
    #[error("the server does not support delayed events")]
    Unsupported,
    /// The delayed event was sent, cancelled or never there.
    #[error("there is no such delayed event")]
    NotFound,
    #[error(transparent)]
    Crypto(CryptoError),
    #[error(transparent)]
    Net(#[from] NetError),
}

/// The forms of the requests, in the order they are tried.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Paths {
    Unstable,
    Stable,
    /// The query parameter of the ordinary endpoints for scheduling, and the
    /// action in the body for updating.
    Legacy,
}

/// The features of `/versions`.
#[derive(Clone, Copy, Debug)]
struct Advertised {
    unstable: bool,
    stable: bool,
}

impl Advertised {
    /// A server that ignores the delay parameter sends the event right away,
    /// so that form is only for a server that advertises the unstable feature
    /// it belongs to.
    fn schedule_order(self) -> &'static [Paths] {
        match self.unstable {
            true => &[Paths::Unstable, Paths::Stable, Paths::Legacy],
            false => &[Paths::Unstable, Paths::Stable],
        }
    }
}

const UPDATE_ORDER: &[Paths] = &[Paths::Unstable, Paths::Stable, Paths::Legacy];

/// The delayed events of an account.
pub struct DelayedEvents {
    net: Net,
    security: Arc<Security>,
    machine: Arc<MachineMessages>,
    /// Kept apart, as servers that moved on to the dedicated schedule paths
    /// may still have the older updates only.
    scheduled_at: Mutex<Option<Paths>>,
    updated_at: Mutex<Option<Paths>>,
}

impl DelayedEvents {
    pub(crate) fn new(net: Net, security: Arc<Security>, machine: Arc<MachineMessages>) -> Self {
        Self {
            net,
            security,
            machine,
            scheduled_at: Mutex::new(None),
            updated_at: Mutex::new(None),
        }
    }

    /// What `/versions` advertises, with the longest delay the capabilities
    /// allow. That a feature is advertised doesn't mean that its paths work,
    /// which only [`Self::schedule`] finds out.
    pub async fn support(&self) -> Result<DelayedEventSupport, NetError> {
        if self.advertised().await?.is_none() {
            return Ok(DelayedEventSupport::Unsupported);
        }
        let capabilities = self
            .net
            .send(get_capabilities::v3::Request::new())
            .await?
            .capabilities;
        let max_delay = [STABLE_CAPABILITY, UNSTABLE_CAPABILITY]
            .into_iter()
            .find_map(|name| {
                let capability = capabilities.get(name)?;
                serde_json::from_value::<Capability>(capability.into_owned()).ok()
            })
            .and_then(|capability| capability.max_delay_ms)
            .map(Duration::from_millis);
        Ok(DelayedEventSupport::Supported { max_delay })
    }

    /// `None` if neither feature is advertised.
    async fn advertised(&self) -> Result<Option<Advertised>, NetError> {
        let versions = self.net.supported_versions().await?;
        let has = |feature: &str| versions.features.contains(&FeatureFlag::from(feature));
        let advertised = Advertised {
            unstable: has(UNSTABLE_FEATURE),
            stable: has(STABLE_FEATURE),
        };
        Ok((advertised.unstable || advertised.stable).then_some(advertised))
    }

    /// Schedules `event` and returns the ID that updates it. In an encrypted
    /// room the event is encrypted now, with the room key of now.
    pub async fn schedule(&self, event: DelayedEvent) -> Result<String, DelayedEventError> {
        let Some(advertised) = self.advertised().await? else {
            return Err(DelayedEventError::Unsupported);
        };
        let txn_id = TransactionId::new();
        let (event, txn_id) = (&event, &*txn_id);
        self.first_answering(
            &self.scheduled_at,
            advertised.schedule_order(),
            |paths| match paths {
                Paths::Unstable => self.message_at::<Unstable>(event, txn_id).boxed(),
                Paths::Stable => self.message_at::<Stable>(event, txn_id).boxed(),
                Paths::Legacy => self.legacy_message(event, txn_id).boxed(),
            },
        )
        .await
    }

    async fn message_at<P: DelayedPaths>(
        &self,
        event: &DelayedEvent,
        txn_id: &TransactionId,
    ) -> Result<String, CryptoError> {
        self.encrypted(event, |event_type, content| {
            Schedule::<P>::of_message(
                event.room_id.clone(),
                txn_id.to_owned(),
                event_type,
                content,
                millis(event.delay),
                event.sticky_duration.map(millis),
            )
        })
        .await
    }

    async fn legacy_message(
        &self,
        event: &DelayedEvent,
        txn_id: &TransactionId,
    ) -> Result<String, CryptoError> {
        let mut query = vec![(DELAY_PARAMETER, millis(event.delay))];
        query.extend(
            event
                .sticky_duration
                .map(|duration| (STICKY_DURATION_PARAMETER, millis(duration))),
        );
        self.encrypted(event, |event_type, content| {
            Queried::<_, Scheduled>::new(
                send_message_event::v3::Request::new_raw(
                    event.room_id.clone(),
                    txn_id.to_owned(),
                    event_type,
                    content,
                ),
                query,
            )
        })
        .await
    }

    /// Schedules the state event `event` and returns the ID that updates it.
    pub async fn schedule_state(
        &self,
        event: DelayedStateEvent,
    ) -> Result<String, DelayedEventError> {
        let Some(advertised) = self.advertised().await? else {
            return Err(DelayedEventError::Unsupported);
        };
        let txn_id = TransactionId::new();
        let (event, txn_id) = (&event, &*txn_id);
        self.first_answering(
            &self.scheduled_at,
            advertised.schedule_order(),
            |paths| match paths {
                Paths::Unstable => self.plain(state_at::<Unstable>(event, txn_id)).boxed(),
                Paths::Stable => self.plain(state_at::<Stable>(event, txn_id)).boxed(),
                Paths::Legacy => self
                    .plain(Queried::<_, Scheduled>::new(
                        send_state_event::v3::Request::new_raw(
                            event.room_id.clone(),
                            event.event_type.as_str().into(),
                            event.state_key.clone(),
                            event.content.clone(),
                        ),
                        vec![(DELAY_PARAMETER, millis(event.delay))],
                    ))
                    .boxed(),
            },
        )
        .await
    }

    /// Sends what `request` makes of the event, encrypted if its room is.
    async fn encrypted<R>(
        &self,
        event: &DelayedEvent,
        request: impl FnOnce(MessageLikeEventType, Raw<AnyMessageLikeEventContent>) -> R,
    ) -> Result<String, CryptoError>
    where
        R: OutgoingRequest<IncomingResponse = Scheduled> + Clone,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        let scheduled = self
            .machine
            .send_through(
                self.security.outgoing(),
                &event.room_id,
                &event.event_type,
                event.content.clone(),
                request,
            )
            .await?;
        Ok(scheduled.delay_id)
    }

    async fn plain<R>(&self, request: R) -> Result<String, CryptoError>
    where
        R: OutgoingRequest<IncomingResponse = Scheduled> + Clone,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        Ok(self.machine.send_plain(request).await?.delay_id)
    }

    /// Restarts, sends or cancels the delayed event `delay_id`.
    pub async fn update(
        &self,
        delay_id: &str,
        action: DelayedAction,
    ) -> Result<(), DelayedEventError> {
        self.first_answering(&self.updated_at, UPDATE_ORDER, |paths| match paths {
            Paths::Unstable => self.send_update::<Unstable>(delay_id, action).boxed(),
            Paths::Stable => self.send_update::<Stable>(delay_id, action).boxed(),
            Paths::Legacy => async move {
                let request = LegacyUpdate {
                    delay_id: delay_id.to_owned(),
                    action,
                };
                self.net.send(request).await?;
                Ok(())
            }
            .boxed(),
        })
        .await
        .map_err(|error| match error {
            DelayedEventError::Net(error) if error.api_kind() == Some(&ErrorKind::NotFound) => {
                DelayedEventError::NotFound
            }
            error => error,
        })
    }

    async fn send_update<P: DelayedPaths>(
        &self,
        delay_id: &str,
        action: DelayedAction,
    ) -> Result<(), CryptoError> {
        let request = Update::<P> {
            delay_id: delay_id.to_owned(),
            action,
            paths: PhantomData,
        };
        self.net.send(request).await?;
        Ok(())
    }

    /// Runs `attempt` with the form `answered_at` remembers, or else with each
    /// of `order` until the server knows one, which is remembered then. A
    /// form the server no longer knows, as after an upgrade or a downgrade,
    /// is forgotten and the others are asked.
    async fn first_answering<'a, T>(
        &self,
        answered_at: &Mutex<Option<Paths>>,
        order: &[Paths],
        attempt: impl Fn(Paths) -> BoxFuture<'a, Result<T, CryptoError>>,
    ) -> Result<T, DelayedEventError> {
        let known = *answered_at.lock().unwrap_or_else(PoisonError::into_inner);
        let known = known.filter(|paths| order.contains(paths));
        let order = known
            .into_iter()
            .chain(order.iter().copied().filter(|paths| Some(*paths) != known));
        for paths in order {
            match attempt(paths).await {
                Err(CryptoError::Net(error)) if is_unrecognized(&error) => {
                    let mut remembered = answered_at.lock().unwrap_or_else(PoisonError::into_inner);
                    if *remembered == Some(paths) {
                        *remembered = None;
                    }
                }
                answer => {
                    if answer.is_ok() {
                        *answered_at.lock().unwrap_or_else(PoisonError::into_inner) = Some(paths);
                    }
                    return answer.map_err(DelayedEventError::from_crypto);
                }
            }
        }
        Err(DelayedEventError::Unsupported)
    }
}

fn state_at<P: DelayedPaths>(event: &DelayedStateEvent, txn_id: &TransactionId) -> Schedule<P> {
    Schedule::of_state(
        event.room_id.clone(),
        txn_id.to_owned(),
        event.event_type.clone(),
        event.state_key.clone(),
        event.content.clone(),
        millis(event.delay),
    )
}

impl DelayedEventError {
    fn from_crypto(error: CryptoError) -> Self {
        match error {
            CryptoError::Net(error) => Self::Net(error),
            error => Self::Crypto(error),
        }
    }
}

#[derive(Deserialize)]
struct Capability {
    max_delay_ms: Option<u64>,
}

/// What a server answers for paths it doesn't have. A 404 with a Matrix
/// error of another kind, like `M_NOT_FOUND` for an unknown delay ID, comes
/// from the endpoint.
pub(super) fn is_unrecognized(error: &NetError) -> bool {
    match error.api_kind() {
        Some(ErrorKind::Unrecognized) => true,
        Some(_) => false,
        None => matches!(
            error.status(),
            Some(http::StatusCode::NOT_FOUND | http::StatusCode::METHOD_NOT_ALLOWED)
        ),
    }
}

fn millis(duration: Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

#[cfg(test)]
#[path = "delayed_tests.rs"]
mod tests;
