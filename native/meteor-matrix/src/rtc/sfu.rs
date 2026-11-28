//! Getting into a LiveKit SFU: finding the one to publish on, the token for
//! it, and handing the delayed leave of the call member to whoever watches
//! the SFU, which sends the leave once the member drops off it.
//!
//! Homeservers have the endpoints of MSC4195 at unstable paths so far, and
//! Synapse answers the stable ones with 404 even where it lists transports
//! at the stable path, so unstable goes first, as for delayed events, and
//! whichever answered is used from then on. A homeserver without them may
//! still name a JWT service in `.well-known`, the way Element Call finds it.

use super::delayed::is_unrecognized;
use super::livekit::LiveKitClaims;
use super::livekit_requests::{
    Call, ServiceGetToken, SfuConfig, SfuGet, StableDelegate, StableGetToken, StableTransports,
    UnstableDelegate, UnstableGetToken, UnstableTransports, WellKnown,
};
use super::transports::{LiveKitAccess, LiveKitTransport, in_well_known, preferred, secure_sfu};
use futures_util::{FutureExt, future::BoxFuture};
use meteor_net::{Net, NetError, SendOptions};
use ruma::{
    RoomId, ServerName, api::client::account::request_openid_token, api::error::ErrorKind,
    serde::JsonObject,
};
use serde_json::{Value, json};
use std::{
    sync::{Mutex, PoisonError},
    time::Duration,
};
use url::Url;

/// What a token is for. Only a JWT service tells them apart, by the identity
/// it gives: the one of `/sfu/get` is the one that clients from before
/// MSC4195 match a publisher against, and nobody matches a subscriber.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SfuRole {
    Publisher,
    Subscriber,
}

/// A token for the SFU of `transport`.
#[derive(Clone, Debug)]
pub struct TokenRequest<'a> {
    pub transport: &'a LiveKitTransport,
    pub room_id: &'a RoomId,
    pub slot_id: &'a str,
    /// The `member.id` of the own membership.
    pub member_id: &'a str,
    /// The homeserver of an SFU that isn't of the own homeserver: the
    /// `server_name` of the published transport, or else the server of the
    /// member that published it.
    pub server_name: Option<&'a ServerName>,
    pub role: SfuRole,
}

/// The delayed leave of the own membership, to hand over.
#[derive(Clone, Debug)]
pub struct DelayedLeave<'a> {
    /// The transport published on.
    pub transport: &'a LiveKitTransport,
    pub room_id: &'a RoomId,
    pub slot_id: &'a str,
    pub member_id: &'a str,
    pub delay_id: &'a str,
    /// The delay the leave was scheduled with.
    pub delay: Duration,
}

/// What connects to the SFU.
#[derive(Clone, Debug)]
pub struct LiveKitToken {
    /// The SFU's WebSocket URL, as it was checked.
    pub url: String,
    pub jwt: String,
    /// The identity and LiveKit room the token is for.
    pub claims: LiveKitClaims,
}

#[derive(Debug, thiserror::Error)]
pub enum LiveKitError {
    /// The homeserver or JWT service knows none of the endpoints.
    #[error("the server does not offer this for LiveKit")]
    Unsupported,
    /// The token isn't a LiveKit JWT.
    #[error("the LiveKit token could not be read")]
    UnreadableToken,
    /// The JWT service would get the user's OpenID token over plain HTTP.
    #[error("the LiveKit service is not reached over HTTPS")]
    InsecureService,
    /// The SFU is not reached over TLS, or its address is not clear.
    #[error("the SFU is not reached over a secure WebSocket")]
    InsecureSfu,
    #[error(transparent)]
    Net(#[from] NetError),
}

/// The stages of the endpoints, in the order they are tried.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Stage {
    Unstable,
    Stable,
}

const STAGES: [Stage; 2] = [Stage::Unstable, Stage::Stable];

