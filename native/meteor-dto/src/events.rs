//! What goes out with the events that have a shape of their own. The events
//! themselves are listed in `native/meteor-matrix/src/accounts/events.rs`.

use crate::Dart;
use crate::{ErrorCode, HubResult, SearchIndexCoverageData};
use serde::Serialize;

#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "RoomSearchIndexCoverage")]
pub struct SearchIndexCoverage {
    pub room_id: String,
    #[serde(flatten)]
    pub coverage: SearchIndexCoverageData,
}

/// `timeline_key` is the room ID for a room's main timeline, or the key of a
/// thread timeline.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TimelineChanged {
    pub timeline_key: String,
    pub revision: u64,
}

/// Loading back the history a rebuilt timeline carries failed (`filled` is
/// false), leaving a gap below it, or it is loaded now.
#[derive(Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(external = "models/timeline_lifecycle.dart")]
pub struct TimelineHistoryGap {
    pub timeline_key: String,
    pub filled: bool,
    pub reached_start: bool,
}

/// The fields are private so that only [`LoginCompleted::new`] fills them,
/// which keeps `success` and the error from contradicting each other.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LoginCompleted {
    /// The browser login this finishes; `None` for a password login.
    attempt: Option<u64>,
    success: bool,
    error: Option<String>,
    error_code: Option<ErrorCode>,
}

impl LoginCompleted {
    pub fn new(result: HubResult<()>, attempt: Option<u64>) -> Self {
        let (error, error_code) = match result {
            Ok(()) => (None, None),
            Err(error) => (Some(error.message), Some(error.code)),
        };
        Self {
            attempt,
            success: error_code.is_none(),
            error,
            error_code,
        }
    }
}

/// `signed_out` tells a sign-out that left other accounts from a switch.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountSwitching {
    pub signed_out: bool,
}

/// How far fetching a message's video or audio for playback got. Keyed by
/// the media source as Dart sent it.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct MediaFileProgress {
    pub source: String,
    pub transferred: u64,
    pub total: Option<u64>,
}
