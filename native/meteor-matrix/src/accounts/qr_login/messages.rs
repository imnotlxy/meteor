//! What the two devices of a QR code login say to each other once their
//! channel is secure, in the two shapes there are of it: the 2024 version of
//! MSC4108 that the clients in use speak, and the one that came with MSC4388.

use matrix_sdk_crypto::types::SecretsBundle;
use meteor_net::auth::rendezvous::RendezvousKind;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

const DEVICE_AUTHORIZATION_GRANT: &str = "device_authorization_grant";
const BACKUP_SECRET: &str = "m.megolm_backup.v1";

pub(super) enum Message {
    /// The existing device names the homeserver. Whether it offers the one
    /// protocol there is says `offers_device_grant`.
    Protocols {
        homeserver: String,
        offers_device_grant: bool,
    },
    /// The new device asked for a code and wants it approved.
    Protocol(DeviceGrantRequest),
    /// The new device wants a protocol this device doesn't know.
    UnknownProtocol,
    ProtocolAccepted,
    Success,
    Declined,
    Failure(FailureReason),
    Secrets(Box<SecretsBundle>),
}

pub(super) struct DeviceGrantRequest {
    pub device_id: String,
    pub verification_uri: String,
    pub verification_uri_complete: Option<String>,
}

/// Why a device gave up, as it tells the other one.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FailureReason {
    AuthorizationExpired,
    DeviceAlreadyExists,
    DeviceNotFound,
    UnexpectedMessageReceived,
    UnsupportedProtocol,
    UserCancelled,
    UnableToOpenVerificationUri,
    /// A reason from a later version of the protocol.
    #[serde(other)]
    Unknown,
}

/// What can't be read as a message of this protocol.
#[derive(Debug)]
pub(super) struct Unreadable;

#[derive(Deserialize)]
struct GrantFields {
    device_id: String,
    verification_uri: String,
    verification_uri_complete: Option<String>,
}

impl Message {
    pub(super) fn encode(&self, wire: RendezvousKind) -> String {
        let etag = wire == RendezvousKind::Etag;
        let message = match self {
            Self::Protocols {
                homeserver,
                offers_device_grant,
            } => {
                let protocols: &[&str] = match offers_device_grant {
                    true => &[DEVICE_AUTHORIZATION_GRANT],
                    false => &[],
                };
                let named_by = if etag { "homeserver" } else { "base_url" };
                json!({ "type": "m.login.protocols", "protocols": protocols, named_by: homeserver })
            }
            Self::Protocol(request) => {
                let mut grant = json!({ "verification_uri": request.verification_uri });
                if let Some(complete) = &request.verification_uri_complete {
                    grant["verification_uri_complete"] = json!(complete);
                }
                let mut message = json!({
                    "type": "m.login.protocol",
                    "protocol": DEVICE_AUTHORIZATION_GRANT,
                    "device_id": request.device_id,
                });
                if etag {
                    message[DEVICE_AUTHORIZATION_GRANT] = grant;
                } else if let (Some(message), Some(grant)) =
                    (message.as_object_mut(), grant.as_object_mut())
                {
                    message.append(grant);
                }
                message
            }
            Self::UnknownProtocol => json!({ "type": "m.login.protocol", "protocol": "unknown" }),
            Self::ProtocolAccepted => json!({ "type": "m.login.protocol_accepted" }),
            Self::Success => json!({ "type": "m.login.success" }),
            Self::Declined => json!({ "type": "m.login.declined" }),
            Self::Failure(reason) => json!({ "type": "m.login.failure", "reason": reason }),
            Self::Secrets(bundle) => secrets_message(bundle, etag),
        };
        message.to_string()
    }