/// The LiveKit side of an account's calls.
pub struct LiveKit {
    net: Net,
    /// Where the user's server name has its `.well-known`.
    server_url: Option<Url>,
    transports_at: Mutex<Option<Stage>>,
    tokens_at: Mutex<Option<Stage>>,
    delegations_at: Mutex<Option<Stage>>,
}

impl LiveKit {
    pub(crate) fn new(net: Net) -> Self {
        let server_url = server_name_url(&net);
        Self::with_server_url(net, server_url)
    }

    pub(super) fn with_server_url(net: Net, server_url: Option<Url>) -> Self {
        Self {
            net,
            server_url,
            transports_at: Mutex::new(None),
            tokens_at: Mutex::new(None),
            delegations_at: Mutex::new(None),
        }
    }

    /// The transport to publish on: the homeserver's own, or else the one its
    /// `.well-known` names. `None` if there is neither.
    pub async fn discover(&self) -> Result<Option<LiveKitTransport>, NetError> {
        let listed = self
            .first_answering(&self.transports_at, |stage| {
                async move {
                    Ok(match stage {
                        Stage::Unstable => {
                            let answer = self.net.send(Call::<UnstableTransports>::get()).await?;
                            answer.0.rtc_transports
                        }
                        Stage::Stable => {
                            let answer = self.net.send(Call::<StableTransports>::get()).await?;
                            answer.0.transports
                        }
                    })
                }
                .boxed()
            })
            .await?;
        if let Some(transport) = listed.and_then(preferred) {
            return Ok(Some(transport));
        }
        self.in_well_known().await
    }

    /// The transport the `.well-known` file of the server name names, or else
    /// the one of the homeserver, where some put it. A file that could not be
    /// read says nothing of whether it names one.
    async fn in_well_known(&self) -> Result<Option<LiveKitTransport>, NetError> {
        let homeserver = self.net.homeserver();
        if let Some(server_url) = &self.server_url
            && server_url != homeserver
            && let Some(transport) = well_known_at(server_url).await?.and_then(in_well_known)
        {
            return Ok(Some(transport));
        }
        Ok(well_known_at(homeserver).await?.and_then(in_well_known))
    }

    /// A token for the SFU of `request.transport`.
    pub async fn token(&self, request: TokenRequest<'_>) -> Result<LiveKitToken, LiveKitError> {
        let (url, jwt) = match &request.transport.access {
            LiveKitAccess::Homeserver { url } => {
                let mut body = json!({
                    "url": url,
                    "room_id": request.room_id,
                    "slot_id": request.slot_id,
                    "member_id": request.member_id,
                });
                if let Some(server_name) = request.server_name {
                    body["server_name"] = json!(server_name);
                }
                let jwt = self
                    .first_answering(&self.tokens_at, |stage| {
                        let call = body.clone();
                        async move {
                            let options = SendOptions::waiting_out_rate_limits();
                            let answer = match stage {
                                Stage::Unstable => {
                                    self.net
                                        .send_with(Call::<UnstableGetToken>::post(call), options)
                                        .await
                                }
                                Stage::Stable => {
                                    self.net
                                        .send_with(Call::<StableGetToken>::post(call), options)
                                        .await
                                }
                            }?;
                            Ok(answer.0.jwt)
                        }
                        .boxed()
                    })
                    .await?
                    .ok_or(LiveKitError::Unsupported)?;
                (url.clone(), jwt)
            }
            LiveKitAccess::JwtService { service_url } => {
                let config = self.token_of_service(service_url, &request, None).await?;
                (config.url, config.jwt)
            }
        };
        // The JWT service names the SFU only now, past the checks of discovery.
        let url = secure_sfu(&url).ok_or(LiveKitError::InsecureSfu)?.into();
        let claims = LiveKitClaims::of(&jwt).ok_or(LiveKitError::UnreadableToken)?;
        Ok(LiveKitToken { url, jwt, claims })
    }

