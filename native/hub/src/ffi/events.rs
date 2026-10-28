//! Rust-initiated notifications pushed to Dart. Event names and payload shapes
//! are mirrored by `HubEvents` in `lib/services/native/hub.dart`.

use super::runtime::post_event;
use crate::dto::{
    LoginResponse, RoomSummaryData, SyncState, VerificationCancellationData,
    VerificationStatusResponse,
};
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
    struct Payload<'a> {
        success: bool,
        error: Option<&'a str>,
    }
    emit(
        "login_completed",
        &Payload {
            success: response.success,
            error: response.error.as_deref(),
        },
    );
}

pub fn logged_out() {
    emit("logged_out", &());
}

pub fn sync_state(state: SyncState) {
    emit("sync_state", &state);
}

pub fn room_list(rooms: &[RoomSummaryData]) {
    emit("room_list", &rooms);
}

pub fn room_summary(room: &RoomSummaryData) {
    emit("room_summary", room);
}

pub fn ignored_users(user_ids: &[String]) {
    emit("ignored_users", &user_ids);
}

pub fn verification_status(status: &VerificationStatusResponse) {
    emit("verification_status", status);
}

pub fn verification_cancelled(cancellation: &VerificationCancellationData) {
    emit("verification_cancelled", cancellation);
}

pub fn timeline_changed(room_id: &str, revision: u64) {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Payload<'a> {
        room_id: &'a str,
        revision: u64,
    }
    emit("timeline_changed", &Payload { room_id, revision });
}
