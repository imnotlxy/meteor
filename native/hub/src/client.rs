//! Matrix client facade grouped by domain-specific modules.

mod account;
mod encryption;
mod image_packs;
mod media;
mod messages;
mod rooms;
mod session;
#[cfg(test)]
mod testing;
pub mod timeline;

#[cfg(test)]
pub(crate) use session::lifecycle::{MAIN_SESSION_TESTS, replace_client_for_tests};
#[cfg(test)]
pub(crate) use testing::homeserver::{FOCUSED_EVENT_ID, FOCUSED_ROOM_ID, focused_room_client};

pub use account::devices::{delete_device, list_devices, rename_device};
pub use account::emoji_preferences::{recent_emoji, record_recent_emoji};
pub use account::presence::{set_own_presence, user_presence, user_presences};
pub use account::profile::{
    AvatarChange, cached_account_info, change_password, current_account_info, deactivate_account,
    ignored_users, set_user_ignored, update_account_profile,
};
pub use account::read_receipt_privacy::set_send_read_receipts;
pub use encryption::identity_reset::{
    await_identity_reset_approval, cancel_identity_reset, retry_identity_reset_approval,
    start_identity_reset, submit_identity_reset_password,
};
pub use encryption::identity_warnings::{acknowledge_identity_change, room_identity_warnings};
pub use encryption::verification::{
    accept_sas_verification, cancel_sas_verification, confirm_sas_verification,
    current_verification_status, dismiss_sas_verification, enable_backup,
    mismatch_sas_verification, recover_with_key, reset_backup, start_sas_comparison,
    start_sas_verification, start_user_verification, user_verification_status,
};
pub use image_packs::packs::{
    add_image_to_user_pack, image_packs, remove_image_from_user_pack, send_sticker,
    set_image_pack_enabled_globally, upload_image_to_user_pack,
};
pub use media::cache::{media_file, release_media_file, void_media_leases_of_earlier_isolates};
pub use media::download::start_file_download;
pub use media::images::{
    MessageImageFormat, get_account_avatar, get_message_image, get_mxc_image, get_room_avatar,
};
pub use media::room_history::load_room_media_history;
pub use media::transfers::{cancel_transfer, dismiss_transfer, list_transfers, retry_transfer};
pub use messages::actions::{
    AttachmentBytes, ImageAttachment, OutgoingText, SpoilerImage, VideoAttachment,
    VideoThumbnailFile, delete_room_message, discard_unsent_room_message, edit_room_message,
    edit_room_poll, end_room_poll, forward_room_messages, report_room_message, retry_room_message,
    send_room_audio, send_room_file, send_room_image, send_room_message, send_room_poll,
    send_room_poll_vote, send_room_spoiler_image, send_room_video, toggle_room_message_reaction,
};
pub use messages::drafts::{load_composer_draft, room_event_preview, save_composer_draft};
pub use messages::edit_history::message_edit_history;
pub use messages::pinned::{pin_room_message, room_pinned_messages, unpin_room_message};
pub use messages::spoilers::MediaSpoiler;
pub use rooms::discovery::{
    discover_public_rooms, join_discovered_room, knock_discovered_room, lookup_direct_chat_user,
    lookup_room_address, own_membership, retract_knock, search_direct_chat_users,
};
pub use rooms::favourite_orders::set_room_favourite_orders;
pub use rooms::folders::{
    delete_room_folder, interrupted_room_folder_save, save_room_folder, set_room_folders,
};
pub use rooms::knock_requests::{
    accept_knock_request, decline_knock_request, mark_knock_requests_seen, room_knock_requests,
};
pub use rooms::list::{
    accept_room_invite, create_direct_chat, create_group_room, current_room_list, get_room_details,
    invite_user_to_room, leave_joined_room, mark_room_as_read, reject_room_invite, report_room,
    set_my_room_nickname, set_room_direct, set_room_marked_unread, set_room_pinned,
};
pub use rooms::member_profiles::get_room_member_profiles;
pub use rooms::members::{
    ban_room_member, get_room_members, kick_room_member, set_room_member_power_level,
    unban_room_member,
};
pub use rooms::notification_modes::set_room_notification_mode;
pub use rooms::permalinks::room_permalink;
pub use rooms::power_levels::{room_power_level_settings, set_room_power_level_threshold};
pub use rooms::profile::{remove_room_avatar, set_room_avatar, set_room_name, set_room_topic};
pub use rooms::security::{
    add_room_alias, enable_room_encryption, remove_room_alias, room_security_settings,
    set_room_canonical_alias, set_room_directory_visibility, set_room_history_visibility,
    set_room_join_rule,
};
pub use rooms::spaces::{
    add_rooms_to_space, close_space_room_list, create_space, current_space_list, join_space_room,
    leave_space, leave_space_preview, open_space_room_list, paginate_space_room_list,
    reload_space_room_list,
};
pub use rooms::typing::{all_typing_users, room_typing_users, send_typing_notice};
pub use rooms::upgrades::{join_successor_room, upgrade_room};
pub use session::lifecycle::{
    configure_app_data_dir, issue, list_accounts, login, logout, oauth_abort_login,
    oauth_complete_from_redirect, oauth_login, probe_login_types, switch_account,
};
pub use session::push::{
    SetPusherRequest, delete_pusher, fetch_push_notification_blocking, set_pusher,
};
pub(crate) use session::registry::{Session, while_current};
pub use session::sync::{current_sync_state, retry_sync_now};
pub use timeline::date_jumps::{jump_to_date_supported, room_event_at};
pub use timeline::queries::{cancel_message_search, load_room_media_page};
pub use timeline::read_markers::{mark_room_read_up_to, unloaded_oldest_unread_event};
pub use timeline::server_search::{MessageSearchRequest, search_room_messages};
pub use timeline::threads::{room_threads, thread_latest_reply};
pub use timeline::unknown_msgtypes::set_hide_unknown_events;
pub use timeline::unread_mentions::room_unread_mentions;
pub use timeline::{
    TimelineTarget, close_timeline, fetch_reply_details, load_next_room_messages,
    load_previous_room_messages, open_focused_timeline, open_room_timeline, retry_room_decryption,
};

