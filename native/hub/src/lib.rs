#![recursion_limit = "256"]

//! Entry point of the Rust-side Matrix client hub.

mod client;
mod handlers;
mod signals;

use rinf::{dart_shutdown, write_interface};
use tokio::spawn;

write_interface!();

#[tokio::main(flavor = "current_thread")]
async fn main() {
    spawn(handlers::handle_storage_config_requests());
    spawn(handlers::handle_probe_login_types_requests());
    spawn(handlers::handle_login_requests());
    spawn(handlers::handle_oauth_login_requests());
    spawn(handlers::handle_oauth_abort_login_requests());
    spawn(handlers::handle_oauth_redirect_requests());
    spawn(handlers::handle_logout_requests());
    spawn(handlers::handle_room_list_requests());
    spawn(handlers::handle_room_avatar_requests());
    spawn(handlers::handle_message_image_requests());
    spawn(handlers::handle_message_audio_requests());
    spawn(handlers::handle_message_file_requests());
    spawn(handlers::handle_accept_room_invite_requests());
    spawn(handlers::handle_reject_room_invite_requests());
    spawn(handlers::handle_leave_room_requests());
    spawn(handlers::handle_set_room_pinned_requests());
    spawn(handlers::handle_create_room_requests());
    spawn(handlers::handle_create_direct_chat_requests());
    spawn(handlers::handle_invite_user_to_room_requests());
    spawn(handlers::handle_room_members_requests());
    spawn(handlers::handle_chat_messages_requests());
    spawn(handlers::handle_mark_room_as_read_requests());
    spawn(handlers::handle_load_previous_messages_requests());
    spawn(handlers::handle_message_search_requests());
    spawn(handlers::handle_room_media_page_requests());
    spawn(handlers::handle_send_chat_message_requests());
    spawn(handlers::handle_send_chat_image_requests());
    spawn(handlers::handle_send_chat_audio_requests());
    spawn(handlers::handle_send_chat_file_requests());
    spawn(handlers::handle_edit_chat_message_requests());
    spawn(handlers::handle_delete_chat_message_requests());
    spawn(handlers::handle_report_chat_message_requests());
    spawn(handlers::handle_forward_chat_message_requests());
    spawn(handlers::handle_toggle_message_reaction_requests());
    spawn(handlers::handle_send_poll_requests());
    spawn(handlers::handle_end_poll_requests());
    spawn(handlers::handle_send_poll_vote_requests());
    spawn(handlers::handle_discover_rooms_requests());
    spawn(handlers::handle_join_discovered_room_requests());
    spawn(handlers::handle_direct_chat_users_requests());
    spawn(handlers::handle_account_info_requests());
    spawn(handlers::handle_ignored_users_requests());
    spawn(handlers::handle_set_user_ignored_requests());
    spawn(handlers::handle_account_avatar_requests());
    spawn(handlers::handle_update_account_profile_requests());
    spawn(handlers::handle_verification_status_requests());
    spawn(handlers::handle_user_verification_status_requests());
    spawn(handlers::handle_recover_with_key_requests());
    spawn(handlers::handle_enable_backup_requests());
    spawn(handlers::handle_reset_backup_requests());
    spawn(handlers::handle_start_sas_verification_requests());
    spawn(handlers::handle_start_user_verification_requests());
    spawn(handlers::handle_accept_sas_verification_requests());
    spawn(handlers::handle_poll_sas_verification_requests());
    spawn(handlers::handle_confirm_sas_verification_requests());
    spawn(handlers::handle_cancel_sas_verification_requests());

    dart_shutdown().await;
}
