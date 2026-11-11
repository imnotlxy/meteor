//! Raw global account data, read and written as JSON so that fields other
//! clients put next to ours survive our edits, and what the account's
//! operations keep while its session runs.

use super::{
    account_emoji::PendingRecentEmoji,
    account_pack_requests::PackConnection,
    account_presence::Presence,
    support::{own_user, while_running},
};
use crate::accounts::Account;
use crate::runtime::Session;
use meteor_dto::{ErrorCode, HubError};
use meteor_net::{AuthInput, EndpointFailure, PathInput, SendOptions};
use ruma::{
    api::{
        OutgoingRequest,
        client::config::{get_global_account_data, set_global_account_data},
    },
    events::{
        AnyGlobalAccountDataEvent, AnyGlobalAccountDataEventContent, GlobalAccountDataEventType,
    },
    serde::Raw,
};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

/// Ends with the session, so nothing of one account reaches the next.
#[derive(Default)]
pub struct AccountOps {
    /// Account data edits are read-modify-write; two quick edits from this
    /// device must not overwrite each other.
    pub(super) edits: tokio::sync::Mutex<()>,
    pub(super) presence: Arc<Presence>,
    pub(super) recent_emoji: Mutex<PendingRecentEmoji>,
    pub(super) packs: Arc<PackConnection>,
    pub(crate) own_profile: Arc<super::OwnProfile>,
}

/// Sends a request someone is waiting for, until the account ends.
pub(super) async fn ask<R>(
    account: &Account,
    session: &Session,
    request: R,
    failure: &str,
) -> Result<R::IncomingResponse, HubError>
where
    R: OutgoingRequest,
    R::Authentication: AuthInput,
    R::PathBuilder: PathInput,
    R::EndpointError: EndpointFailure,
{
    let options = SendOptions::waiting_out_rate_limits();
    while_running(account, session.net.send_with(request, options))
        .await?
        .map_err(|error| error.to_hub(failure))
}

pub(super) fn content_of(event: &Raw<AnyGlobalAccountDataEvent>) -> Value {
    event
        .get_field::<Value>("content")
        .ok()
        .flatten()
        .filter(Value::is_object)
        .unwrap_or_else(|| json!({}))
}

/// What sync last brought of `event_type`, empty if that is nothing.
pub(super) async fn stored_account_data(session: &Session, event_type: &str) -> Value {
    let event_type = GlobalAccountDataEventType::from(event_type);
    let event = session.store.read(move |tx| tx.account_data(&event_type));
    match event.await {
        Ok(Some(event)) => content_of(&event),
        Ok(None) | Err(_) => json!({}),
    }
}

/// Edits start from the server copy: the store lags behind until the next
/// sync, and editing a stale copy would drop changes made elsewhere.
pub(super) async fn fetched_account_data(
    account: &Account,
    session: &Session,
    event_type: &str,
) -> Result<Value, HubError> {
    Ok(fetched_account_data_if_any(account, session, event_type)
        .await?
        .unwrap_or_else(|| json!({})))
}

/// Like [`fetched_account_data`], `None` when the account has none of
/// `event_type`.
pub(super) async fn fetched_account_data_if_any(
    account: &Account,
    session: &Session,
    event_type: &str,
) -> Result<Option<Value>, HubError> {
    let request = get_global_account_data::v3::Request::new(
        own_user(session)?,
        GlobalAccountDataEventType::from(event_type),
    );
    let options = SendOptions::waiting_out_rate_limits();
    match while_running(account, session.net.send_with(request, options)).await? {
        Ok(response) => Ok(Some(
            serde_json::from_str::<Value>(response.account_data.json().get())
                .ok()
                .filter(Value::is_object)
                .unwrap_or_else(|| json!({})),
        )),
        Err(error) if error.code() == ErrorCode::NotFound => Ok(None),
        Err(error) => Err(error.to_hub(&format!("Failed to load {event_type}"))),
    }
}

pub(super) async fn save_account_data(
    account: &Account,
    session: &Session,
    event_type: &str,
    content: &Value,
) -> Result<(), HubError> {
    let failure = format!("Failed to save {event_type}");
    let raw = Raw::<AnyGlobalAccountDataEventContent>::from_json_string(content.to_string())
        .map_err(|error| HubError::new(ErrorCode::Unknown, format!("{failure}: {error}")))?;
    let request = set_global_account_data::v3::Request::new_raw(
        own_user(session)?,
        GlobalAccountDataEventType::from(event_type),
        raw,
    );
    ask(account, session, request, &failure).await.map(|_| ())
}
