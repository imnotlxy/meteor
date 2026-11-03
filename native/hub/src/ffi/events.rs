//! Rust-initiated notifications pushed to Dart. Event names and payload shapes
//! are mirrored by `HubEvents` in `lib/services/native/hub.dart`.

use super::runtime::post_event;
#[cfg(test)]
pub(crate) use super::runtime::posted_events_for_tests;
use crate::dto::{
    KnockRequestsData, LoginResponse, OwnMembershipData, PinnedMessagesData,
    RoomIdentityWarningsData, RoomKeyDownloadData, RoomSummaryData, SpaceRoomData,
    SpaceRoomListData, SyncStatusData, TransferData, TypingUsersData, UserIdentitiesChangedData,
    UserPresenceData, VerificationStatusResponse,
};
use crate::error::ErrorCode;
use serde::Serialize;

fn emit<T: Serialize>(name: &str, payload: &T) {
    match serde_json::to_string(payload) {
        Ok(json) => post_event(name, json),
        Err(error) => eprintln!("meteor: failed to encode event {name}: {error}"),
    }
}

pub fn session_restored(restored: bool) {
    emit("session_restored", &restored);
}

/// Emitted for every login attempt that reached the network, including OAuth
/// logins that finish asynchronously after `oauth_login` returned the
/// authorization URL. A successful one is the navigation trigger for Dart.
pub fn login_completed(response: &LoginResponse) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        success: bool,
        error: Option<&'a str>,
        error_code: Option<ErrorCode>,
    }
    emit(
        "login_completed",
        &Payload {
            success: response.success,
            error: response.error.as_ref().map(|error| error.message.as_str()),
            error_code: response.error.as_ref().map(|error| error.code),
        },
    );
}

pub fn logged_out() {
    emit("logged_out", &());
}

pub fn sync_state(status: &SyncStatusData) {
    emit("sync_state", status);
}

pub fn room_list(rooms: &[RoomSummaryData]) {
    emit("room_list", &rooms);
}

pub fn room_summary(room: &RoomSummaryData) {
    emit("room_summary", room);
}

/// Sync changed the state of the room; its details are worth reloading.
pub fn room_details_changed(room_id: &str) {
    emit("room_details_changed", &room_id);
}

/// The image packs offered in `room_id`, or in every room for `None`, may
/// have changed.
pub fn image_packs_changed(room_id: Option<&str>) {
    emit("image_packs_changed", &room_id);
}

/// The joined top-level spaces, re-sent with every room list refresh.
pub fn space_list(spaces: &[SpaceRoomData]) {
    emit("space_list", &spaces);
}

/// Full snapshot of a space room list opened with `open_space_room_list`.
pub fn space_room_list(list: &SpaceRoomListData) {
    emit("space_room_list", list);
}

/// A batch of users whose presence changed, coalesced so a sync carrying many
/// presence updates reaches Dart as one event.
pub fn presence_changed(presences: &[UserPresenceData]) {
    emit("presence_changed", &presences);
}

pub fn ignored_users(user_ids: &[String]) {
    emit("ignored_users", &user_ids);
}

/// The account's recently used emoji, most used first.
pub fn recent_emoji(emoji: &[String]) {
    emit("recent_emoji", &emoji);
}

pub fn verification_status(status: &VerificationStatusResponse) {
    emit("verification_status", status);
}

/// `timeline_key` is the room id for a room's main timeline, or the key of a
/// thread timeline (see `client::TimelineTarget::key`).
pub fn timeline_changed(timeline_key: &str, revision: u64) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        timeline_key: &'a str,
        revision: u64,
    }
    emit(
        "timeline_changed",
        &Payload {
            timeline_key,
            revision,
        },
    );
}

/// A live timeline had to be rebuilt from scratch, so whatever Dart learned
/// from paginating the previous one no longer holds.
pub fn timeline_reset(timeline_key: &str) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        timeline_key: &'a str,
    }
    emit("timeline_reset", &Payload { timeline_key });
}

/// Another instance took over the timeline, e.g. one rebuilt after a
/// reconnect: what Dart requested of the previous one no longer applies.
pub fn timeline_replaced(timeline_key: &str) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        timeline_key: &'a str,
    }
    emit("timeline_replaced", &Payload { timeline_key });
}

/// Loading back the history a rebuilt timeline carries failed (`filled` is
/// false), leaving a gap below it, or it is loaded now.
pub fn timeline_history_gap(timeline_key: &str, filled: bool, reached_start: bool) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        timeline_key: &'a str,
        filled: bool,
        reached_start: bool,
    }
    emit(
        "timeline_history_gap",
        &Payload {
            timeline_key,
            filled,
            reached_start,
        },
    );
}

/// Who is typing in a room whose live timeline is open; an empty list clears
/// the indicator.
pub fn typing_users(typing_users: &TypingUsersData) {
    emit("typing_users", typing_users);
}

/// The members of an open room whose identity changed; an empty list clears
/// the warning.
pub fn room_identity_warnings(warnings: &RoomIdentityWarningsData) {
    emit("room_identity_warnings", warnings);
}

/// Users whose identity or the user's trust in it changed, so that any
/// status shown for them is stale.
pub fn user_identities_changed(changes: &UserIdentitiesChangedData) {
    emit("user_identities_changed", changes);
}

/// The pending requests to join a room whose live timeline is open; empty
/// once the room stops accepting knocks or the user may no longer answer.
pub fn knock_requests(knock_requests: &KnockRequestsData) {
    emit("knock_requests", knock_requests);
}

/// The user's own membership of a room they are not joined to changed, e.g.
/// a knock was accepted with an invite, declined, or withdrawn.
pub fn own_membership_changed(membership: &OwnMembershipData) {
    emit("own_membership_changed", membership);
}

pub fn pinned_messages(pinned_messages: &PinnedMessagesData) {
    emit("pinned_messages", pinned_messages);
}

/// Result of downloading the keys of a room's undecryptable messages from key
/// backup.
pub fn room_key_download(data: &RoomKeyDownloadData) {
    emit("room_key_download", data);
}

/// An attachment upload or download changed. Progress alone is throttled to
/// about ten events a second per transfer; phase changes are sent at once.
pub fn transfer_updated(transfer: &TransferData) {
    emit("transfer_updated", transfer);
}

/// How far fetching a message's video or audio for playback got. Keyed by
/// the media source as Dart sent it.
pub fn media_file_progress(media_source: &str, transferred: u64, total: Option<u64>) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        source: &'a str,
        transferred: u64,
        total: Option<u64>,
    }
    emit(
        "media_file_progress",
        &Payload {
            source: media_source,
            transferred,
            total,
        },
    );
}

/// The transfer is gone: dismissed, replaced by a new upload of the same
/// file, or dropped with the session it belonged to.
pub fn transfer_removed(transfer_id: &str) {
    emit("transfer_removed", &transfer_id);
}
