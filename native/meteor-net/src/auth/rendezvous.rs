//! The rendezvous session two devices pass the payloads of a QR code login
//! through: one small value on the homeserver that either side replaces.
//!
//! Servers offer it in two generations. The one of the 2024 MSC4108 addresses
//! a session by a URL and orders writes with `ETag`; the one of MSC4388 by an
//! id, with a sequence token in the body. Both are told apart here and look
//! the same from outside. Nothing in here is secret or trusted: what is sent
//! is sealed by the caller.

use crate::{error::NetError, retry::Retry, transport::Net};
use http::{HeaderMap, StatusCode, header};
use reqwest::RequestBuilder;
use ruma::{TransactionId, api::FeatureFlag};
use serde::Deserialize;
use serde_json::json;
use std::time::{Duration, SystemTime};
use tokio::time::Instant;
use url::Url;

const ETAG_PATH: [&str; 5] = [
    "_matrix",
    "client",
    "unstable",
    "org.matrix.msc4108",
    "rendezvous",
];
const SEQUENCED_PATH: [&str; 5] = [
    "_matrix",
    "client",
    "unstable",
    "io.element.msc4388",
    "rendezvous",
];
const TEXT: &str = "text/plain";

/// The protocol has no way of waiting for the other side, so a waiting device
/// asks again. A second is what the reference clients use.
const POLL_INTERVAL: Duration = Duration::from_secs(1);

#[cfg(any(test, feature = "testing"))]
static TEST_POLL_INTERVAL: std::sync::OnceLock<Duration> = std::sync::OnceLock::new();

/// Makes every session of this process ask for news this often, for the
/// tests of flows that open their sessions themselves.
#[cfg(any(test, feature = "testing"))]
pub fn poll_every_in_tests(interval: Duration) {
    let _ = TEST_POLL_INTERVAL.set(interval);
}

fn poll_interval() -> Duration {
    #[cfg(any(test, feature = "testing"))]
    if let Some(interval) = TEST_POLL_INTERVAL.get() {
        return *interval;
    }
    POLL_INTERVAL
}

/// Which generation of the rendezvous API a session is of.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RendezvousKind {
    /// The 2024 MSC4108: a session URL, and `ETag` to order writes.
    Etag,
    /// MSC4388: a session id, and sequence tokens.
    Sequenced,
}

/// What a homeserver lets this client create.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct RendezvousSupport {
    pub etag: bool,
    pub sequenced: bool,
    /// Whether the server keeps sessions at all, be it only ones that
    /// someone else creates. Without any, no device has a code to show.
    pub kept: bool,
}

impl RendezvousSupport {
    pub fn any(self) -> bool {
        self.etag || self.sequenced
    }

    /// Asks the server, as whoever `net` is: a server may keep creating
    /// sessions to its signed-in users. The two kinds are asked for apart,
    /// and what the server said of one stands when the other question
    /// failed. An error means the server could not say; one that says it has
    /// neither kind is no error.
    pub async fn of(net: &Net) -> Result<Self, NetError> {
        let etag = net
            .supported_versions()
            .await?
            .features
            .contains(&FeatureFlag::Msc4108);
        let sequenced = match Self::sequenced_of(net).await {
            Ok(sequenced) => sequenced,
            Err(_) if etag => None,
            Err(error) => return Err(error),
        };
        Ok(Self {
            etag,
            sequenced: sequenced == Some(true),
            kept: etag || sequenced.is_some(),
        })
    }

    /// Whether this client may create MSC4388 sessions, or `None` where the
    /// server says it has no such sessions.
    async fn sequenced_of(net: &Net) -> Result<Option<bool>, NetError> {
        let asked = net
            .send_streamed(Retry::Once, |http, token| {
                authorized(http.get(sequenced_url(net, &[])), token)
            })
            .await;
        #[derive(Deserialize)]
        struct Discovered {
            create_available: bool,
        }
        match asked {
            Ok(response) => match answer_of::<Discovered>(response).await {
                Ok(discovered) => Ok(Some(discovered.create_available)),
                Err(RendezvousError::Net(error)) => Err(error),
                Err(_) => Ok(None),
            },
            Err(NetError::Api(error)) if error.is_endpoint_not_implemented() => Ok(None),
            Err(error) => Err(error),
        }
    }
}

