//! The pushes a Matrix push gateway hands on unchanged, as UnifiedPush
//! delivers them: the homeserver's `/_matrix/push/v1/notify` body. Both the
//! app's background handler and the Linux helper read them here.

use crate::ops::{ACCOUNT_PUSHER_DATA, DEFAULT_PAYLOAD_PUSHER_DATA};
use meteor_dto::GatewayPushData;
use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize)]
struct Body {
    notification: Notification,
}

#[derive(Deserialize)]
struct Notification {
    room_id: Option<String>,
    event_id: Option<String>,
    #[serde(default)]
    counts: Option<Value>,
    #[serde(default)]
    devices: Vec<Value>,
}

/// The event `body` tells of, with the account its pusher was registered
/// for. `None` for what is no notify body and for a push without an event,
/// which only updates a badge.
pub fn parse_gateway_push(body: &[u8]) -> Option<GatewayPushData> {
    let Body { notification } = serde_json::from_slice(body).ok()?;
    let room_id = notification.room_id.filter(|id| !id.is_empty())?;
    let event_id = notification.event_id.filter(|id| !id.is_empty())?;
    // Every account signed in here registers the same endpoint, and the
    // homeserver sends each pusher a request of its own, naming that pusher.
    let account_id = notification
        .devices
        .first()
        .and_then(|device| device.get("data")?.get(DEFAULT_PAYLOAD_PUSHER_DATA))
        .and_then(|payload| payload.get(ACCOUNT_PUSHER_DATA)?.as_str())
        .filter(|account| !account.is_empty())
        .map(str::to_owned);
    let unread_count = notification
        .counts
        .as_ref()
        .and_then(|counts| counts.get("unread")?.as_u64());
    Some(GatewayPushData {
        room_id,
        event_id,
        account_id,
        unread_count,
    })
}

#[cfg(test)]
#[path = "gateway_push_tests.rs"]
mod tests;
