//! Rust-initiated notifications pushed to Dart. Event names and payload shapes
//! are mirrored by `HubEvents` in `lib/services/native/hub.dart`.

use super::runtime::post_event;
use meteor_dto::{
    AccountId, ErrorCode, KnockRequestsData, LoginResponse, OwnMembershipData, PinnedMessagesData,
    RoomIdentityWarningsData, RoomKeyDownloadData, RoomSummaryData, SearchIndexCoverageData,
    SpaceRoomData, SpaceRoomListData, SyncStatusData, TransferData, TypingUsersData,
    UserIdentitiesChangedData, UserPresenceData, VerificationStatusResponse,
};
use serde::Serialize;

/// For an event of `account`, the one way those reach Dart. Dart drives a
/// single account for now, so the payload does not say which one; this is
/// where an `accountId` joins it once Dart can tell accounts apart.
fn emit_for<T: Serialize>(_account: &AccountId, name: &str, payload: &T) {
    if let Some(json) = encode(name, payload) {
        post_event(name, json);
    }
}

/// For an event of the app as a whole, such as the main slot's session
/// coming or going, or the media cache that every account shares.
fn emit<T: Serialize>(name: &str, payload: &T) {
    if let Some(json) = encode(name, payload) {
        post_event(name, json);
    }
}

fn encode<T: Serialize>(name: &str, payload: &T) -> Option<String> {
    serde_json::to_string(payload)
        .inspect_err(|error| eprintln!("meteor: failed to encode event {name}: {error}"))
        .ok()
}

pub fn session_restored(restored: bool) {
    emit("session_restored", &restored);
}

/// Emitted for every login attempt that reached the network, including
/// browser logins that finish asynchronously after `oauth_login` returned the
/// authorization URL, which name their `attempt`. A successful one is the
/// navigation trigger for Dart.
pub fn login_completed(response: &LoginResponse, attempt: Option<u64>) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        attempt: Option<u64>,
        success: bool,
        error: Option<&'a str>,
        error_code: Option<ErrorCode>,
    }
    emit(
        "login_completed",
        &Payload {
            attempt,
            success: response.success,
            error: response.error.as_ref().map(|error| error.message.as_str()),
            error_code: response.error.as_ref().map(|error| error.code),
        },
    );
}

/// Browser login `attempt` came back and is being exchanged for a session,
/// so it ends with `login_completed` and can't be cancelled any more.
pub fn browser_login_finishing(attempt: u64) {
    emit("browser_login_finishing", &attempt);
}

pub fn logged_out() {
    emit("logged_out", &());
}

/// The running account's session has ended and another signed-in account's
/// starts next, announced by `session_restored` or `login_completed`.
/// Everything Dart holds of the account that ran must go now: nothing of it
/// follows, and events of the next one do. `signed_out` tells a sign-out that
/// left other accounts from a switch.
pub fn account_switching(signed_out: bool) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload {
        signed_out: bool,
    }
    emit("account_switching", &Payload { signed_out });
}

pub fn sync_state(account: &AccountId, status: &SyncStatusData) {
    emit_for(account, "sync_state", status);
}

pub fn search_index_coverage(
    account: &AccountId,
    room_id: &str,
    coverage: &SearchIndexCoverageData,
) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        room_id: &'a str,
        #[serde(flatten)]
        coverage: &'a SearchIndexCoverageData,
    }
    emit_for(
        account,
        "search_index_coverage",
        &Payload { room_id, coverage },
    );
}

pub fn room_list(account: &AccountId, rooms: &[RoomSummaryData]) {
    emit_for(account, "room_list", &rooms);
}

pub fn room_summary(account: &AccountId, room: &RoomSummaryData) {
    emit_for(account, "room_summary", room);
}

/// Sync changed the state of the room; its details are worth reloading.
pub fn room_details_changed(account: &AccountId, room_id: &str) {
    emit_for(account, "room_details_changed", &room_id);
}

/// The image packs offered in `room_id`, or in every room for `None`, may
/// have changed.
pub fn image_packs_changed(account: &AccountId, room_id: Option<&str>) {
    emit_for(account, "image_packs_changed", &room_id);
}

/// The joined top-level spaces, re-sent with every room list refresh.
pub fn space_list(account: &AccountId, spaces: &[SpaceRoomData]) {
    emit_for(account, "space_list", &spaces);
}

/// Full snapshot of a space room list opened with `open_space_room_list`.
pub fn space_room_list(account: &AccountId, list: &SpaceRoomListData) {
    emit_for(account, "space_room_list", list);
}

