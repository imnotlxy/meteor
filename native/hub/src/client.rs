//! Matrix client facade grouped by domain-specific modules.

mod account;
mod devices;
mod discovery;
mod media;
mod messages;
mod push;
mod room_latest_message;
mod rooms;
mod session;
mod timeline;
mod timeline_projection;
mod timeline_queries;
pub mod timeline_snapshot;
mod verification;

pub use account::{
    change_password, current_account_info, deactivate_account, ignored_users, set_user_ignored,
    update_account_profile,
};
pub use devices::{delete_device, list_devices, rename_device};
pub use discovery::{discover_public_rooms, join_discovered_room, search_direct_chat_users};
pub use media::{
    get_account_avatar, get_message_audio, get_message_image, get_room_avatar, save_message_file,
};
pub use messages::{
    delete_room_message, discard_unsent_room_message, edit_room_message, end_room_poll,
    forward_room_message, report_room_message, retry_room_message, send_room_audio, send_room_file,
    send_room_image, send_room_message, send_room_poll, send_room_poll_vote,
    toggle_room_message_reaction,
};
pub use push::{SetPusherRequest, delete_pusher, fetch_push_notification_blocking, set_pusher};
pub use rooms::{
    accept_room_invite, create_direct_chat, create_group_room, current_room_list, get_room_details,
    get_room_members, invite_user_to_room, leave_joined_room, mark_room_as_read, reject_room_invite,
    set_my_room_nickname, set_room_direct, set_room_pinned, unban_user_from_room,
};
pub use session::{
    configure_app_data_dir, current_sync_state, login, logout, oauth_abort_login,
    oauth_complete_from_redirect, oauth_login, probe_login_types,
};
pub use timeline::{load_previous_room_messages, open_room_timeline};
pub use timeline_queries::{load_room_media_page, search_room_messages};
pub use verification::{
    accept_pending_sas_verification, cancel_pending_sas_verification, cancel_sas_verification,
    confirm_sas_verification, current_verification_status, enable_backup,
    mismatch_sas_verification, poll_sas_verification, recover_with_key, reset_backup,
    start_sas_verification, start_user_verification, user_verification_status,
};