/// Why a session can't go on.
#[derive(Clone, Debug, thiserror::Error)]
pub enum RendezvousError {
    /// The session's time is up, or it is gone and the server never said
    /// how long it lasts.
    #[error("the rendezvous session expired")]
    Expired,
    /// The session is gone before its time was up, which is how the other
    /// side ends one.
    #[error("the rendezvous session was ended")]
    Ended,
    /// Someone wrote to the session in between.
    #[error("the rendezvous session was written to by someone else")]
    ConcurrentWrite,
    /// The server answered with something the API does not answer with.
    #[error("the rendezvous server's answer could not be read: {0}")]
    Unreadable(String),
    #[error(transparent)]
    Net(#[from] NetError),
}

#[derive(Debug)]
enum Place {
    Etag { url: Url },
    Sequenced { id: String },
}

/// One side of a session.
#[derive(Debug)]
pub struct Rendezvous {
    net: Net,
    place: Place,
    /// The `ETag` or sequence token of the payload this side saw last.
    position: String,
    /// When the server said the session ends.
    expires: Option<Instant>,
    poll_interval: Duration,
}

#[derive(Deserialize)]
struct Created {
    id: String,
    sequence_token: String,
    expires_in_ms: u64,
}

#[derive(Deserialize)]
struct Payload {
    data: String,
    sequence_token: String,
    expires_in_ms: u64,
}

#[derive(Deserialize)]
struct Sent {
    sequence_token: String,
}

impl Rendezvous {
    /// Opens an empty session on the homeserver of `net`.
    pub async fn create(net: &Net, kind: RendezvousKind) -> Result<Self, RendezvousError> {
        match kind {
            RendezvousKind::Etag => Self::create_etag(net).await,
            RendezvousKind::Sequenced => Self::create_sequenced(net).await,
        }
    }

    async fn create_etag(net: &Net) -> Result<Self, RendezvousError> {
        #[derive(Deserialize)]
        struct CreatedAt {
            url: Url,
        }
        let response = net
            .send_streamed(Retry::WhileWanted, |http, _| {
                http.post(url_at(net, &ETAG_PATH, &[]))
                    .header(header::CONTENT_TYPE, TEXT)
                    // Synapse refuses the request without the header, which
                    // is otherwise left out along with the body.
                    .header(header::CONTENT_LENGTH, 0)
            })
            .await?;
        let position = etag_of(response.headers())?;
        let expires = expiry_of(response.headers());
        let CreatedAt { url } = answer_of(response).await?;
        Ok(Self {
            net: net.clone(),
            place: Place::Etag { url },
            position,
            expires,
            poll_interval: poll_interval(),
        })
    }

    async fn create_sequenced(net: &Net) -> Result<Self, RendezvousError> {
        let response = net
            .send_streamed(Retry::WhileWanted, |http, token| {
                with_json(
                    authorized(http.post(sequenced_url(net, &[])), token),
                    &json!({ "data": "" }),
                )
            })
            .await?;
        let created: Created = answer_of(response).await?;
        Ok(Self {
            net: net.clone(),
            place: Place::Sequenced { id: created.id },
            position: created.sequence_token,
            expires: Some(Instant::now() + Duration::from_millis(created.expires_in_ms)),
            poll_interval: poll_interval(),
        })
    }

    /// Joins the 2024 session at `url`, and returns what it holds.
    pub async fn join_etag(net: &Net, url: Url) -> Result<(Self, String), RendezvousError> {
        let mut session = Self {
            net: net.clone(),
            place: Place::Etag { url },
            position: String::new(),
            expires: None,
            poll_interval: poll_interval(),
        };
        let held = within(None, session.fetch()).await?.unwrap_or_default();
        Ok((session, held))
    }

    /// Joins the MSC4388 session `id` on the homeserver of `net`, and returns
    /// what it holds.
    pub async fn join_sequenced(net: &Net, id: &str) -> Result<(Self, String), RendezvousError> {
        let mut session = Self {
            net: net.clone(),
            place: Place::Sequenced { id: id.to_owned() },
            position: String::new(),
            expires: None,
            poll_interval: poll_interval(),
        };
        let held = within(None, session.fetch()).await?.unwrap_or_default();
        Ok((session, held))
    }

