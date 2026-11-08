//! The requests of sticky and delayed events, which ruma's don't fit: Synapse
//! wants the delay and the sticky duration in the body of a delayed event and
//! the access token with its updates, and older servers take both as query
//! parameters of the ordinary endpoints.

use meteor_sync::sticky::STICKY_DURATION_PARAMETER;
use ruma::{
    OwnedRoomId, OwnedTransactionId,
    api::{
        IncomingResponse, Metadata, OutgoingBody, OutgoingRequest,
        auth_scheme::AccessToken,
        error::{DeserializationError, Error as ApiError, IntoHttpError},
        path_builder::{PathBuilder, SinglePath},
    },
    events::{AnyMessageLikeEventContent, AnyStateEventContent, MessageLikeEventType},
    serde::Raw,
};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use std::marker::PhantomData;

/// `R` with query parameters it doesn't have, which is how sticky events and
/// the older form of delayed events go through the ordinary endpoints. `T` is
/// what the server answers with those parameters.
#[derive(Debug)]
pub(super) struct Queried<R, T> {
    pub(super) request: R,
    pub(super) query: Vec<(&'static str, u64)>,
    pub(super) answer: PhantomData<fn() -> T>,
}

impl<R, T> Queried<R, T> {
    pub(super) fn new(request: R, query: Vec<(&'static str, u64)>) -> Self {
        Self {
            request,
            query,
            answer: PhantomData,
        }
    }
}

impl<R: Clone, T> Clone for Queried<R, T> {
    fn clone(&self) -> Self {
        Self::new(self.request.clone(), self.query.clone())
    }
}

impl<R: Metadata, T> Metadata for Queried<R, T> {
    const METHOD: http::Method = R::METHOD;
    const RATE_LIMITED: bool = R::RATE_LIMITED;
    type Authentication = R::Authentication;
    type PathBuilder = R::PathBuilder;
    const PATH_BUILDER: Self::PathBuilder = R::PATH_BUILDER;
}

impl<R, T> OutgoingRequest for Queried<R, T>
where
    R: OutgoingRequest,
    T: IncomingResponse<EndpointError = R::EndpointError>,
{
    type Body = R::Body;
    type EndpointError = R::EndpointError;
    type IncomingResponse = T;

    fn try_into_http_request_inner(
        self,
        base_url: &str,
        path_builder_input: <Self::PathBuilder as PathBuilder>::Input<'_>,
    ) -> Result<http::Request<Self::Body>, IntoHttpError> {
        let (mut parts, body) = self
            .request
            .try_into_http_request_inner(base_url, path_builder_input)?
            .into_parts();
        let mut uri = parts.uri.to_string();
        for (name, value) in self.query {
            let separator = if uri.contains('?') { '&' } else { '?' };
            uri.push_str(&format!("{separator}{name}={value}"));
        }
        parts.uri = uri.parse::<http::Uri>().map_err(http::Error::from)?;
        Ok(http::Request::from_parts(parts, body))
    }
}

/// The query parameter of the older form of delayed events, which sends them
/// to the ordinary endpoints.
pub(super) const DELAY_PARAMETER: &str = "org.matrix.msc4140.delay";

/// The name MSC4354 gives the sticky duration once stable.
const STABLE_STICKY_DURATION_FIELD: &str = "sticky_duration_ms";

/// Where a server takes delayed events.
pub(super) trait DelayedPaths: Send + Sync + 'static {
    const SCHEDULE: SinglePath;
    const UPDATE: SinglePath;
    /// The sticky duration in the body goes by the name of the same stage
    /// of the specification as the paths: a server knowing only one of them
    /// takes an unknown field without complaint and sends an event that
    /// isn't sticky.
    const STICKY_FIELD: &'static str;
}

/// The paths servers have now.
#[derive(Clone, Copy, Debug)]
pub(super) struct Unstable;

/// The paths of the spec.
#[derive(Clone, Copy, Debug)]
pub(super) struct Stable;

impl DelayedPaths for Unstable {
    const SCHEDULE: SinglePath = SinglePath::new(
        "/_matrix/client/unstable/org.matrix.msc4140/rooms/{room_id}/delayed_event/{event_type}/{txn_id}",
    );
    const UPDATE: SinglePath = SinglePath::new(
        "/_matrix/client/unstable/org.matrix.msc4140/delayed_events/{delay_id}/{action}",
    );
    const STICKY_FIELD: &'static str = STICKY_DURATION_PARAMETER;
}

impl DelayedPaths for Stable {
    const SCHEDULE: SinglePath =
        SinglePath::new("/_matrix/client/v3/rooms/{room_id}/delayed_event/{event_type}/{txn_id}");
    const UPDATE: SinglePath =
        SinglePath::new("/_matrix/client/v1/delayed_events/{delay_id}/{action}");
    const STICKY_FIELD: &'static str = STABLE_STICKY_DURATION_FIELD;
}

/// What a delayed event will send.
#[derive(Clone, Debug)]
pub(super) struct ScheduleBody {
    pub(super) delay_ms: u64,
    pub(super) content: Box<RawValue>,
    pub(super) state_key: Option<String>,
    pub(super) sticky_duration_ms: Option<u64>,
}

/// [`ScheduleBody`] with the sticky duration under `sticky_field`.
struct NamedBody<'a> {
    body: &'a ScheduleBody,
    sticky_field: &'static str,
}

