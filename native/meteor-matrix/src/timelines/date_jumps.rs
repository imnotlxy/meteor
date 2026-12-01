//! Finds where a room's history reaches a given moment, with the
//! `timestamp_to_event` endpoint (MSC3030, Matrix 1.6), so the room's view
//! can load a focused timeline there.

use super::{Timelines, read_markers::MainViewFocus};
use crate::error::Context;
use crate::error::Reported;
use crate::error::{OpError, OpResult};
use meteor_dto::ErrorCode;
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, RoomId, UInt,
    api::{Direction, Metadata, client::room::get_event_by_timestamp, error::ErrorKind},
};

impl Timelines {
    /// Whether the homeserver advertises `timestamp_to_event`, stable or
    /// unstable.
    pub async fn jump_to_date_supported(&self) -> OpResult<bool> {
        let versions = self
            .inner
            .net
            .supported_versions()
            .await
            .context("Failed to query server versions")?;
        Ok(get_event_by_timestamp::v1::Request::PATH_BUILDER.is_supported(&versions))
    }

    /// The first event at or after `timestamp_ms` that the room's main view
    /// can be focused on, or `None` when the room has nothing from then on.
    /// Fails with [`ErrorCode::Unsupported`] when the homeserver cannot look
    /// it up.
    pub async fn room_event_at(
        &self,
        room_id: &RoomId,
        timestamp_ms: u64,
    ) -> OpResult<Option<OwnedEventId>> {
        if !self.jump_to_date_supported().await? {
            return Err(OpError::new(
                ErrorCode::Unsupported,
                "The homeserver does not support timestamp_to_event",
            ));
        }
        let timestamp = UInt::new(timestamp_ms)
            .map(MilliSecondsSinceUnixEpoch)
            .ok_or_else(|| OpError::invalid(format!("Invalid timestamp {timestamp_ms}")))?;
        let request = get_event_by_timestamp::v1::Request::new(
            room_id.to_owned(),
            timestamp,
            Direction::Forward,
        );
        let event_id = match self.inner.net.send(request).await {
            Ok(response) => response.event_id,
            Err(error) if error.api_kind() == Some(&ErrorKind::NotFound) => return Ok(None),
            Err(error) => return Err(error.failed("Failed to find the event at that time")),
        };
        Ok(match self.main_view_focus(room_id, &event_id).await? {
            MainViewFocus::Itself => Some(event_id),
            MainViewFocus::After(successor) => Some(successor),
            MainViewFocus::Nothing => None,
        })
    }
}
