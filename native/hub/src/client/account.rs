//! Account profile reads and updates.

use super::session::current_client;
use crate::dto::AccountInfoData;
use matrix_sdk::{
    Client,
    ruma::{UserId, events::ignored_user_list::IgnoredUserListEventContent},
};

pub async fn current_account_info() -> Option<AccountInfoData> {
    let client = current_client().await.ok()?;
    current_account_info_for_client(&client).await
}

pub async fn ignored_users() -> Result<Vec<String>, String> {
    let client = current_client().await?;
    let content = client
        .account()
        .fetch_account_data_static::<IgnoredUserListEventContent>()
        .await
        .map_err(|error| format!("Failed to load ignored users: {error}"))?
        .map(|raw| raw.deserialize())
        .transpose()
        .map_err(|error| format!("Failed to read ignored users: {error}"))?
        .unwrap_or_default();

    Ok(content
        .ignored_users
        .into_keys()
        .map(|user_id| user_id.to_string())
        .collect())
}

pub async fn set_user_ignored(user_id: &str, ignored: bool) -> Result<(), String> {
    let client = current_client().await?;
    let user_id =
        UserId::parse(user_id).map_err(|error| format!("Invalid Matrix user ID: {error}"))?;

    if client
        .user_id()
        .is_some_and(|own_user_id| own_user_id == user_id)
    {
        return Err("You cannot ignore your own account".to_string());
    }

    let account = client.account();
    if ignored {
        account
            .ignore_user(&user_id)
            .await
            .map_err(|error| format!("Failed to ignore user: {error}"))
    } else {
        account
            .unignore_user(&user_id)
            .await
            .map_err(|error| format!("Failed to unignore user: {error}"))
    }
}

pub async fn update_account_profile(
    display_name: Option<String>,
    update_avatar: bool,
    avatar_content_type: Option<String>,
    avatar_data: Vec<u8>,
) -> Result<AccountInfoData, String> {
    async {
        let client = current_client().await?;
        let account = client.account();

        if let Some(display_name) = display_name.as_deref() {
            account
                .set_display_name(Some(display_name))
                .await
                .map_err(|error| format!("Failed to update display name: {error}"))?;
        }

        if update_avatar {
            if avatar_data.is_empty() {
                return Err("Selected avatar is empty".to_string());
            }
            let avatar_content_type = avatar_content_type
                .as_deref()
                .unwrap_or("image/jpeg")
                .parse::<mime::Mime>()
                .map_err(|error| format!("Invalid avatar content type: {error}"))?;
            account
                .upload_avatar(&avatar_content_type, avatar_data)
                .await
                .map_err(|error| format!("Failed to update avatar: {error}"))?;
        }

        current_account_info_for_client(&client)
            .await
            .ok_or_else(|| "Profile is unavailable after update".to_string())
    }
    .await
}

async fn current_account_info_for_client(
    client: &Client,
) -> Option<AccountInfoData> {
    let user_id = client.user_id()?.to_string();
    let account = client.account();
    let display_name = account
        .get_display_name()
        .await
        .ok()
        .flatten()
        .unwrap_or_else(|| user_id.clone());
    let avatar_url = account
        .get_avatar_url()
        .await
        .ok()
        .flatten()
        .map(|url| url.to_string());
    Some(AccountInfoData {
        matrix_id: user_id,
        display_name,
        avatar_url,
    })
}