impl Serialize for NamedBody<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap;
        let mut map = serializer.serialize_map(None)?;
        map.serialize_entry("delay_ms", &self.body.delay_ms)?;
        map.serialize_entry("content", &self.body.content)?;
        if let Some(state_key) = &self.body.state_key {
            map.serialize_entry("state_key", state_key)?;
        }
        if let Some(duration) = self.body.sticky_duration_ms {
            map.serialize_entry(self.sticky_field, &duration)?;
        }
        map.end()
    }
}

#[derive(Debug)]
pub(super) struct Schedule<P> {
    pub(super) room_id: OwnedRoomId,
    pub(super) event_type: String,
    pub(super) txn_id: OwnedTransactionId,
    pub(super) body: ScheduleBody,
    pub(super) paths: PhantomData<P>,
}

impl<P> Clone for Schedule<P> {
    fn clone(&self) -> Self {
        Self {
            room_id: self.room_id.clone(),
            event_type: self.event_type.clone(),
            txn_id: self.txn_id.clone(),
            body: self.body.clone(),
            paths: PhantomData,
        }
    }
}

impl<P> Schedule<P> {
    /// Of a message-like event, which may be encrypted by now.
    pub(super) fn of_message(
        room_id: OwnedRoomId,
        txn_id: OwnedTransactionId,
        event_type: MessageLikeEventType,
        content: Raw<AnyMessageLikeEventContent>,
        delay_ms: u64,
        sticky_duration_ms: Option<u64>,
    ) -> Self {
        Self {
            room_id,
            event_type: event_type.to_string(),
            txn_id,
            body: ScheduleBody {
                delay_ms,
                content: content.into_json(),
                state_key: None,
                sticky_duration_ms,
            },
            paths: PhantomData,
        }
    }

    /// Of a state event, which the body tells from a message by its state key.
    pub(super) fn of_state(
        room_id: OwnedRoomId,
        txn_id: OwnedTransactionId,
        event_type: String,
        state_key: String,
        content: Raw<AnyStateEventContent>,
        delay_ms: u64,
    ) -> Self {
        Self {
            room_id,
            event_type,
            txn_id,
            body: ScheduleBody {
                delay_ms,
                content: content.into_json(),
                state_key: Some(state_key),
                sticky_duration_ms: None,
            },
            paths: PhantomData,
        }
    }
}

#[derive(Deserialize)]
pub(super) struct Scheduled {
    pub(super) delay_id: String,
}

impl IncomingResponse for Scheduled {
    type EndpointError = ApiError;

    fn try_from_http_response_inner(
        response: http::Response<&[u8]>,
    ) -> Result<Self, DeserializationError> {
        Ok(serde_json::from_slice(response.body())?)
    }
}

impl<P: DelayedPaths> Metadata for Schedule<P> {
    const METHOD: http::Method = http::Method::PUT;
    const RATE_LIMITED: bool = true;
    type Authentication = AccessToken;
    type PathBuilder = SinglePath;
    const PATH_BUILDER: SinglePath = P::SCHEDULE;
}

impl<P: DelayedPaths> OutgoingRequest for Schedule<P> {
    type Body = JsonBody;
    type EndpointError = ApiError;
    type IncomingResponse = Scheduled;

    fn try_into_http_request_inner(
        self,
        base_url: &str,
        path_builder_input: <Self::PathBuilder as PathBuilder>::Input<'_>,
    ) -> Result<http::Request<JsonBody>, IntoHttpError> {
        let url = Self::make_endpoint_url(
            path_builder_input,
            base_url,
            &[&self.room_id, &self.event_type, &self.txn_id],
            "",
        )?;
        let body = NamedBody {
            body: &self.body,
            sticky_field: P::STICKY_FIELD,
        };
        json_request(Self::METHOD, &url, &body)
    }
}