/// A batch of users whose presence changed, coalesced so a sync carrying many
/// presence updates reaches Dart as one event.
pub fn presence_changed(account: &AccountId, presences: &[UserPresenceData]) {
    emit_for(account, "presence_changed", &presences);
}

pub fn ignored_users(account: &AccountId, user_ids: &[String]) {
    emit_for(account, "ignored_users", &user_ids);
}

/// The account's recently used emoji, most used first.
pub fn recent_emoji(account: &AccountId, emoji: &[String]) {
    emit_for(account, "recent_emoji", &emoji);
}

pub fn verification_status(account: &AccountId, status: &VerificationStatusResponse) {
    emit_for(account, "verification_status", status);
}

/// `timeline_key` is the room id for a room's main timeline, or the key of a
/// thread timeline.
pub fn timeline_changed(account: &AccountId, timeline_key: &str, revision: u64) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        timeline_key: &'a str,
        revision: u64,
    }
    emit_for(
        account,
        "timeline_changed",
        &Payload {
            timeline_key,
            revision,
        },
    );
}

/// A live timeline had to be rebuilt from scratch, so whatever Dart learned
/// from paginating the previous one no longer holds.
pub fn timeline_reset(account: &AccountId, timeline_key: &str) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        timeline_key: &'a str,
    }
    emit_for(account, "timeline_reset", &Payload { timeline_key });
}

/// Another instance took over the timeline, e.g. one rebuilt after a
/// reconnect: what Dart requested of the previous one no longer applies.
pub fn timeline_replaced(account: &AccountId, timeline_key: &str) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        timeline_key: &'a str,
    }
    emit_for(account, "timeline_replaced", &Payload { timeline_key });
}

/// Loading back the history a rebuilt timeline carries failed (`filled` is
/// false), leaving a gap below it, or it is loaded now.
pub fn timeline_history_gap(
    account: &AccountId,
    timeline_key: &str,
    filled: bool,
    reached_start: bool,
) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        timeline_key: &'a str,
        filled: bool,
        reached_start: bool,
    }
    emit_for(
        account,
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
pub fn typing_users(account: &AccountId, typing_users: &TypingUsersData) {
    emit_for(account, "typing_users", typing_users);
}

/// The members of an open room whose identity changed; an empty list clears
/// the warning.
pub fn room_identity_warnings(account: &AccountId, warnings: &RoomIdentityWarningsData) {
    emit_for(account, "room_identity_warnings", warnings);
}

/// Users whose identity or the user's trust in it changed, so that any
/// status shown for them is stale.
pub fn user_identities_changed(account: &AccountId, changes: &UserIdentitiesChangedData) {
    emit_for(account, "user_identities_changed", changes);
}

/// The pending requests to join a room whose live timeline is open; empty
/// once the room stops accepting knocks or the user may no longer answer.
pub fn knock_requests(account: &AccountId, knock_requests: &KnockRequestsData) {
    emit_for(account, "knock_requests", knock_requests);
}

/// The user's own membership of a room they are not joined to changed, e.g.
/// a knock was accepted with an invite, declined, or withdrawn.
pub fn own_membership_changed(account: &AccountId, membership: &OwnMembershipData) {
    emit_for(account, "own_membership_changed", membership);
}

pub fn pinned_messages(account: &AccountId, pinned_messages: &PinnedMessagesData) {
    emit_for(account, "pinned_messages", pinned_messages);
}

/// Result of downloading the keys of a room's undecryptable messages from key
/// backup.
pub fn room_key_download(account: &AccountId, data: &RoomKeyDownloadData) {
    emit_for(account, "room_key_download", data);
}

/// An attachment upload or download changed. Progress alone is throttled to
/// about ten events a second per transfer; phase changes are sent at once.
pub fn transfer_updated(account: &AccountId, transfer: &TransferData) {
    emit_for(account, "transfer_updated", transfer);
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
pub fn transfer_removed(account: &AccountId, transfer_id: &str) {
    emit_for(account, "transfer_removed", &transfer_id);
}

#[cfg(test)]
mod tests {
    use super::session_restored;
    use crate::ffi::runtime::posted_events_for_tests;
    use serde_json::json;

    #[test]
    fn an_event_reaches_the_port_under_its_name() {
        session_restored(true);
        assert_eq!(posted_events_for_tests("session_restored"), [json!(true)]);
    }
}
