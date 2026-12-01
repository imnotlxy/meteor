//! The commands of the account domain.

use super::Call;
use super::support::Bytes;
use meteor_dto::HubResult;
use meteor_dto::{
    AccountAvatarArgs, AccountInfoData, AccountManagementData, AddImageToUserPackArgs,
    AddMessageImageToUserPackArgs, AvatarChangeArgs, ChangePasswordArgs, DeactivateAccountArgs,
    DeleteDeviceArgs, DeleteDeviceOutcome, DeletePusherArgs, DeviceInfoData, EmojiListArgs,
    ImagePackData, MediaPreviewConfigData, NotificationDefaultsData, OptionalRoomArgs,
    RemoveImageFromUserPackArgs, RenameDeviceArgs, SetDefaultNotificationModeArgs,
    SetImagePackEnabledGloballyArgs, SetMediaPreviewConfigArgs, SetNotificationSwitchArgs,
    SetOwnPresenceArgs, SetPusherArgs, SetRoomNotificationModeArgs, SetUserIgnoredArgs,
    UpdateAccountProfileArgs, UserArgs, UserPresenceData, UserPresencesArgs,
};
use meteor_matrix::{
    media::media_source,
    ops::{self, AvatarChange, NewPusher},
};

pub(super) async fn account_info(call: Call<'_>) -> HubResult<Option<AccountInfoData>> {
    Ok(ops::account_info(call.account()?).await)
}

pub(super) async fn cached_account_info(call: Call<'_>) -> HubResult<Option<AccountInfoData>> {
    Ok(ops::cached_account_info(call.account()?).await)
}

pub(super) async fn account_avatar(call: Call<'_>, a: AccountAvatarArgs) -> HubResult<Bytes> {
    Ok(
        ops::account_avatar(call.account()?, &a.avatar_url, a.width, a.height)
            .await
            .map(Bytes)?,
    )
}

pub(super) async fn account_management(call: Call<'_>) -> HubResult<AccountManagementData> {
    Ok(ops::account_management(call.account()?).await?)
}

pub(super) async fn update_account_profile(
    call: Call<'_>,
    a: UpdateAccountProfileArgs,
) -> HubResult<AccountInfoData> {
    let account = call.account()?.clone();
    let avatar = match a.avatar {
        AvatarChangeArgs::Keep {} => AvatarChange::Keep,
        AvatarChangeArgs::Replace { content_type } => AvatarChange::Replace {
            content_type,
            data: call.payload,
        },
        AvatarChangeArgs::Remove {} => AvatarChange::Remove,
    };
    let profile = ops::update_account_profile(&account, a.display_name, avatar).await?;
    Ok(profile)
}

pub(super) async fn change_password(call: Call<'_>, a: ChangePasswordArgs) -> HubResult<()> {
    Ok(ops::change_password(call.account()?, a.current_password, a.new_password).await?)
}

pub(super) async fn deactivate_account(call: Call<'_>, a: DeactivateAccountArgs) -> HubResult<()> {
    let account = call.account()?;
    ops::deactivate_account(account, a.password).await?;
    call.manager.account_deactivated(account).await;
    Ok(())
}

pub(super) async fn ignored_users(call: Call<'_>) -> HubResult<Vec<String>> {
    Ok(ops::ignored_users(call.account()?).await?)
}

pub(super) async fn set_user_ignored(call: Call<'_>, a: SetUserIgnoredArgs) -> HubResult<()> {
    Ok(ops::set_user_ignored(call.account()?, &a.user_id, a.ignored).await?)
}

pub(super) async fn user_presence(call: Call<'_>, a: UserArgs) -> HubResult<UserPresenceData> {
    Ok(ops::user_presence(call.account()?, a.user_id).await?)
}

pub(super) async fn user_presences(
    call: Call<'_>,
    a: UserPresencesArgs,
) -> HubResult<Vec<UserPresenceData>> {
    Ok(ops::user_presences(call.account()?, a.user_ids)?)
}

pub(super) async fn set_own_presence(call: Call<'_>, a: SetOwnPresenceArgs) -> HubResult<()> {
    Ok(ops::set_own_presence(call.account()?, a.presence).await?)
}

pub(super) async fn set_pusher(call: Call<'_>, a: SetPusherArgs) -> HubResult<()> {
    let pusher = NewPusher {
        pushkey: a.pushkey,
        app_id: a.app_id,
        gateway_url: a.gateway_url,
        data_message: a.data_message,
        device_display_name: a.device_display_name,
        lang: a.lang,
    };
    Ok(ops::set_pusher(call.account()?, pusher).await?)
}

pub(super) async fn delete_pusher(call: Call<'_>, a: DeletePusherArgs) -> HubResult<()> {
    Ok(ops::delete_pusher(call.account()?, a.pushkey, a.app_id).await?)
}

pub(super) async fn set_room_notification_mode(
    call: Call<'_>,
    a: SetRoomNotificationModeArgs,
) -> HubResult<()> {
    Ok(ops::set_room_notification_mode(call.account()?, &a.room_id, a.mode).await?)
}

pub(super) async fn notification_defaults(call: Call<'_>) -> HubResult<NotificationDefaultsData> {
    Ok(ops::notification_defaults(call.account()?).await?)
}