    /// Hands the delayed leave over to whoever hands out the tokens of the
    /// SFU, which keeps the leave from being sent for as long as the member
    /// is connected to it. [`LiveKitError::Unsupported`] leaves restarting it
    /// to the client.
    pub async fn delegate_delayed_leave(
        &self,
        leave: DelayedLeave<'_>,
    ) -> Result<(), LiveKitError> {
        match &leave.transport.access {
            LiveKitAccess::Homeserver { url } => {
                let body = json!({
                    "url": url,
                    "room_id": leave.room_id,
                    "slot_id": leave.slot_id,
                    "member_id": leave.member_id,
                    "delay_id": leave.delay_id,
                });
                self.first_answering(&self.delegations_at, |stage| {
                    let call = body.clone();
                    async move {
                        let options = SendOptions::waiting_out_rate_limits();
                        match stage {
                            Stage::Unstable => {
                                self.net
                                    .send_with(Call::<UnstableDelegate>::post(call), options)
                                    .await?;
                            }
                            Stage::Stable => {
                                self.net
                                    .send_with(Call::<StableDelegate>::post(call), options)
                                    .await?;
                            }
                        }
                        Ok(())
                    }
                    .boxed()
                })
                .await?
                .ok_or(LiveKitError::Unsupported)
            }
            // Element Call hands it over this way too: a JWT service takes it
            // along with a request for a token, whose token is of no use then.
            LiveKitAccess::JwtService { service_url } => {
                let request = TokenRequest {
                    transport: leave.transport,
                    room_id: leave.room_id,
                    slot_id: leave.slot_id,
                    member_id: leave.member_id,
                    server_name: None,
                    role: SfuRole::Publisher,
                };
                let delay = json!({
                    "delay_id": leave.delay_id,
                    "delay_timeout": u64::try_from(leave.delay.as_millis()).unwrap_or(u64::MAX),
                    "delay_cs_api_url": self.net.homeserver().as_str().trim_end_matches('/'),
                });
                self.token_of_service(service_url, &request, Some(delay))
                    .await
                    .map(drop)
            }
        }
    }

    /// The SFU and a token for it from the JWT service at `service_url`, for
    /// an OpenID token of the user, which goes nowhere it could be read on
    /// the way.
    async fn token_of_service(
        &self,
        service_url: &str,
        request: &TokenRequest<'_>,
        delay: Option<Value>,
    ) -> Result<SfuConfig, LiveKitError> {
        let service_url = Url::parse(service_url).map_err(|_| NetError::InvalidServerAddress)?;
        if !Net::is_secure_address(&service_url) {
            return Err(LiveKitError::InsecureService);
        }
        let delegating = delay.is_some();
        self.token_of_secure_service(service_url, request, delay)
            .await
            .map_err(|error| unsupported_if_unknown(error, delegating))
    }

    async fn token_of_secure_service(
        &self,
        service_url: Url,
        request: &TokenRequest<'_>,
        delay: Option<Value>,
    ) -> Result<SfuConfig, NetError> {
        let meta = self.net.meta().ok_or(NetError::NotSignedIn)?;
        let openid = self
            .net
            .send(request_openid_token::v3::Request::new(meta.user_id.clone()))
            .await?;
        let openid_token = json!({
            "access_token": openid.access_token,
            "token_type": openid.token_type,
            "matrix_server_name": openid.matrix_server_name,
            "expires_in": openid.expires_in.as_secs(),
        });
        let mut body = match request.role {
            SfuRole::Publisher => json!({
                "room": request.room_id,
                "openid_token": openid_token,
                "device_id": meta.device_id,
            }),
            SfuRole::Subscriber => json!({
                "room_id": request.room_id,
                "slot_id": request.slot_id,
                "openid_token": openid_token,
                "member": {
                    "id": request.member_id,
                    "claimed_user_id": meta.user_id,
                    "claimed_device_id": meta.device_id,
                },
            }),
        };
        if let (Some(Value::Object(delay)), Value::Object(body)) = (delay, &mut body) {
            body.extend(delay);
        }
        // Requests with a body follow no redirect but to HTTPS on the same host.
        let service = Net::anonymous_confined(service_url)?;
        let options = SendOptions::waiting_out_rate_limits();
        let answer = match request.role {
            SfuRole::Publisher => service.send_with(Call::<SfuGet>::post(body), options).await,
            SfuRole::Subscriber => {
                service
                    .send_with(Call::<ServiceGetToken>::post(body), options)
                    .await
            }
        }?;
        Ok(answer.0)
    }

