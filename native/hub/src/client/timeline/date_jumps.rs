//! Finds where a room's history reaches a given moment, with the
//! `timestamp_to_event` endpoint (MSC3030, Matrix 1.6), so the room's view
//! can load a focused timeline there.

use crate::client::{
    rooms::lookup::known_room,
    session::lifecycle::current_client,
    timeline::read_markers::{MainViewFocus, main_view_focus},
};
use crate::error::{ErrorCode, HubError, HubResult};
use matrix_sdk::{
    Client,
    ruma::{
        MilliSecondsSinceUnixEpoch, UInt,
        api::{Direction, Metadata, client::room::get_event_by_timestamp, error::ErrorKind},
    },
};

/// Whether the homeserver advertises `timestamp_to_event`, stable or
/// unstable.
pub async fn jump_to_date_supported() -> HubResult<bool> {
    let client = current_client().await?;
    supports_jump_to_date(&client).await
}

async fn supports_jump_to_date(client: &Client) -> HubResult<bool> {
    let versions = client
        .supported_versions()
        .await
        .map_err(|error| HubError::sdk("Failed to query server versions", &error))?;
    Ok(get_event_by_timestamp::v1::Request::PATH_BUILDER.is_supported(&versions))
}

/// The first event at or after `timestamp_ms` that the room's main view can
/// be focused on, or `None` when the room has nothing from then on. Fails
/// with [`ErrorCode::Unsupported`] when the homeserver cannot look it up.
pub async fn room_event_at(room_id: &str, timestamp_ms: u64) -> HubResult<Option<String>> {
    let client = current_client().await?;
    room_event_at_with(&client, room_id, timestamp_ms).await
}

async fn room_event_at_with(
    client: &Client,
    room_id: &str,
    timestamp_ms: u64,
) -> HubResult<Option<String>> {
    let room = known_room(client, room_id)?;
    if !supports_jump_to_date(client).await? {
        return Err(HubError::new(
            ErrorCode::Unsupported,
            "The homeserver does not support timestamp_to_event",
        ));
    }
    let timestamp = UInt::new(timestamp_ms)
        .map(MilliSecondsSinceUnixEpoch)
        .ok_or_else(|| HubError::invalid(format!("Invalid timestamp {timestamp_ms}")))?;
    let request = get_event_by_timestamp::v1::Request::new(
        room.room_id().to_owned(),
        timestamp,
        Direction::Forward,
    );
    let event_id = match client.send(request).await {
        Ok(response) => response.event_id,
        Err(error) if error.client_api_error_kind() == Some(&ErrorKind::NotFound) => {
            return Ok(None);
        }
        Err(error) => {
            return Err(HubError::sdk(
                "Failed to find the event at that time",
                &error,
            ));
        }
    };
    Ok(match main_view_focus(&room, &event_id).await? {
        MainViewFocus::Itself => Some(event_id.to_string()),
        MainViewFocus::After(successor) => Some(successor.to_string()),
        MainViewFocus::Nothing => None,
    })
}

#[cfg(test)]
mod tests {
    use super::room_event_at_with;
    use crate::{
        client::testing::homeserver::{ROOM_ID, Route, routed_client_with_room, text_event},
        error::ErrorCode,
    };
    use serde_json::json;

    fn not_found() -> Route {
        Route {
            status: "404 Not Found",
            body: json!({ "errcode": "M_NOT_FOUND", "error": "no event" }).to_string(),
            delay: std::time::Duration::ZERO,
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn finds_the_first_event_from_the_given_time_on() {
        let (client, requests) = routed_client_with_room(
            vec![text_event("$found", "morning", 5_000)],
            Vec::new(),
            Vec::new(),
            |line| {
                line.contains("/timestamp_to_event")
                    .then(|| Route::ok(json!({ "event_id": "$found", "origin_server_ts": 5_000 })))
            },
        )
        .await;

        let found = room_event_at_with(&client, ROOM_ID, 4_000).await;

        assert_eq!(found, Ok(Some("$found".to_owned())));
        let lookups = requests
            .beyond_sync()
            .into_iter()
            .filter(|line| line.contains("/timestamp_to_event"))
            .collect::<Vec<_>>();
        assert_eq!(lookups.len(), 1);
        assert!(lookups[0].contains("/_matrix/client/v1/rooms/"));
        assert!(lookups[0].contains("ts=4000"));
        assert!(lookups[0].contains("dir=f"));
    }

    #[tokio::test(flavor = "current_thread")]
    async fn an_in_thread_reply_leads_to_the_next_event_outside_threads() {
        let mut reply = text_event("$reply", "in a thread", 5_000);
        reply["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": "$root" });
        let next = text_event("$next", "back in the room", 6_000);
        let (client, _requests) = routed_client_with_room(
            vec![text_event("$root", "a thread", 1_000)],
            Vec::new(),
            Vec::new(),
            move |line| {
                if line.contains("/timestamp_to_event") {
                    return Some(Route::ok(
                        json!({ "event_id": "$reply", "origin_server_ts": 5_000 }),
                    ));
                }
                line.contains("/context/").then(|| {
                    Route::ok(json!({
                        "event": reply,
                        "events_before": [],
                        "events_after": [next],
                        "state": [],
                    }))
                })
            },
        )
        .await;

        assert_eq!(
            room_event_at_with(&client, ROOM_ID, 4_000).await,
            Ok(Some("$next".to_owned()))
        );
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_room_with_nothing_since_then_has_no_event() {
        let (client, _requests) =
            routed_client_with_room(Vec::new(), Vec::new(), Vec::new(), |line| {
                line.contains("/timestamp_to_event").then(not_found)
            })
            .await;

        assert_eq!(room_event_at_with(&client, ROOM_ID, 4_000).await, Ok(None));
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_server_without_the_endpoint_is_unsupported_without_asking_it() {
        let (client, requests) =
            routed_client_with_room(Vec::new(), Vec::new(), Vec::new(), |line| {
                line.contains("/_matrix/client/versions")
                    .then(|| Route::ok(json!({ "versions": ["v1.5"] })))
            })
            .await;

        let error = room_event_at_with(&client, ROOM_ID, 4_000).await.err();

        assert_eq!(error.map(|error| error.code), Some(ErrorCode::Unsupported));
        assert!(
            !requests
                .beyond_sync()
                .iter()
                .any(|line| line.contains("timestamp_to_event"))
        );
    }

    #[tokio::test(flavor = "current_thread")]
    async fn an_unrecognized_endpoint_is_unsupported() {
        let (client, _requests) =
            routed_client_with_room(Vec::new(), Vec::new(), Vec::new(), |line| {
                line.contains("/timestamp_to_event").then(|| Route {
                    status: "404 Not Found",
                    body: json!({ "errcode": "M_UNRECOGNIZED", "error": "unknown" }).to_string(),
                    delay: std::time::Duration::ZERO,
                })
            })
            .await;

        let error = room_event_at_with(&client, ROOM_ID, 4_000).await.err();

        assert_eq!(error.map(|error| error.code), Some(ErrorCode::Unsupported));
    }
}