    /// Asks for news this often, where a test can't wait as long as a
    /// server wants to be left alone.
    #[cfg(any(test, feature = "testing"))]
    pub fn polling_every(mut self, interval: Duration) -> Self {
        self.poll_interval = interval;
        self
    }

    pub fn kind(&self) -> RendezvousKind {
        match self.place {
            Place::Etag { .. } => RendezvousKind::Etag,
            Place::Sequenced { .. } => RendezvousKind::Sequenced,
        }
    }

    /// The URL of a 2024 session, which goes into its QR code.
    pub fn url(&self) -> Option<&Url> {
        match &self.place {
            Place::Etag { url } => Some(url),
            Place::Sequenced { .. } => None,
        }
    }

    /// The id of an MSC4388 session, which goes into its QR code.
    pub fn id(&self) -> Option<&str> {
        match &self.place {
            Place::Etag { .. } => None,
            Place::Sequenced { id } => Some(id),
        }
    }

    /// The token of the payload this side saw last: the one its next payload
    /// replaces, and the one the next payload it receives replaced.
    pub fn position(&self) -> &str {
        &self.position
    }

    /// Replaces the payload this side saw last with `data`.
    pub async fn send(&mut self, data: String) -> Result<(), RendezvousError> {
        let net = self.net.clone();
        let position = self.position.clone();
        let sending = async {
            match &self.place {
                Place::Etag { url } => {
                    let response = net
                        .send_streamed(Retry::WhileWanted, |http, _| {
                            http.put(url.clone())
                                .header(header::CONTENT_TYPE, TEXT)
                                .header(header::IF_MATCH, &position)
                                .body(data.clone())
                        })
                        .await
                        .map_err(|error| write_failure(error, StatusCode::PRECONDITION_FAILED))?;
                    etag_of(response.headers())
                }
                Place::Sequenced { id } => {
                    // One id for every attempt, so that the server takes a
                    // payload that arrived twice once.
                    let transaction = TransactionId::new();
                    let url = sequenced_url(&net, &[id, transaction.as_str()]);
                    let body = json!({ "sequence_token": position, "data": data });
                    let response = net
                        .send_streamed(Retry::WhileWanted, |http, token| {
                            with_json(authorized(http.put(url.clone()), token), &body)
                        })
                        .await
                        .map_err(|error| write_failure(error, StatusCode::CONFLICT))?;
                    let sent: Sent = answer_of(response).await?;
                    Ok(sent.sequence_token)
                }
            }
        };
        self.position = within(self.expires, sending).await?;
        Ok(())
    }

    /// Waits for a payload that replaced the one this side saw last.
    pub async fn receive(&mut self) -> Result<String, RendezvousError> {
        let expires = self.expires;
        let poll_interval = self.poll_interval;
        let receiving = async {
            loop {
                if let Some(data) = self.fetch().await? {
                    return Ok(data);
                }
                tokio::time::sleep(poll_interval).await;
            }
        };
        within(expires, receiving).await
    }

    /// What the session holds, unless it is what this side saw last.
    async fn fetch(&mut self) -> Result<Option<String>, RendezvousError> {
        let net = &self.net;
        match &self.place {
            Place::Etag { url } => {
                let position = &self.position;
                let response = net
                    .send_streamed_where(
                        Retry::WhileWanted,
                        |status| status.is_success() || *status == StatusCode::NOT_MODIFIED,
                        |http, _| {
                            let request = http.get(url.clone());
                            if position.is_empty() {
                                request
                            } else {
                                request.header(header::IF_NONE_MATCH, position)
                            }
                        },
                    )
                    .await
                    .map_err(read_failure)?;
                if response.status() == StatusCode::NOT_MODIFIED {
                    return Ok(None);
                }
                let position = etag_of(response.headers())?;
                if let Some(expires) = expiry_of(response.headers()) {
                    self.expires = Some(expires);
                }
                let data = response.text().await.map_err(NetError::from)?;
                self.position = position;
                Ok(Some(data))
            }
            Place::Sequenced { id } => {
                let url = sequenced_url(net, &[id]);
                let response = net
                    .send_streamed(Retry::WhileWanted, |http, token| {
                        authorized(http.get(url.clone()), token)
                    })
                    .await
                    .map_err(read_failure)?;
                let payload: Payload = answer_of(response).await?;
                self.expires = Some(Instant::now() + Duration::from_millis(payload.expires_in_ms));
                if payload.sequence_token == self.position {
                    return Ok(None);
                }
                self.position = payload.sequence_token;
                Ok(Some(payload.data))
            }
        }
    }