    /// Runs `attempt` at the stage `answered_at` remembers, or else at each
    /// stage until the server knows one, which is remembered then. A stage
    /// the server no longer knows, as after an upgrade or a downgrade, is
    /// forgotten and the others are asked. `None` if it knows none.
    async fn first_answering<'a, T>(
        &self,
        answered_at: &Mutex<Option<Stage>>,
        attempt: impl Fn(Stage) -> BoxFuture<'a, Result<T, NetError>>,
    ) -> Result<Option<T>, NetError> {
        let known = *answered_at.lock().unwrap_or_else(PoisonError::into_inner);
        let stages = known
            .into_iter()
            .chain(STAGES.into_iter().filter(|stage| Some(*stage) != known));
        for stage in stages {
            match attempt(stage).await {
                Err(error) if is_unrecognized(&error) => {
                    let mut remembered = answered_at.lock().unwrap_or_else(PoisonError::into_inner);
                    if *remembered == Some(stage) {
                        *remembered = None;
                    }
                }
                answer => {
                    if answer.is_ok() {
                        *answered_at.lock().unwrap_or_else(PoisonError::into_inner) = Some(stage);
                    }
                    return answer.map(Some);
                }
            }
        }
        Ok(None)
    }
}

#[cfg(not(test))]
fn server_name_url(net: &Net) -> Option<Url> {
    let meta = net.meta()?;
    let scheme = net.homeserver().scheme();
    Url::parse(&format!("{scheme}://{}", meta.user_id.server_name())).ok()
}

/// Tests serve the `.well-known` of the server name from the test
/// homeserver, below `/name`, rather than from whatever answers on the
/// machine's port 80.
#[cfg(test)]
fn server_name_url(net: &Net) -> Option<Url> {
    net.meta()?;
    let homeserver = net.homeserver().as_str().trim_end_matches('/');
    Url::parse(&format!("{homeserver}/name")).ok()
}

/// The `.well-known` file at `server`, `None` if there is none. It names the
/// JWT service the OpenID token goes to, so it is read only where nobody on
/// the way can change it.
async fn well_known_at(server: &Url) -> Result<Option<JsonObject>, NetError> {
    if !Net::is_secure_address(server) {
        return Ok(None);
    }
    let net = Net::anonymous_confined(server.clone())?;
    match net.send(Call::<WellKnown>::get()).await {
        Ok(answer) => Ok(Some(answer.0)),
        Err(error) if is_not_there(&error) => Ok(None),
        Err(error) => Err(error),
    }
}

/// The server has no such file, or has it only on another host, where it is
/// not read from: either stays so, unlike an error or a busy server.
fn is_not_there(error: &NetError) -> bool {
    error
        .status()
        .is_some_and(|status| status == http::StatusCode::NOT_FOUND || status.is_redirection())
}

/// A JWT service from before an endpoint answers 404 for it, and one from
/// before delegation calls the fields of the delayed leave bad JSON.
fn unsupported_if_unknown(error: NetError, delegating: bool) -> LiveKitError {
    if is_unrecognized(&error) || (delegating && error.api_kind() == Some(&ErrorKind::BadJson)) {
        return LiveKitError::Unsupported;
    }
    LiveKitError::Net(error)
}

#[cfg(test)]
#[path = "sfu_tests.rs"]
mod tests;
