//! The requests of LiveKit transports, which ruma has at the unstable paths
//! only and without the SFU URL of MSC4195, and the JWT services that hand
//! out tokens for OpenID tokens, which aren't Matrix endpoints at all.

use super::requests::{JsonBody, json_request};
use ruma::api::{
    IncomingResponse, Metadata, OutgoingRequest,
    auth_scheme::{AccessToken, AuthScheme, NoAuthentication},
    error::{DeserializationError, Error as ApiError, IntoHttpError},
    path_builder::{PathBuilder, SinglePath},
};
use serde::de::DeserializeOwned;
use serde_json::Value;
use std::marker::PhantomData;

/// One endpoint: where it is, and what it answers with.
pub(super) trait Endpoint: Send + Sync + 'static {
    const METHOD: http::Method;
    const PATH: SinglePath;
    type Authentication: AuthScheme;
    type Answer: DeserializeOwned + Send;
}

/// A request to `E` with `body`, or none for a `GET`.
pub(super) struct Call<E> {
    body: Option<Value>,
    endpoint: PhantomData<fn() -> E>,
}

impl<E> Call<E> {
    pub(super) fn get() -> Self {
        Self {
            body: None,
            endpoint: PhantomData,
        }
    }

    pub(super) fn post(body: Value) -> Self {
        Self {
            body: Some(body),
            endpoint: PhantomData,
        }
    }
}

impl<E> Clone for Call<E> {
    fn clone(&self) -> Self {
        Self {
            body: self.body.clone(),
            endpoint: PhantomData,
        }
    }
}

/// Bodies hold OpenID tokens, so a `Call` never prints its own.
impl<E> std::fmt::Debug for Call<E> {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("Call")
    }
}

/// What an endpoint answered.
pub(super) struct Answer<T>(pub(super) T);

impl<T: DeserializeOwned> IncomingResponse for Answer<T> {
    type EndpointError = ApiError;

    fn try_from_http_response_inner(
        response: http::Response<&[u8]>,
    ) -> Result<Self, DeserializationError> {
        Ok(Self(serde_json::from_slice(response.body())?))
    }
}

impl<E: Endpoint> Metadata for Call<E> {
    const METHOD: http::Method = E::METHOD;
    const RATE_LIMITED: bool = true;
    type Authentication = E::Authentication;
    type PathBuilder = SinglePath;
    const PATH_BUILDER: SinglePath = E::PATH;
}

impl<E: Endpoint> OutgoingRequest for Call<E> {
    type Body = JsonBody;
    type EndpointError = ApiError;
    type IncomingResponse = Answer<E::Answer>;

    fn try_into_http_request_inner(
        self,
        base_url: &str,
        path_builder_input: <Self::PathBuilder as PathBuilder>::Input<'_>,
    ) -> Result<http::Request<JsonBody>, IntoHttpError> {
        let url = Self::make_endpoint_url(path_builder_input, base_url, &[], "")?;
        match &self.body {
            Some(body) => json_request(Self::METHOD, &url, body),
            None => Ok(http::Request::builder()
                .method(Self::METHOD)
                .uri(url)
                .body(JsonBody::empty())?),
        }
    }
}

macro_rules! endpoint {
    ($(#[$doc:meta])* $name:ident, $method:ident, $path:literal, $auth:ty, $answer:ty) => {
        $(#[$doc])*
        pub(super) struct $name;

        impl Endpoint for $name {
            const METHOD: http::Method = http::Method::$method;
            const PATH: SinglePath = SinglePath::new($path);
            type Authentication = $auth;
            type Answer = $answer;
        }
    };
}

#[derive(serde::Deserialize)]
pub(super) struct UnstableTransportList {
    pub(super) rtc_transports: Vec<Value>,
}

#[derive(serde::Deserialize)]
pub(super) struct TransportList {
    pub(super) transports: Vec<Value>,
}

#[derive(serde::Deserialize)]
pub(super) struct Jwt {
    pub(super) jwt: String,
}

#[derive(serde::Deserialize)]
pub(super) struct SfuConfig {
    pub(super) url: String,
    pub(super) jwt: String,
}

#[derive(serde::Deserialize)]
pub(super) struct Nothing {}

endpoint!(
    UnstableTransports,
    GET,
    "/_matrix/client/unstable/org.matrix.msc4143/rtc/transports",
    AccessToken,
    UnstableTransportList
);
endpoint!(
    StableTransports,
    GET,
    "/_matrix/client/v1/rtc/transports",
    AccessToken,
    TransportList
);
endpoint!(
    UnstableGetToken,
    POST,
    "/_matrix/client/unstable/io.element.msc4195/rtc/livekit/get_token",
    AccessToken,
    Jwt
);
endpoint!(
    StableGetToken,
    POST,
    "/_matrix/client/v1/rtc/livekit/get_token",
    AccessToken,
    Jwt
);
endpoint!(
    UnstableDelegate,
    POST,
    "/_matrix/client/unstable/io.element.msc4195/rtc/livekit/delegate_delayed_leave",
    AccessToken,
    Nothing
);
endpoint!(
    StableDelegate,
    POST,
    "/_matrix/client/v1/rtc/livekit/delegate_delayed_leave",
    AccessToken,
    Nothing
);
endpoint!(
    /// The client `.well-known` file, read for the transports in it only.
    WellKnown,
    GET,
    "/.well-known/matrix/client",
    NoAuthentication,
    serde_json::Map<String, Value>
);
endpoint!(
    /// The JWT service's endpoint for publishers, which gives the identity
    /// `<user ID>:<device ID>`.
    SfuGet,
    POST,
    "/sfu/get",
    NoAuthentication,
    SfuConfig
);
endpoint!(
    /// The JWT service's endpoint that gives the identity of MSC4195.
    ServiceGetToken,
    POST,
    "/get_token",
    NoAuthentication,
    SfuConfig
);