/// What can be done to a delayed event before it is sent.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DelayedAction {
    /// Starts the delay again.
    Restart,
    /// Sends the event now.
    Send,
    /// Drops the event.
    Cancel,
}

impl DelayedAction {
    fn as_str(self) -> &'static str {
        match self {
            Self::Restart => "restart",
            Self::Send => "send",
            Self::Cancel => "cancel",
        }
    }
}

#[derive(Debug)]
pub(super) struct Update<P> {
    pub(super) delay_id: String,
    pub(super) action: DelayedAction,
    pub(super) paths: PhantomData<P>,
}

impl<P> Clone for Update<P> {
    fn clone(&self) -> Self {
        Self {
            delay_id: self.delay_id.clone(),
            action: self.action,
            paths: PhantomData,
        }
    }
}

pub(super) struct Updated;

impl IncomingResponse for Updated {
    type EndpointError = ApiError;

    fn try_from_http_response_inner(
        _response: http::Response<&[u8]>,
    ) -> Result<Self, DeserializationError> {
        Ok(Self)
    }
}

impl<P: DelayedPaths> Metadata for Update<P> {
    const METHOD: http::Method = http::Method::POST;
    const RATE_LIMITED: bool = false;
    type Authentication = AccessToken;
    type PathBuilder = SinglePath;
    const PATH_BUILDER: SinglePath = P::UPDATE;
}

impl<P: DelayedPaths> OutgoingRequest for Update<P> {
    type Body = JsonBody;
    type EndpointError = ApiError;
    type IncomingResponse = Updated;

    fn try_into_http_request_inner(
        self,
        base_url: &str,
        path_builder_input: <Self::PathBuilder as PathBuilder>::Input<'_>,
    ) -> Result<http::Request<JsonBody>, IntoHttpError> {
        let url = Self::make_endpoint_url(
            path_builder_input,
            base_url,
            &[&self.delay_id, &self.action.as_str()],
            "",
        )?;
        json_request(Self::METHOD, &url, &serde_json::Map::new())
    }
}

/// The older form of an update, with the action in the body.
#[derive(Clone, Debug)]
pub(super) struct LegacyUpdate {
    pub(super) delay_id: String,
    pub(super) action: DelayedAction,
}

#[derive(Serialize)]
struct ActionBody {
    action: &'static str,
}

impl Metadata for LegacyUpdate {
    const METHOD: http::Method = http::Method::POST;
    const RATE_LIMITED: bool = false;
    type Authentication = AccessToken;
    type PathBuilder = SinglePath;
    const PATH_BUILDER: SinglePath =
        SinglePath::new("/_matrix/client/unstable/org.matrix.msc4140/delayed_events/{delay_id}");
}

impl OutgoingRequest for LegacyUpdate {
    type Body = JsonBody;
    type EndpointError = ApiError;
    type IncomingResponse = Updated;

    fn try_into_http_request_inner(
        self,
        base_url: &str,
        path_builder_input: <Self::PathBuilder as PathBuilder>::Input<'_>,
    ) -> Result<http::Request<JsonBody>, IntoHttpError> {
        let url = Self::make_endpoint_url(path_builder_input, base_url, &[&self.delay_id], "")?;
        let body = ActionBody {
            action: self.action.as_str(),
        };
        json_request(Self::METHOD, &url, &body)
    }
}

pub(super) struct JsonBody(Vec<u8>);

impl JsonBody {
    pub(super) fn empty() -> Self {
        Self(Vec::new())
    }
}

impl OutgoingBody for JsonBody {
    type Error = std::convert::Infallible;

    fn content_type(&self) -> Option<http::HeaderValue> {
        Some(http::HeaderValue::from_static("application/json"))
    }

    fn try_into_buf<T: Default + bytes::BufMut + AsRef<[u8]>>(self) -> Result<T, Self::Error> {
        Ok(ruma::serde::slice_to_buf(&self.0))
    }
}

pub(super) fn json_request(
    method: http::Method,
    url: &str,
    body: &impl Serialize,
) -> Result<http::Request<JsonBody>, IntoHttpError> {
    Ok(http::Request::builder()
        .method(method)
        .uri(url)
        .body(JsonBody(serde_json::to_vec(body)?))?)
}
