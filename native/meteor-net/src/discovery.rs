//! From what the user entered to a homeserver, and what it offers.

use crate::{
    auth::{oauth, rendezvous::RendezvousSupport},
    error::NetError,
    retry::SendOptions,
    transport::{Net, is_downgrade},
};
use meteor_dto::{
    ErrorCode, HubError, HubResult, InsecureHomeserver, ProbeLoginTypesResponse,
    SsoIdentityProvider,
};
use ruma::{
    ServerName,
    api::client::{
        discovery::discover_homeserver,
        session::get_login_types::{self, v3::LoginType},
    },
};
use url::Url;

const CONTEXT: &str = "Failed to discover server";

/// The homeserver found at what the user entered.
#[derive(Clone, Debug)]
pub struct ServerDiscovery {
    pub net: Net,
    /// The server name was looked up over HTTPS, and its `.well-known` file
    /// named a homeserver without it.
    pub downgraded: bool,
}

impl ServerDiscovery {
    /// [`Found::at`] what the user entered, which has to be a homeserver.
    pub async fn run(input: &str) -> HubResult<Self> {
        Self::checked(input, Found::at(input).await?).await
    }

    /// What answers at `found` has to be a homeserver, and when it isn't,
    /// what it said tells why.
    pub(crate) async fn checked(input: &str, found: Found) -> HubResult<Self> {
        let net = Net::anonymous(found.homeserver).map_err(|error| error.to_hub(CONTEXT))?;
        if let Err(error) = net.supported_versions().await {
            return Err(no_homeserver_at(input, &error).await);
        }
        Ok(Self {
            net,
            downgraded: found.downgraded,
        })
    }

    /// Why the user is to be asked before anything secret goes to the
    /// homeserver: plain HTTP is fine only where it never leaves the machine,
    /// and an HTTPS lookup never hands over to it unasked, not even there.
    pub fn insecure(&self) -> Option<InsecureHomeserver> {
        insecure(self.downgraded, self.net.homeserver())
    }
}

fn insecure(downgraded: bool, homeserver: &Url) -> Option<InsecureHomeserver> {
    if downgraded {
        Some(InsecureHomeserver::Downgraded)
    } else if !Net::is_secure_address(homeserver) {
        Some(InsecureHomeserver::Plaintext)
    } else {
        None
    }
}

/// Where a homeserver is said to be, before anything is asked of it.
pub(crate) struct Found {
    pub(crate) homeserver: Url,
    /// See [`ServerDiscovery::downgraded`].
    pub(crate) downgraded: bool,
}

impl Found {
    /// A server name goes through its `.well-known` file and falls back to
    /// the name itself; anything else has to be a URL.
    pub(crate) async fn at(input: &str) -> HubResult<Self> {
        homeserver_for(input).await
    }
}

async fn homeserver_for(input: &str) -> HubResult<Found> {
    let Some((name, scheme)) = server_name_in(input) else {
        let homeserver = homeserver_url_in(input).ok_or_else(|| {
            NetError::InvalidServerAddress.hub_with_code(CONTEXT, ErrorCode::InvalidServerAddress)
        })?;
        return Ok(Found {
            homeserver,
            downgraded: false,
        });
    };
    let named = Url::parse(&format!("{scheme}://{name}"))
        .map_err(|_| NetError::InvalidServerAddress.to_hub(CONTEXT))?;
    let well_known = well_known_homeserver(&named).await;
    Ok(Found::by_name(named, well_known))
}

impl Found {
    fn by_name(named: Url, well_known: Option<Url>) -> Self {
        match well_known {
            Some(homeserver) => Self {
                downgraded: is_downgrade(&named, &homeserver),
                homeserver,
            },
            None => Self {
                homeserver: named,
                downgraded: false,
            },
        }
    }
}

/// Takes `https://` and a trailing slash for the input they usually are:
/// `example.org` is the same server as `https://example.org/`.
fn server_name_in(input: &str) -> Option<(String, &'static str)> {
    let trimmed = input.trim();
    let (scheme, rest) = match trimmed.strip_prefix("http://") {
        Some(rest) => ("http", rest),
        None => ("https", trimmed.strip_prefix("https://").unwrap_or(trimmed)),
    };
    let name = rest.strip_suffix('/').unwrap_or(rest);
    let name = ServerName::parse(name).ok()?;
    Some((name.to_string(), scheme))
}