    pub(super) fn decode(text: &str, wire: RendezvousKind) -> Result<Self, Unreadable> {
        let etag = wire == RendezvousKind::Etag;
        let message: Value = serde_json::from_str(text).map_err(|_| Unreadable)?;
        let text_at = |field: &str| message[field].as_str().map(str::to_owned);
        match message["type"].as_str().ok_or(Unreadable)? {
            "m.login.protocols" => {
                let named_by = if etag { "homeserver" } else { "base_url" };
                let offers_device_grant = message["protocols"]
                    .as_array()
                    .ok_or(Unreadable)?
                    .iter()
                    .any(|protocol| protocol == DEVICE_AUTHORIZATION_GRANT);
                Ok(Self::Protocols {
                    homeserver: text_at(named_by).ok_or(Unreadable)?,
                    offers_device_grant,
                })
            }
            "m.login.protocol" => {
                if message["protocol"] != DEVICE_AUTHORIZATION_GRANT {
                    return Ok(Self::UnknownProtocol);
                }
                let mut fields = message.clone();
                if etag
                    && let (Some(fields), Some(grant)) = (
                        fields.as_object_mut(),
                        message[DEVICE_AUTHORIZATION_GRANT].as_object(),
                    )
                {
                    fields.extend(grant.clone());
                }
                let fields: GrantFields = serde_json::from_value(fields).map_err(|_| Unreadable)?;
                Ok(Self::Protocol(DeviceGrantRequest {
                    device_id: fields.device_id,
                    verification_uri: fields.verification_uri,
                    verification_uri_complete: fields.verification_uri_complete,
                }))
            }
            "m.login.protocol_accepted" => Ok(Self::ProtocolAccepted),
            "m.login.success" => Ok(Self::Success),
            "m.login.declined" => Ok(Self::Declined),
            "m.login.failure" => {
                let reason = serde_json::from_value(message["reason"].clone())
                    .unwrap_or(FailureReason::Unknown);
                Ok(Self::Failure(reason))
            }
            "m.login.secrets" => {
                let bundle = match etag {
                    true => message,
                    false => bundle_fields(&message).ok_or(Unreadable)?,
                };
                let bundle = serde_json::from_value(bundle).map_err(|_| Unreadable)?;
                Ok(Self::Secrets(Box::new(bundle)))
            }
            _ => Err(Unreadable),
        }
    }
}

/// The 2024 message is the bundle as `matrix-sdk-crypto` writes it, and the
/// newer one names the secrets like secret storage does.
fn secrets_message(bundle: &SecretsBundle, etag: bool) -> Value {
    let mut written = serde_json::to_value(bundle).unwrap_or_default();
    if etag {
        written["type"] = json!("m.login.secrets");
        return written;
    }
    let cross_signing = &written["cross_signing"];
    let mut message = json!({
        "type": "m.login.secrets",
        "secrets": {
            "m.cross_signing.master": cross_signing["master_key"],
            "m.cross_signing.self_signing": cross_signing["self_signing_key"],
            "m.cross_signing.user_signing": cross_signing["user_signing_key"],
        },
    });
    let backup = &written["backup"];
    if backup.is_object() {
        message["secrets"][BACKUP_SECRET] = backup["key"].clone();
        message["backup"] = json!({
            "algorithm": backup["algorithm"],
            "version": backup["backup_version"],
        });
    }
    message
}

fn bundle_fields(message: &Value) -> Option<Value> {
    let secrets = message["secrets"].as_object()?;
    let mut bundle = json!({
        "cross_signing": {
            "master_key": secrets.get("m.cross_signing.master")?,
            "self_signing_key": secrets.get("m.cross_signing.self_signing")?,
            "user_signing_key": secrets.get("m.cross_signing.user_signing")?,
        },
    });
    if let (Some(key), Some(backup)) = (secrets.get(BACKUP_SECRET), message["backup"].as_object()) {
        bundle["backup"] = json!({
            "algorithm": backup.get("algorithm")?,
            "key": key,
            "backup_version": backup.get("version")?,
        });
    }
    Some(bundle)
}

#[cfg(test)]
#[path = "messages_tests.rs"]
mod tests;
