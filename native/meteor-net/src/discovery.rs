//! From what the user entered to a homeserver, and what it offers.

use crate::{
    auth::{oauth, rendezvous::RendezvousSupport},
    error::NetError,
    retry::SendOptions,
    transport::Net,
};
use meteor_dto::{ErrorCode, HubError, HubResult, ProbeLoginTypesResponse, SsoIdentityProvider};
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
}

impl ServerDiscovery {
    /// A server name goes through its `.well-known` file and falls back to
    /// the name itself; anything else has to be a URL. What answers then has
    /// to be a homeserver, and when it isn't, what it said tells why.
    pub async fn run(input: &str) -> HubResult<Self> {
        let homeserver = homeserver_for(input).await?;
        let net = Net::anonymous(homeserver).map_err(|error| error.to_hub(CONTEXT))?;
        if let Err(error) = net.supported_versions().await {
            return Err(no_homeserver_at(input, &error).await);
        }
        Ok(Self { net })
    }
}

async fn homeserver_for(input: &str) -> HubResult<Url> {
    let Some((name, scheme)) = server_name_in(input) else {
        return homeserver_url_in(input).ok_or_else(|| {
            NetError::InvalidServerAddress.hub_with_code(CONTEXT, ErrorCode::InvalidServerAddress)
        });
    };
    let named = Url::parse(&format!("{scheme}://{name}"))
        .map_err(|_| NetError::InvalidServerAddress.to_hub(CONTEXT))?;
    Ok(well_known_homeserver(&named).await.unwrap_or(named))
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
    let flow = crate::AuthFlow::discover(server_name_or_url).await?;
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
    })
}

#[cfg(test)]
#[path = "discovery_tests.rs"]
mod tests;
