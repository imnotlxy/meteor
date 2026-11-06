//! Downloading missing room keys and retrying decryption.

use super::{
    RoomTimelineState,
    registry::{ROOM_TIMELINES, RoomTimelineEntry, ensure_room_timeline},
    rerun::RerunGate,
};
use crate::client::rooms::list::push_room_list_update;
use crate::client::session::registry;
use crate::client::session::registry::SessionLocal;
use crate::client::session::registry::spawn;
use crate::dto::{RoomKeyDownloadData, RoomKeyDownloadStatus};
use crate::error::{HubError, HubResult};
use matrix_sdk::ruma::api::error::ErrorKind;
use matrix_sdk_ui::timeline::TimelineItem;
use std::{collections::BTreeSet, sync::Arc};

/// A retry requested while one runs, e.g. as key backup is enabled right
/// after verification, may concern keys the running one did not ask for.
static TIMELINE_DECRYPTION_RETRIES: SessionLocal<RerunGate> = SessionLocal::new(RerunGate::default);

pub(super) fn timeline_items_to_unable_to_decrypt_session_ids(
    items: &[Arc<TimelineItem>],
) -> Vec<String> {
    items
        .iter()
        .filter_map(|item| {
            let event = item.as_event()?;
            if !event.content().is_unable_to_decrypt() {
                return None;
            }
            event_original_json_session_id(event)
        })
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect()
}

fn event_original_json_session_id(
    event: &matrix_sdk_ui::timeline::EventTimelineItem,
) -> Option<String> {
    let raw_json = event.original_json()?.json().get();
    let raw_event: serde_json::Value = serde_json::from_str(raw_json).ok()?;
    raw_event
        .get("content")?
        .get("session_id")?
        .as_str()
        .map(str::to_owned)
}

pub(in crate::client) fn spawn_active_timeline_decryption_retry() {
    spawn(async {
        retry_active_timeline_decryption().await;
        push_room_list_update().await;
    });
}

pub(in crate::client) async fn retry_active_timeline_decryption() {
    TIMELINE_DECRYPTION_RETRIES
        .current()
        .run(retry_active_timeline_decryption_once)
        .await;
}

#[cfg(test)]
pub(in crate::client) async fn wait_for_decryption_retries_for_tests() {
    TIMELINE_DECRYPTION_RETRIES
        .current()
        .wait_until_idle()
        .await;
}

async fn retry_active_timeline_decryption_once() {
    let timelines = {
        let room_timelines = ROOM_TIMELINES.current();
        let timelines = room_timelines.read().await;
        timelines
            .values()
            .filter_map(|entry| match entry {
                RoomTimelineEntry::Ready(timeline) => Some(timeline.clone()),
                RoomTimelineEntry::Creating(_) => None,
            })
            .collect::<Vec<_>>()
    };

    for room_timeline in timelines {
        if room_timeline
            .unable_to_decrypt_session_ids
            .read()
            .await
            .is_empty()
        {
            continue;
        }
        download_missing_room_keys(&room_timeline).await;
    }
}

/// Downloads the keys of the room's undecryptable messages from key backup,
/// then retries decrypting them. The outcome is reported through the
/// `room_key_download` event, not the result.
pub async fn retry_room_decryption(room_id: &str) -> HubResult<()> {
    let room_timeline = ensure_room_timeline(room_id).await?;
    download_missing_room_keys(&room_timeline).await;
    Ok(())
}

/// Reports via `room_key_download` whether every key could be obtained, and
/// if not, whether retrying can help. Asked for while it runs, it runs once
/// more for the messages that are still undecryptable by then.
pub(super) async fn download_missing_room_keys(room_timeline: &RoomTimelineState) {
    room_timeline
        .room_key_downloads
        .run(|| download_missing_room_keys_once(room_timeline))
        .await;
}

async fn download_missing_room_keys_once(room_timeline: &RoomTimelineState) {
    let session_ids = room_timeline
        .unable_to_decrypt_session_ids
        .read()
        .await
        .clone();
    let room = room_timeline.timeline.room();
    let room_id = room.room_id();
    let backups = room.client().encryption().backups();
    let mut outcome = KeyDownloadOutcome::default();
    for session_id in &session_ids {
        match backups.download_room_key(room_id, session_id).await {
            Ok(true) => {}
            Ok(false) => {
                outcome.status = RoomKeyDownloadStatus::BackupUnavailable;
                break;
            }
            Err(error) => outcome.record_error(&error),
        }
    }
    if !session_ids.is_empty() {
        room_timeline.timeline.retry_decryption(session_ids).await;
    }

    crate::ffi::events::room_key_download(
        &registry::running(),
        &RoomKeyDownloadData {
            room_id: room_id.to_string(),
            status: outcome.status,
            error_code: outcome.error.as_ref().map(|error| error.code),
            details: outcome.error.map(|error| error.message),
        },
    );
}

#[derive(Default)]
struct KeyDownloadOutcome {
    status: RoomKeyDownloadStatus,
    error: Option<HubError>,
}

impl KeyDownloadOutcome {
    /// A retryable failure outranks keys missing from the backup, so the user
    /// is still offered a retry when some keys might yet be downloaded.
    fn record_error(&mut self, error: &matrix_sdk::Error) {
        let status = if matches!(error.client_api_error_kind(), Some(ErrorKind::NotFound)) {
            RoomKeyDownloadStatus::KeysNotInBackup
        } else {
            RoomKeyDownloadStatus::Failed
        };
        if self.status == RoomKeyDownloadStatus::Complete
            || (self.status == RoomKeyDownloadStatus::KeysNotInBackup
                && status == RoomKeyDownloadStatus::Failed)
        {
            self.status = status;
            self.error = Some(HubError::sdk(
                "Could not download keys from key backup",
                error,
            ));
        }
    }
}