pub(super) async fn set_default_notification_mode(
    mut call: Call<'_>,
    a: SetDefaultNotificationModeArgs,
) -> HubResult<()> {
    let turn = call.push_rule_turn()?;
    Ok(ops::set_default_notification_mode(call.account()?, turn, a.chats, a.mode).await?)
}

pub(super) async fn set_notification_switch(
    mut call: Call<'_>,
    a: SetNotificationSwitchArgs,
) -> HubResult<()> {
    let turn = call.push_rule_turn()?;
    Ok(ops::set_notification_switch(call.account()?, turn, a.switch, a.enabled).await?)
}

pub(super) async fn list_devices(call: Call<'_>) -> HubResult<Vec<DeviceInfoData>> {
    Ok(ops::list_devices(call.account()?).await?)
}

pub(super) async fn rename_device(call: Call<'_>, a: RenameDeviceArgs) -> HubResult<()> {
    Ok(ops::rename_device(call.account()?, &a.device_id, &a.display_name).await?)
}

pub(super) async fn delete_device(
    call: Call<'_>,
    a: DeleteDeviceArgs,
) -> HubResult<DeleteDeviceOutcome> {
    let outcome = ops::delete_device(call.account()?, &a.device_id, a.password).await?;
    Ok(outcome)
}

pub(super) async fn media_preview_config(call: Call<'_>) -> HubResult<MediaPreviewConfigData> {
    Ok(ops::media_preview_config(call.account()?).await?)
}

pub(super) async fn set_media_preview_config(
    call: Call<'_>,
    a: SetMediaPreviewConfigArgs,
) -> HubResult<()> {
    Ok(
        ops::set_media_preview_config(call.account()?, a.media_previews, a.hides_invite_avatars)
            .await?,
    )
}

pub(super) async fn recent_emoji(call: Call<'_>) -> HubResult<Vec<String>> {
    Ok(ops::recent_emoji(call.account()?).await?)
}

pub(super) async fn record_recent_emoji(call: Call<'_>, a: EmojiListArgs) -> HubResult<()> {
    Ok(ops::record_recent_emoji(call.account()?, a.emoji)?)
}

pub(super) async fn image_packs(
    call: Call<'_>,
    a: OptionalRoomArgs,
) -> HubResult<Vec<ImagePackData>> {
    let packs = ops::image_packs(call.account()?, a.room_id.as_deref()).await?;
    Ok(packs)
}

pub(super) async fn add_message_image_to_user_pack(
    call: Call<'_>,
    a: AddMessageImageToUserPackArgs,
) -> HubResult<Vec<ImagePackData>> {
    let source = media_source(&a.source, "image source")?;
    let packs =
        ops::add_message_image_to_user_pack(call.account()?, source, a.image, a.room_id.as_deref())
            .await?;
    Ok(packs)
}

pub(super) async fn upload_image_to_user_pack(
    call: Call<'_>,
    a: AddImageToUserPackArgs,
) -> HubResult<Vec<ImagePackData>> {
    let account = call.account()?.clone();
    let packs =
        ops::upload_image_to_user_pack(&account, a.image, call.payload, a.room_id.as_deref())
            .await?;
    Ok(packs)
}

pub(super) async fn remove_image_from_user_pack(
    call: Call<'_>,
    a: RemoveImageFromUserPackArgs,
) -> HubResult<Vec<ImagePackData>> {
    let packs =
        ops::remove_image_from_user_pack(call.account()?, &a.shortcode, a.room_id.as_deref())
            .await?;
    Ok(packs)
}

pub(super) async fn set_image_pack_enabled_globally(
    call: Call<'_>,
    a: SetImagePackEnabledGloballyArgs,
) -> HubResult<Vec<ImagePackData>> {
    let packs = ops::set_image_pack_enabled_globally(
        call.account()?,
        &a.pack_room_id,
        &a.state_key,
        a.enabled,
        a.room_id.as_deref(),
    )
    .await?;
    Ok(packs)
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
            Some(AvatarChangeArgs::Keep {})
        ));
        assert!(matches!(
            avatar_of(r#"{"avatar":{"kind":"replace","contentType":"image/png"}}"#),
            Some(AvatarChangeArgs::Replace { content_type: Some(content_type) })
                if content_type == "image/png"
        ));
        assert!(matches!(
            avatar_of(r#"{"avatar":{"kind":"remove"}}"#),
            Some(AvatarChangeArgs::Remove {})
        ));
        assert!(avatar_of(r#"{"updateAvatar":true,"removeAvatar":true}"#).is_none());
    }

    #[test]
    fn an_avatar_change_takes_nothing_beside_what_its_kind_reads() {
        assert!(avatar_of(r#"{"avatar":{"kind":"keep","contentType":"image/png"}}"#).is_none());
        assert!(avatar_of(r#"{"avatar":{"kind":"remove","contentType":"image/png"}}"#).is_none());
        assert!(avatar_of(r#"{"avatar":{"kind":"remove","data":1}}"#).is_none());
        assert!(avatar_of(r#"{"avatar":{"kind":"replace","data":1}}"#).is_none());
        assert!(matches!(
            avatar_of(r#"{"avatar":{"kind":"replace"}}"#),
            Some(AvatarChangeArgs::Replace { content_type: None })
        ));
    }
}