    /// Ends the session for both sides. The other side finds out with its
    /// next request, and a session nobody ends runs out by itself, so a
    /// failure here is nothing to act on.
    pub async fn close(self) {
        let net = &self.net;
        let closed = match &self.place {
            Place::Etag { url } => {
                net.send_streamed(Retry::Once, |http, _| http.delete(url.clone()))
                    .await
            }
            Place::Sequenced { id } => {
                let url = sequenced_url(net, &[id]);
                net.send_streamed(Retry::Once, |http, token| {
                    authorized(http.delete(url.clone()), token)
                })
                .await
            }
        };
        if let Err(error) = closed
            && error.status() != Some(StatusCode::NOT_FOUND)
        {
            eprintln!("meteor: closing a rendezvous session failed: {error}");
        }
    }
}

/// `work`, for as long as the session lasts.
async fn within<T>(
    expires: Option<Instant>,
    work: impl Future<Output = Result<T, RendezvousError>>,
) -> Result<T, RendezvousError> {
    match expires {
        Some(expires) => tokio::time::timeout_at(expires, work)
            .await
            .unwrap_or(Err(RendezvousError::Expired)),
        None => work.await.map_err(|error| match error {
            RendezvousError::Ended => RendezvousError::Expired,
            error => error,
        }),
    }
}

fn read_failure(error: NetError) -> RendezvousError {
    if error.status() == Some(StatusCode::NOT_FOUND) {
        RendezvousError::Ended
    } else {
        RendezvousError::Net(error)
    }
}

fn write_failure(error: NetError, conflict: StatusCode) -> RendezvousError {
    if error.status() == Some(conflict) {
        RendezvousError::ConcurrentWrite
    } else {
        read_failure(error)
    }
}

async fn answer_of<T: serde::de::DeserializeOwned>(
    response: reqwest::Response,
) -> Result<T, RendezvousError> {
    let body = response.bytes().await.map_err(NetError::from)?;
    serde_json::from_slice(&body).map_err(|error| RendezvousError::Unreadable(error.to_string()))
}

fn with_json(request: RequestBuilder, body: &serde_json::Value) -> RequestBuilder {
    request
        .header(header::CONTENT_TYPE, "application/json")
        .body(body.to_string())
}

fn authorized(request: RequestBuilder, token: Option<&str>) -> RequestBuilder {
    match token {
        Some(token) => request.bearer_auth(token),
        None => request,
    }
}

fn sequenced_url(net: &Net, further: &[&str]) -> Url {
    url_at(net, &SEQUENCED_PATH, further)
}

fn url_at(net: &Net, path: &[&str], further: &[&str]) -> Url {
    let mut url = net.homeserver().clone();
    if let Ok(mut segments) = url.path_segments_mut() {
        segments.pop_if_empty().extend(path).extend(further);
    }
    url
}

fn etag_of(headers: &HeaderMap) -> Result<String, RendezvousError> {
    headers
        .get(header::ETAG)
        .and_then(|etag| etag.to_str().ok())
        .map(str::to_owned)
        .ok_or_else(|| RendezvousError::Unreadable("no ETag".to_owned()))
}

/// The time left until `Expires`, by the server's own clock.
fn expiry_of(headers: &HeaderMap) -> Option<Instant> {
    let time_in = |name| {
        let value: &http::HeaderValue = headers.get(name)?;
        httpdate::parse_http_date(value.to_str().ok()?).ok()
    };
    let expires: SystemTime = time_in(header::EXPIRES)?;
    let now = time_in(header::DATE)?;
    Some(Instant::now() + expires.duration_since(now).unwrap_or_default())
}

#[cfg(test)]
#[path = "rendezvous_tests.rs"]
mod tests;
