//! Matrix client facade grouped by domain-specific modules.

mod account;
mod account_data;
mod backwards_pagination;
mod blurhash;
mod date_jumps;
mod devices;
mod discovery;
mod drafts;
mod edit_history;
#[cfg(test)]
mod edit_history_tests;
mod emoji_preferences;
#[cfg(test)]
mod emoji_preferences_tests;
mod favourite_orders;
mod handled_events;
mod highlights;
mod identity_reset;
mod identity_warnings;
#[cfg(test)]
mod identity_warnings_tests;
mod image_packs;
mod knock_requests;
mod media;
mod media_animation;
mod media_cache;
mod media_download;
mod member_profiles;
mod message_content;
mod message_html;
mod messages;
mod notification_modes;
mod permalinks;
mod pinned_messages;
#[cfg(test)]
mod poll_live_tests;
mod poll_outcomes;
#[cfg(test)]
mod poll_tests;
mod presence;
mod preview_emoticons;
mod push;
mod reaction_shortcodes;
mod read_markers;
mod read_receipt_privacy;
mod read_receipt_retries;
mod redactions;
mod room_creation;
mod room_events;
mod room_latest_message;
mod room_lookup;
mod room_media_history;
mod room_members;
mod room_pack_requests;
mod room_power_levels;
mod room_profile;
mod room_security;
mod room_upgrades;
mod rooms;
mod rooms_left_elsewhere;
mod send_queue;
mod session;
mod session_tasks;
mod session_validity;
#[cfg(test)]
mod shortcode_lookup_tests;
#[cfg(test)]
mod slow_event_store;
mod spaces;
mod spoilers;
#[cfg(test)]
mod stale_session_tests;
mod sync;
#[cfg(test)]
mod test_homeserver;
#[cfg(test)]
pub(crate) use session::{MAIN_SESSION_TESTS, replace_client_for_tests};
#[cfg(test)]
pub(crate) use test_homeserver::{FOCUSED_EVENT_ID, FOCUSED_ROOM_ID, focused_room_client};
mod threads;
mod timeline;
mod timeline_projection;
mod timeline_queries;
pub mod timeline_snapshot;
#[cfg(test)]
mod transfer_tests;
mod transfers;
mod typing;
mod uiaa;
mod unknown_msgtypes;
mod unread_marks;
mod unread_mentions;
mod verification;
mod verification_sync;

pub use account::{
    AvatarChange, cached_account_info, change_password, current_account_info, deactivate_account,
    ignored_users, set_user_ignored, update_account_profile,
};
pub use date_jumps::{jump_to_date_supported, room_event_at};
pub use devices::{delete_device, list_devices, rename_device};
pub use discovery::{
    discover_public_rooms, join_discovered_room, knock_discovered_room, lookup_direct_chat_user,
    lookup_room_address, own_membership, retract_knock, search_direct_chat_users,
};
pub use drafts::{load_composer_draft, room_event_preview, save_composer_draft};
pub use edit_history::message_edit_history;
pub use emoji_preferences::{recent_emoji, record_recent_emoji};
pub use favourite_orders::set_room_favourite_orders;
pub use identity_reset::{
    await_identity_reset_approval, cancel_identity_reset, retry_identity_reset_approval,
    start_identity_reset, submit_identity_reset_password,
};
pub use identity_warnings::{acknowledge_identity_change, room_identity_warnings};
pub use image_packs::{
    add_image_to_user_pack, image_packs, remove_image_from_user_pack, send_sticker,
    set_image_pack_enabled_globally, upload_image_to_user_pack,
};
pub use knock_requests::{
    accept_knock_request, decline_knock_request, mark_knock_requests_seen, room_knock_requests,
};
pub use media::{
    MessageImageFormat, get_account_avatar, get_message_image, get_mxc_image, get_room_avatar,
};
pub use media_cache::{media_file, release_media_file, void_media_leases_of_earlier_isolates};
pub use media_download::start_file_download;
pub use member_profiles::get_room_member_profiles;
pub use messages::{
    AttachmentBytes, ImageAttachment, OutgoingText, SpoilerImage, VideoAttachment,
    VideoThumbnailFile, delete_room_message, discard_unsent_room_message, edit_room_message,
    edit_room_poll, end_room_poll, forward_room_messages, report_room_message, retry_room_message,
    send_room_audio, send_room_file, send_room_image, send_room_message, send_room_poll,
    send_room_poll_vote, send_room_spoiler_image, send_room_video, toggle_room_message_reaction,
};
pub use notification_modes::set_room_notification_mode;
pub use permalinks::room_permalink;
pub use pinned_messages::{pin_room_message, room_pinned_messages, unpin_room_message};
pub use presence::{set_own_presence, user_presence, user_presences};
pub use push::{SetPusherRequest, delete_pusher, fetch_push_notification_blocking, set_pusher};
pub use read_markers::{mark_room_read_up_to, unloaded_oldest_unread_event};
pub use read_receipt_privacy::set_send_read_receipts;
pub use room_media_history::load_room_media_history;
pub use room_members::{
    ban_room_member, get_room_members, kick_room_member, set_room_member_power_level,
    unban_room_member,
};
pub use room_power_levels::{room_power_level_settings, set_room_power_level_threshold};
pub use room_profile::{remove_room_avatar, set_room_avatar, set_room_name, set_room_topic};
pub use room_security::{
    add_room_alias, enable_room_encryption, remove_room_alias, room_security_settings,
    set_room_canonical_alias, set_room_directory_visibility, set_room_history_visibility,
    set_room_join_rule,
};
pub use room_upgrades::{join_successor_room, upgrade_room};
pub use rooms::{
    accept_room_invite, create_direct_chat, create_group_room, current_room_list, get_room_details,
    invite_user_to_room, leave_joined_room, mark_room_as_read, reject_room_invite, report_room,
    set_my_room_nickname, set_room_direct, set_room_marked_unread, set_room_pinned,
};
pub use session::{
    configure_app_data_dir, current_session, login, logout, oauth_abort_login,
    oauth_complete_from_redirect, oauth_login, probe_login_types, run_in_session,
};
pub use spaces::{
    add_rooms_to_space, close_space_room_list, create_space, current_space_list, join_space_room,
    leave_space, leave_space_preview, open_space_room_list, paginate_space_room_list,
    reload_space_room_list,
};
pub use spoilers::MediaSpoiler;
pub use sync::{current_sync_state, retry_sync_now};
pub use threads::{room_threads, thread_latest_reply};
pub use timeline::{
    TimelineTarget, close_timeline, fetch_reply_details, load_next_room_messages,
    load_previous_room_messages, open_focused_timeline, open_room_timeline, retry_room_decryption,
};
pub use timeline_queries::{cancel_message_search, load_room_media_page, search_room_messages};
pub use transfers::{cancel_transfer, dismiss_transfer, list_transfers, retry_transfer};
pub use typing::{all_typing_users, room_typing_users, send_typing_notice};
pub use unknown_msgtypes::set_hide_unknown_events;
pub use unread_mentions::room_unread_mentions;
pub use verification::{
    accept_sas_verification, cancel_sas_verification, confirm_sas_verification,
    current_verification_status, dismiss_sas_verification, enable_backup,
    mismatch_sas_verification, recover_with_key, reset_backup, start_sas_comparison,
    start_sas_verification, start_user_verification, user_verification_status,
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
