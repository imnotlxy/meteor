//! Raw global account data, read and written as JSON so that fields other
//! clients put next to ours survive our edits.

use crate::client::session::registry::SessionLocal;
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Client,
    ruma::{
        events::{AnyGlobalAccountDataEventContent, GlobalAccountDataEventType},
        serde::Raw,
    },
};
use serde_json::{Value, json};
use tokio::sync::Mutex;

/// Account data edits are read-modify-write; two quick edits from this device
/// must not overwrite each other.
pub(in crate::client) static ACCOUNT_DATA_EDIT: SessionLocal<Mutex<()>> =
    SessionLocal::new(|| Mutex::new(()));

pub(in crate::client) async fn stored_account_data(client: &Client, event_type: &str) -> Value {
    client
        .account()
        .account_data_raw(GlobalAccountDataEventType::from(event_type))
        .await
        .ok()
        .flatten()
        .and_then(|raw| serde_json::from_str(raw.json().get()).ok())
        .unwrap_or_else(|| json!({}))
}

/// Edits start from the server copy: the store lags behind until the next
/// sync, and editing a stale copy would drop changes made elsewhere.
pub(in crate::client) async fn fetched_account_data(
    client: &Client,
    event_type: &str,
) -> HubResult<Value> {
    Ok(fetched_account_data_if_any(client, event_type)
        .await?
        .unwrap_or_else(|| json!({})))
}

/// Like [`fetched_account_data`], `None` when the account has none of
/// `event_type`.
pub(in crate::client) async fn fetched_account_data_if_any(
    client: &Client,
    event_type: &str,
) -> HubResult<Option<Value>> {
    let raw = client
        .account()
        .fetch_account_data(GlobalAccountDataEventType::from(event_type))
        .await
        .map_err(|error| HubError::sdk(&format!("Failed to load {event_type}"), &error))?;
    Ok(raw.map(|raw| {
        serde_json::from_str::<Value>(raw.json().get())
            .ok()
            .filter(Value::is_object)
            .unwrap_or_else(|| json!({}))
    }))
}

pub(in crate::client) async fn save_account_data(
    client: &Client,
    event_type: &str,
    content: &Value,
) -> HubResult<()> {
    let raw = Raw::new(content)
        .map_err(|error| HubError::sdk(&format!("Failed to encode {event_type}"), &error))?
        .cast_unchecked::<AnyGlobalAccountDataEventContent>();
    client
        .account()
        .set_account_data_raw(GlobalAccountDataEventType::from(event_type), raw)
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk(&format!("Failed to save {event_type}"), &error))
}