fn homeserver_url_in(input: &str) -> Option<Url> {
    Url::parse(input.trim())
        .ok()
        .filter(|url| matches!(url.scheme(), "http" | "https") && url.has_host())
}

async fn well_known_homeserver(server: &Url) -> Option<Url> {
    let net = Net::anonymous(server.clone()).ok()?;
    let response = net
        .send_as(
            discover_homeserver::Request::new(),
            SendOptions::default(),
            None,
        )
        .await
        .ok()?;
    Url::parse(&response.homeserver.base_url).ok()
}

/// Connection errors do not tell a name that does not resolve from a server
/// that does not answer, so the name is looked up on its own.
async fn no_homeserver_at(input: &str, error: &NetError) -> HubError {
    let failure = error.to_hub_server_address(CONTEXT);
    if failure.code == ErrorCode::Network && !host_resolves(input).await {
        return HubError::new(ErrorCode::ServerNotFound, failure.message);
    }
    failure
}

async fn host_resolves(input: &str) -> bool {
    let url =
        homeserver_url_in(input).or_else(|| Url::parse(&format!("https://{}", input.trim())).ok());
    let Some(url) = url else {
        return true;
    };
    let (Some(url::Host::Domain(domain)), Some(port)) = (url.host(), url.port_or_known_default())
    else {
        return true;
    };
    tokio::net::lookup_host((domain, port)).await.is_ok()
}

/// How the server at what the user entered can be signed in to.
pub async fn probe_login_types(server_name_or_url: &str) -> HubResult<ProbeLoginTypesResponse> {
    let discovery = ServerDiscovery::run(server_name_or_url).await?;
    let insecure = discovery.insecure();
    let flow = crate::AuthFlow::found(discovery);
    flow.ensure_sliding_sync_supported().await?;
    let net = flow.net();
    let homeserver_url = net.homeserver().to_string();

    let metadata = oauth::server_metadata(net).await;
    let supports_oauth = metadata.is_ok();
    let supports_registration = metadata.as_ref().is_ok_and(oauth::offers_registration);
    let takes_device_codes =
        metadata.is_ok_and(|metadata| metadata.device_authorization_endpoint.is_some());
    let (supports_qr_login, qr_login_can_show) = if takes_device_codes {
        match RendezvousSupport::of(net).await {
            Ok(sessions) => (sessions.kept, sessions.any()),
            // The server could not say, which rules nothing out: the entry
            // stays, and an attempt asks again before it shows a code.
            Err(_) => (true, true),
        }
    } else {
        (false, false)
    };

    let request = get_login_types::v3::Request::new();
    let login_types = match net.send_as(request, SendOptions::default(), None).await {
        Ok(response) => response,
        // Servers that delegate authentication entirely to OAuth 2.0 may
        // not serve the legacy `/login` endpoint at all.
        Err(_) if supports_oauth => {
            return Ok(ProbeLoginTypesResponse {
                homeserver_url,
                supports_password: false,
                supports_sso: true,
                supports_oauth: true,
                sso_oauth_aware_preferred: true,
                sso_identity_providers: vec![],
                supports_qr_login,
                qr_login_can_show,
                supports_registration,
                insecure,
            });
        }
        Err(error) => return Err(error.to_hub("Failed to get login types")),
    };

    let mut supports_password = false;
    let mut supports_sso = supports_oauth;
    let mut sso_oauth_aware_preferred = supports_oauth;
    let mut sso_identity_providers = Vec::new();

    for login_type in &login_types.flows {
        match login_type {
            LoginType::Password(_) => supports_password = true,
            LoginType::Sso(sso) => {
                supports_sso = true;
                if sso.oauth_aware_preferred {
                    sso_oauth_aware_preferred = true;
                }
                for idp in &sso.identity_providers {
                    sso_identity_providers.push(SsoIdentityProvider {
                        id: idp.id.clone(),
                        name: idp.name.clone(),
                        icon: idp.icon.as_ref().map(ToString::to_string),
                    });
                }
            }
            _ => {}
        }
    }

    Ok(ProbeLoginTypesResponse {
        homeserver_url,
        supports_password,
        supports_sso,
        supports_oauth,
        sso_oauth_aware_preferred,
        sso_identity_providers,
        supports_qr_login,
        qr_login_can_show,
        supports_registration,
        insecure,
    })
}

#[cfg(test)]
#[path = "discovery_tests.rs"]
mod tests;
