//! The users the account ignores, kept in `m.ignored_user_list`.

use super::{
    account_data::{fetched_account_data, save_account_data},
    rooms_create::{own_user, session_of},
};
use crate::accounts::Account;
use meteor_dto::HubError;
use ruma::UserId;
use serde_json::{Value, json};

pub(super) const IGNORED_USER_LIST: &str = "m.ignored_user_list";
const IGNORED_USERS_FIELD: &str = "ignored_users";

pub(super) fn ignored_in(content: &Value) -> Vec<String> {
    content
        .get(IGNORED_USERS_FIELD)
        .and_then(Value::as_object)
        .map(|users| users.keys().cloned().collect())
        .unwrap_or_default()
}

pub async fn ignored_users(account: &Account) -> Result<Vec<String>, HubError> {
    let session = session_of(account)?;
    let content = fetched_account_data(account, &session, IGNORED_USER_LIST).await?;
    Ok(ignored_in(&content))
}

/// Goes through the server copy like every other edit: what sync stored may
/// not have the change another device just made. The list shows the change
/// when sync brings it back.
pub async fn set_user_ignored(
    account: &Account,
    user_id: &str,
    ignored: bool,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let user_id = UserId::parse(user_id)
        .map_err(|error| HubError::invalid(format!("Invalid Matrix user ID: {error}")))?;
    if user_id == own_user(&session)? {
        return Err(HubError::invalid("You cannot ignore your own account"));
    }
    let _edit = session.account.edits.lock().await;
    let mut content = fetched_account_data(account, &session, IGNORED_USER_LIST).await?;
    change_ignored(&mut content, &user_id, ignored);
    save_account_data(account, &session, IGNORED_USER_LIST, &content).await
}

fn change_ignored(content: &mut Value, user_id: &UserId, ignored: bool) {
    let Some(root) = content.as_object_mut() else {
        return;
    };
    let users = root.entry(IGNORED_USERS_FIELD).or_insert_with(|| json!({}));
    if !users.is_object() {
        *users = json!({});
    }
    let Some(users) = users.as_object_mut() else {
        return;
    };
    if ignored {
        users.entry(user_id.as_str()).or_insert_with(|| json!({}));
    } else {
        users.remove(user_id.as_str());
    }
}

#[cfg(test)]
#[path = "account_ignored_tests.rs"]
mod tests;
