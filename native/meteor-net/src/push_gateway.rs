//! Finding the Matrix push gateway of a UnifiedPush endpoint's server, as
//! UnifiedPush's Matrix specification has it: the server answers
//! `GET /_matrix/push/v1/notify` with `{"unifiedpush":{"gateway":"matrix"}}`.

use crate::{Net, NetError};
use meteor_dto::{ErrorCode, HubError, HubResult, PushGatewayData};
use reqwest::StatusCode;
use serde::Deserialize;
use url::Url;

const NOTIFY_PATH: &str = "/_matrix/push/v1/notify";

/// A gateway answers with a few bytes; more is no gateway's answer.
const MAX_ANSWER_BYTES: usize = 64 * 1024;

#[derive(Deserialize)]
struct Answer {
    unifiedpush: Gateway,
}

#[derive(Deserialize)]
struct Gateway {
    gateway: String,
}

/// The gateway on the server of `endpoint`, as Element X looks for it.
/// `gateway_url` is `None` where the server says it has none, by answering
/// 200 with anything else or one of 401, 403, 404, 405 and 406, and where
/// `endpoint` is no web address: the caller then takes its default gateway.
/// Any other answer, and none at all, is an error, as the server may still
/// have the gateway it had.
pub async fn discover_push_gateway(endpoint: &str) -> HubResult<PushGatewayData> {
    let Some(notify) = notify_url_of(endpoint) else {
        return Ok(PushGatewayData { gateway_url: None });
    };
    let net = Net::anonymous_confined(notify.clone())
        .map_err(|error| error.to_hub("Failed to set up the client"))?;
    let failed =
        |error: reqwest::Error| NetError::from(error).to_hub("Failed to ask for a gateway");
    let mut response = net
        .http()
        .get(notify.clone())
        .send()
        .await
        .map_err(failed)?;
    let status = response.status();
    if NO_GATEWAY_STATUSES.contains(&status) {
        return Ok(PushGatewayData { gateway_url: None });
    }
    if status != StatusCode::OK {
        return Err(HubError::new(
            ErrorCode::Server,
            format!("The push server answered {status}"),
        ));
    }
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(failed)? {
        if body.len() + chunk.len() > MAX_ANSWER_BYTES {
            return Ok(PushGatewayData { gateway_url: None });
        }
        body.extend_from_slice(&chunk);
    }
    let is_matrix_gateway = serde_json::from_slice::<Answer>(&body)
        .is_ok_and(|answer| answer.unifiedpush.gateway == "matrix");
    Ok(PushGatewayData {
        gateway_url: is_matrix_gateway.then(|| notify.to_string()),
    })
}

/// The answers by which a server says it has no gateway.
const NO_GATEWAY_STATUSES: [StatusCode; 5] = [
    StatusCode::UNAUTHORIZED,
    StatusCode::FORBIDDEN,
    StatusCode::NOT_FOUND,
    StatusCode::METHOD_NOT_ALLOWED,
    StatusCode::NOT_ACCEPTABLE,
];

/// `/_matrix/push/v1/notify` on the origin of `endpoint`: its scheme, host
/// and port, which `Url` leaves out where it is the scheme's default.
fn notify_url_of(endpoint: &str) -> Option<Url> {
    let endpoint = Url::parse(endpoint).ok()?;
    if !matches!(endpoint.scheme(), "http" | "https") || endpoint.host().is_none() {
        return None;
    }
    let origin = endpoint.origin().ascii_serialization();
    Url::parse(&format!("{origin}{NOTIFY_PATH}")).ok()
}

#[cfg(test)]
#[path = "push_gateway_tests.rs"]
mod tests;
