//! LiveKit transports as homeservers offer them and members publish them.
//!
//! There are two ways in. Homeservers with MSC4195 hand out tokens for an SFU
//! URL themselves, and list it at `/rtc/transports`. Before that, a JWT
//! service next to the SFU took OpenID tokens, and `.well-known` named the
//! service as an `rtc_foci` entry with `livekit_service_url`.

use meteor_net::Net;
use ruma::{OwnedServerName, serde::JsonObject};
use serde_json::Value;
use url::Url;

/// The transport type of MSC4195.
const STABLE_TYPE: &str = "m.livekit";
/// The transport type the reference implementations send and read. Clients
/// from before the stable one know only this, so it is the one to publish.
const REFERENCE_TYPE: &str = "livekit";

/// The `.well-known` fields with the transports, unstable first as servers
/// write them so far.
pub(super) const WELL_KNOWN_FIELDS: [&str; 2] = ["org.matrix.msc4143.rtc_foci", "m.rtc_foci"];

/// How tokens for an SFU are had.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LiveKitAccess {
    /// From the homeserver, for the SFU at `url` (MSC4195).
    Homeserver { url: String },
    /// From the JWT service at `service_url`, for an OpenID token. The service
    /// says where the SFU is.
    JwtService { service_url: String },
}

/// A LiveKit SFU and the way into it.
#[derive(Clone, Debug, PartialEq)]
pub struct LiveKitTransport {
    pub access: LiveKitAccess,
    /// The homeserver that hands out tokens for an SFU that isn't of the
    /// sender's homeserver, as a member publishes it.
    pub server_name: Option<OwnedServerName>,
    /// The transport as the server or member gave it, for a member event to
    /// publish as it is.
    pub json: JsonObject,
}

impl LiveKitTransport {
    /// `None` for a transport of another type, or one without a way in, or
    /// with an SFU that isn't [secure](secure_sfu).
    pub fn from_json(json: JsonObject) -> Option<Self> {
        let kind = json.get("type").and_then(Value::as_str)?;
        if kind != STABLE_TYPE && kind != REFERENCE_TYPE {
            return None;
        }
        let field = |name: &str| json.get(name).and_then(Value::as_str).map(str::to_owned);
        // A transport with both is from a member whose clients match identities
        // the way of the JWT service, which only the JWT service gives out.
        let access = match (field("livekit_service_url"), field("url")) {
            (Some(service_url), _) => LiveKitAccess::JwtService { service_url },
            (None, Some(url)) if secure_sfu(&url).is_some() => LiveKitAccess::Homeserver { url },
            (None, _) => return None,
        };
        let server_name = field("server_name").and_then(|name| name.try_into().ok());
        Some(Self {
            access,
            server_name,
            json,
        })
    }

    fn is_reference_type(&self) -> bool {
        self.json.get("type").and_then(Value::as_str) == Some(REFERENCE_TYPE)
    }
}

/// The LiveKit transport to publish on out of `transports`, which may be of
/// any type.
pub(super) fn preferred(transports: Vec<Value>) -> Option<LiveKitTransport> {
    let livekit: Vec<_> = transports
        .into_iter()
        .filter_map(|transport| match transport {
            Value::Object(json) => LiveKitTransport::from_json(json),
            _ => None,
        })
        .collect();
    let reference = livekit.iter().position(LiveKitTransport::is_reference_type);
    let mut livekit = livekit.into_iter();
    match reference {
        Some(index) => livekit.nth(index),
        None => livekit.next(),
    }
}

/// The LiveKit transport of a `.well-known` file.
pub(super) fn in_well_known(mut well_known: JsonObject) -> Option<LiveKitTransport> {
    WELL_KNOWN_FIELDS
        .iter()
        .find_map(|field| match well_known.remove(*field) {
            Some(Value::Array(transports)) => preferred(transports),
            _ => None,
        })
}

/// The SFU at `url` as it is connected to, if the media and the token sent
/// to it stay between the two ends: a WebSocket over TLS, or a plain one that
/// never leaves the machine, as [`Net::is_secure_address`] has it for HTTP.
///
/// The URL checked is the one connected to, as it is parsed here, since the
/// Dart side parses the server's text by other rules: a backslash ends the
/// host here but not there, and only here are tabs and line breaks dropped.
/// Text that the two could read as different hosts, or with credentials, is
/// no SFU at all.
pub(super) fn secure_sfu(url: &str) -> Option<Url> {
    if url.contains(|c: char| c == '\\' || c.is_whitespace() || c.is_control()) {
        return None;
    }
    let url = Url::parse(url).ok()?;
    if !url.username().is_empty() || url.password().is_some() {
        return None;
    }
    let as_http = match url.scheme() {
        "wss" => "https",
        "ws" => "http",
        _ => return None,
    };
    let mut http = url.clone();
    (http.set_scheme(as_http).is_ok() && Net::is_secure_address(&http)).then_some(url)
}

#[cfg(test)]
#[path = "transports_tests.rs"]
mod tests;
