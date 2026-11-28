//! The commands of the account domain.

use super::{
    Call, Routed,
    support::{BytesResultExt, UnitResultExt, parse},
};
use crate::ffi::runtime::CommandOutput;
use meteor_dto::{
    ChatKindData, DefaultNotificationModeData, ImagePackImageData, MediaPreviewsData,
    NotificationSwitchData, RoomNotificationModeData,
};
use meteor_matrix::{
    media::media_source,
    ops::{self, AvatarChange, NewPusher},
};
use serde::Deserialize;

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "account_info" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::account_info(call.account()?).await)
        })),
        "cached_account_info" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::cached_account_info(call.account()?).await)
        })),
        "account_avatar" => Ok(Box::pin(async move {
            let a: AccountAvatarArgs = parse(call.args)?;
            ops::account_avatar(call.account()?, &a.avatar_url, a.width, a.height)
                .await
                .optional_bytes()
        })),
        "account_management" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::account_management(call.account()?).await?)
        })),
        "update_account_profile" => Ok(Box::pin(async move {
            let a: UpdateAccountProfileArgs = parse(call.args)?;
            let account = call.account()?.clone();
            let avatar = match a.avatar {
                AvatarChangeArgs::Keep => AvatarChange::Keep,
                AvatarChangeArgs::Replace { content_type } => AvatarChange::Replace {
                    content_type,
                    data: call.payload,
                },
                AvatarChangeArgs::Remove => AvatarChange::Remove,
            };
            let profile = ops::update_account_profile(&account, a.display_name, avatar).await?;
            CommandOutput::json(&profile)
        })),
        "change_password" => Ok(Box::pin(async move {
            let a: ChangePasswordArgs = parse(call.args)?;
            ops::change_password(call.account()?, a.current_password, a.new_password)
                .await
                .unit()
        })),
        "deactivate_account" => Ok(Box::pin(async move {
            let a: DeactivateAccountArgs = parse(call.args)?;
            let account = call.account()?;
            ops::deactivate_account(account, a.password).await?;
            call.manager.account_deactivated(account).await;
            Ok(CommandOutput::default())
        })),

        "ignored_users" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::ignored_users(call.account()?).await?)
        })),
        "set_user_ignored" => Ok(Box::pin(async move {
            let a: SetUserIgnoredArgs = parse(call.args)?;
            ops::set_user_ignored(call.account()?, &a.user_id, a.ignored)
                .await
                .unit()
        })),

        "user_presence" => Ok(Box::pin(async move {
            let a: UserArgs = parse(call.args)?;
            CommandOutput::json(&ops::user_presence(call.account()?, a.user_id).await?)
        })),
        "user_presences" => Ok(Box::pin(async move {
            let a: UserPresencesArgs = parse(call.args)?;
            CommandOutput::json(&ops::user_presences(call.account()?, a.user_ids)?)
        })),
        "set_own_presence" => Ok(Box::pin(async move {
            let a: SetOwnPresenceArgs = parse(call.args)?;
            ops::set_own_presence(call.account()?, a.presence)
                .await
                .unit()
        })),

        "set_pusher" => Ok(Box::pin(async move {
            let a: SetPusherArgs = parse(call.args)?;
            let pusher = NewPusher {
                pushkey: a.pushkey,
                app_id: a.app_id,
                gateway_url: a.gateway_url,
                data_message: a.data_message,
                device_display_name: a.device_display_name,
                lang: a.lang,
            };
            ops::set_pusher(call.account()?, pusher).await.unit()
        })),
        "delete_pusher" => Ok(Box::pin(async move {
            let a: DeletePusherArgs = parse(call.args)?;
            ops::delete_pusher(call.account()?, a.pushkey, a.app_id)
                .await
                .unit()
        })),
        "set_room_notification_mode" => Ok(Box::pin(async move {
            let a: SetRoomNotificationModeArgs = parse(call.args)?;
            ops::set_room_notification_mode(call.account()?, &a.room_id, a.mode)
                .await
                .unit()
        })),
        "notification_defaults" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::notification_defaults(call.account()?).await?)
        })),
        "set_default_notification_mode" => Ok(Box::pin(async move {
            let mut call = call;
            let a: SetDefaultNotificationModeArgs = parse(call.args)?;
            let turn = call.push_rule_turn()?;
            ops::set_default_notification_mode(call.account()?, turn, a.chats, a.mode)
                .await
                .unit()
        })),
        "set_notification_switch" => Ok(Box::pin(async move {
            let mut call = call;
            let a: SetNotificationSwitchArgs = parse(call.args)?;
            let turn = call.push_rule_turn()?;
            ops::set_notification_switch(call.account()?, turn, a.switch, a.enabled)
                .await
                .unit()
        })),

        "list_devices" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::list_devices(call.account()?).await?)
        })),
        "rename_device" => Ok(Box::pin(async move {
            let a: RenameDeviceArgs = parse(call.args)?;
            ops::rename_device(call.account()?, &a.device_id, &a.display_name)
                .await
                .unit()
        })),
        "delete_device" => Ok(Box::pin(async move {
            let a: DeleteDeviceArgs = parse(call.args)?;
            let outcome = ops::delete_device(call.account()?, &a.device_id, a.password).await?;
            CommandOutput::json(&outcome)
        })),

        "media_preview_config" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::media_preview_config(call.account()?).await?)
        })),
        "set_media_preview_config" => Ok(Box::pin(async move {
            let a: SetMediaPreviewConfigArgs = parse(call.args)?;
            ops::set_media_preview_config(call.account()?, a.media_previews, a.hides_invite_avatars)
                .await
                .unit()
        })),

        "recent_emoji" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::recent_emoji(call.account()?).await?)
        })),
        "record_recent_emoji" => Ok(Box::pin(async move {
            let a: EmojiListArgs = parse(call.args)?;
            ops::record_recent_emoji(call.account()?, a.emoji).unit()
        })),

        "image_packs" => Ok(Box::pin(async move {
            let a: OptionalRoomArgs = parse(call.args)?;
            let packs = ops::image_packs(call.account()?, a.room_id.as_deref()).await?;
            CommandOutput::json(&packs)
        })),
        "add_message_image_to_user_pack" => Ok(Box::pin(async move {
            let a: AddMessageImageToUserPackArgs = parse(call.args)?;
            let source = media_source(&a.source, "image source")?;
            let packs = ops::add_message_image_to_user_pack(
                call.account()?,
                source,
                a.image,
                a.room_id.as_deref(),
            )
            .await?;
            CommandOutput::json(&packs)
        })),
        "upload_image_to_user_pack" => Ok(Box::pin(async move {
            let a: AddImageToUserPackArgs = parse(call.args)?;
            let account = call.account()?.clone();
            let packs = ops::upload_image_to_user_pack(
                &account,
                a.image,
                call.payload,
                a.room_id.as_deref(),
            )
            .await?;
            CommandOutput::json(&packs)
        })),
        "remove_image_from_user_pack" => Ok(Box::pin(async move {
            let a: RemoveImageFromUserPackArgs = parse(call.args)?;
            let packs = ops::remove_image_from_user_pack(
                call.account()?,
                &a.shortcode,
                a.room_id.as_deref(),
            )
            .await?;
            CommandOutput::json(&packs)
        })),
        "set_image_pack_enabled_globally" => Ok(Box::pin(async move {
            let a: SetImagePackEnabledGloballyArgs = parse(call.args)?;
            let packs = ops::set_image_pack_enabled_globally(
                call.account()?,
                &a.pack_room_id,
                &a.state_key,
                a.enabled,
                a.room_id.as_deref(),
            )
            .await?;
            CommandOutput::json(&packs)
        })),
        _ => Err(call),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountAvatarArgs {
    avatar_url: String,
    width: u32,
    height: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UpdateAccountProfileArgs {
    display_name: Option<String>,
    avatar: AvatarChangeArgs,
}

/// The new avatar itself is the command payload.
#[derive(Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
enum AvatarChangeArgs {
    Keep,
    Replace { content_type: Option<String> },
    Remove,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ChangePasswordArgs {
    current_password: String,
    new_password: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeactivateAccountArgs {
    password: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetUserIgnoredArgs {
    user_id: String,
    ignored: bool,
}

/// What is left out stays as it is.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetMediaPreviewConfigArgs {
    media_previews: Option<MediaPreviewsData>,
    hides_invite_avatars: Option<bool>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UserArgs {
    user_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UserPresencesArgs {
    user_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetOwnPresenceArgs {
    presence: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetPusherArgs {
    pushkey: String,
    app_id: String,
    gateway_url: String,
    data_message: Option<String>,
    device_display_name: Option<String>,
    lang: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeletePusherArgs {
    pushkey: String,
    app_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomNotificationModeArgs {
    room_id: String,
    mode: RoomNotificationModeData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetDefaultNotificationModeArgs {
    chats: ChatKindData,
    mode: DefaultNotificationModeData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetNotificationSwitchArgs {
    switch: NotificationSwitchData,
    enabled: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RenameDeviceArgs {
    device_id: String,
    display_name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeleteDeviceArgs {
    device_id: String,
    password: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EmojiListArgs {
    emoji: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OptionalRoomArgs {
    room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AddImageToUserPackArgs {
    image: ImagePackImageData,
    room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AddMessageImageToUserPackArgs {
    /// `MediaSource` JSON of the message's image.
    source: String,
    image: ImagePackImageData,
    room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RemoveImageFromUserPackArgs {
    shortcode: String,
    room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetImagePackEnabledGloballyArgs {
    pack_room_id: String,
    state_key: String,
    enabled: bool,
    room_id: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::{AvatarChangeArgs, UpdateAccountProfileArgs};

    fn avatar_of(json: &str) -> Option<AvatarChangeArgs> {
        serde_json::from_str::<UpdateAccountProfileArgs>(json)
            .ok()
            .map(|args| args.avatar)
    }

    #[test]
    fn a_profile_update_names_one_avatar_change() {
        assert!(matches!(
            avatar_of(r#"{"displayName":"Me","avatar":{"kind":"keep"}}"#),
            Some(AvatarChangeArgs::Keep)
        ));
        assert!(matches!(
            avatar_of(r#"{"avatar":{"kind":"replace","contentType":"image/png"}}"#),
            Some(AvatarChangeArgs::Replace { content_type: Some(content_type) })
                if content_type == "image/png"
        ));
        assert!(matches!(
            avatar_of(r#"{"avatar":{"kind":"remove"}}"#),
            Some(AvatarChangeArgs::Remove)
        ));
        assert!(avatar_of(r#"{"updateAvatar":true,"removeAvatar":true}"#).is_none());
    }
}
