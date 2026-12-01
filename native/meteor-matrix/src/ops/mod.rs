//! Account and room operations that are plain requests.

mod account_changes;
mod account_data;
mod account_devices;
mod account_emoji;
mod account_ignored;
mod account_media_previews;
mod account_pack_requests;
mod account_packs;
mod account_presence;
mod account_profile;
mod account_push;
mod account_push_defaults;
mod call_log;
mod calls;
mod calls_handover;
mod calls_keeper;
pub(crate) mod calls_media;
mod calls_memberships;
mod calls_ringing;
mod calls_view;
mod direct;
mod link_previews;
mod locks;
mod notifications;
mod own_profile;
mod rooms_create;
mod rooms_discovery;
mod rooms_knocks;
mod rooms_members;
mod rooms_membership;
mod rooms_power;
mod rooms_preview;
mod rooms_reads;
mod rooms_settings;
mod rooms_spaces;
mod rooms_tags;
mod support;
#[cfg(test)]
pub(crate) mod test_clock;

pub(crate) use rooms_reads::read_up_to;

pub(crate) use account_changes::publish_account_changes;
pub use account_data::AccountOps;
pub use account_devices::{delete_device, list_devices, rename_device};
pub use account_emoji::{recent_emoji, record_recent_emoji};
pub use account_ignored::{ignored_users, set_user_ignored};
pub use account_media_previews::{media_preview_config, set_media_preview_config};
pub use account_packs::{
    add_message_image_to_user_pack, image_packs, remove_image_from_user_pack,
    set_image_pack_enabled_globally, upload_image_to_user_pack,
};
#[cfg(test)]
pub(crate) use account_presence::TestHeartbeat;
pub(crate) use account_presence::{keep_own_presence_alive, push_presence_changes};
pub use account_presence::{set_own_presence, user_presence, user_presences};
pub use account_profile::{
    AvatarChange, account_avatar, account_info, account_management, cached_account_info,
    change_password, deactivate_account, update_account_profile,
};
pub(crate) use account_push::{ACCOUNT_PUSHER_DATA, DEFAULT_PAYLOAD_PUSHER_DATA};
pub use account_push::{NewPusher, delete_pusher, set_pusher, set_room_notification_mode};
pub use account_push_defaults::{
    notification_defaults, notification_defaults_turn, set_default_notification_mode,
    set_notification_switch,
};
pub use call_log::{
    CallLog, call_log, hide_call_log_entry, mark_missed_calls_seen, unseen_missed_calls,
};
pub(crate) use call_log::{LogChange, follow_call_log};
pub use calls::{
    Calls, call_livekit_token, call_media_connected, call_media_keys, call_session, join_call,
    leave_all_calls, leave_call, ongoing_calls, open_call_slot, own_calls,
};
pub(crate) use calls::{follow_calls, follow_new_devices, now};
pub(crate) use calls_ringing::{
    RingStatus, decline_in, keep_pushed_ring, notification_ringing, notification_ringing_in,
    pushed_ring, ring_status, ring_status_in, ringing_kind, ringing_worked_out,
};
pub use calls_ringing::{answer_call, decline_call, incoming_calls};
pub use direct::{DirectChatLocks, set_room_direct};
pub use link_previews::{LinkPreviews, link_preview};
pub use locks::{IssueOrder, KeyedLocks, Turn};
pub use notifications::{notification_avatar, standing_notification};
#[cfg(test)]
pub(crate) use own_profile::{NOTICING, SETTLING, WATCHING_SYNC};
pub(crate) use own_profile::{OwnProfile, ProfileSign, SyncWatch, keep_own_profile};
pub use rooms_create::{NewRoom, create_direct_chat, create_room};
pub use rooms_discovery::{
    discover_rooms, join_discovered_room, knock_discovered_room, lookup_direct_chat_user,
    lookup_room_address, own_membership, retract_knock, room_permalink, search_direct_chat_users,
};
pub(crate) use rooms_knocks::publish_knock_requests;
pub use rooms_knocks::{
    WatchedKnocks, accept_knock_request, decline_knock_request, mark_knock_requests_seen,
    room_knock_requests,
};
pub use rooms_members::{
    ban_room_member, kick_room_member, message_senders, room_member_profiles, room_members,
    unban_room_member,
};
pub use rooms_membership::{
    accept_room_invite, invite_user_to_room, leave_room, reject_room_invite, report_room,
};
pub use rooms_power::{
    room_power_level_settings, set_room_member_power_level, set_room_power_level_threshold,
};
pub use rooms_preview::preview_room;
pub use rooms_reads::{
    ReadReceipts, mark_room_as_read, retry_read_receipts, set_room_marked_unread,
};
pub use rooms_settings::{
    RoomVersions, add_room_alias, enable_room_encryption, join_successor_room, remove_room_alias,
    remove_room_avatar, room_avatar, room_details, room_encryption, room_security_settings,
    send_typing_notice, set_my_room_nickname, set_room_avatar, set_room_canonical_alias,
    set_room_directory_visibility, set_room_history_visibility, set_room_join_rule, set_room_name,
    set_room_topic, upgrade_room,
};
pub use rooms_spaces::{
    NewSpace, SpaceLists, add_rooms_to_space, close_space_room_list, create_space, join_space_room,
    leave_space, leave_space_preview, open_space_room_list, paginate_space_room_list,
    reload_space_room_list, space_list,
};
pub(crate) use rooms_spaces::{publish_space_list, publish_space_room_lists};
pub use rooms_tags::{
    FolderEdits, FolderSave, delete_room_folder, interrupted_room_folder_save, save_room_folder,
    set_room_favourite_orders, set_room_folders, set_room_priority,
};

#[cfg(test)]
mod account_testing;

#[cfg(test)]
mod account_live_tests;

#[cfg(test)]
mod calls_live_process;

#[cfg(test)]
mod calls_live_tests;

#[cfg(test)]
mod calls_media_live_tests;
