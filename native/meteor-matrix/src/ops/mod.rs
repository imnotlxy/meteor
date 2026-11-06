//! Account and room operations that are plain requests.

mod account_changes;
mod account_data;
mod account_devices;
mod account_emoji;
mod account_ignored;
mod account_pack_requests;
mod account_packs;
mod account_presence;
mod account_profile;
mod account_push;
mod rooms_create;

pub(crate) use account_changes::publish_account_changes;
pub use account_data::AccountOps;
pub use account_devices::{delete_device, list_devices, rename_device};
pub use account_emoji::{recent_emoji, record_recent_emoji};
pub use account_ignored::{ignored_users, set_user_ignored};
pub use account_packs::{
    add_image_to_user_pack, image_packs, remove_image_from_user_pack,
    set_image_pack_enabled_globally, upload_image_to_user_pack,
};
pub(crate) use account_presence::{keep_own_presence_alive, push_presence_changes};
pub use account_presence::{set_own_presence, user_presence, user_presences};
pub use account_profile::{
    AvatarChange, account_avatar, account_info, account_management, cached_account_info,
    change_password, deactivate_account, update_account_profile,
};
pub use account_push::{NewPusher, delete_pusher, set_pusher, set_room_notification_mode};
pub use rooms_create::{DirectChatLocks, NewRoom, create_direct_chat, create_room};

#[cfg(test)]
mod account_testing;

#[cfg(test)]
mod account_live_tests;