/// Joins an error with its `source()` chain, skipping causes whose text the
/// outer messages already include. SDK errors often only say "error sending
/// request" at the top level while the actionable reason sits further down.
pub(crate) fn describe_error(error: &dyn std::error::Error) -> String {
    let mut description = error.to_string();
    let mut source = error.source();
    while let Some(cause) = source {
        let cause_text = cause.to_string();
        if !description.contains(&cause_text) {
            description.push_str(": ");
            description.push_str(&cause_text);
        }
        source = cause.source();
    }
    description
}

/// The innermost cause of an error, short enough for a one-line status.
fn root_cause(error: &dyn std::error::Error) -> String {
    let mut cause = error;
    while let Some(source) = cause.source() {
        cause = source;
    }
    cause.to_string()
}

#[cfg(test)]
mod tests {
    use super::{describe_error, root_cause};
    use std::{error::Error, fmt};

    #[derive(Debug)]
    struct Layer {
        message: &'static str,
        source: Option<Box<Layer>>,
    }

    impl fmt::Display for Layer {
        fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
            formatter.write_str(self.message)
        }
    }

    impl Error for Layer {
        fn source(&self) -> Option<&(dyn Error + 'static)> {
            self.source
                .as_deref()
                .map(|layer| layer as &(dyn Error + 'static))
        }
    }

    fn chain(message: &'static str, causes: &[&'static str]) -> Layer {
        Layer {
            message,
            source: causes
                .split_first()
                .map(|(cause, rest)| Box::new(chain(cause, rest))),
        }
    }

    #[test]
    fn describe_error_appends_causes_not_already_mentioned() {
        let error = chain(
            "error sending request",
            &[
                "client error (Connect)",
                "Connect",
                "Connection refused (os error 111)",
            ],
        );
        assert_eq!(
            describe_error(&error),
            "error sending request: client error (Connect): Connection refused (os error 111)"
        );
    }

    #[test]
    fn root_cause_returns_innermost_error() {
        let error = chain(
            "error sending request",
            &["Connection refused (os error 111)"],
        );
        assert_eq!(root_cause(&error), "Connection refused (os error 111)");
        assert_eq!(root_cause(&chain("timed out", &[])), "timed out");
    }
}
