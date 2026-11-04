//! Display names and avatars of a few members of a room, e.g. who reacted
//! to a message, without loading the room's whole member list: the local
//! member store first, then the member event of each user it lacks.

use crate::client::{rooms::lookup::known_room, session::lifecycle::current_client};
use crate::dto::{RoomMemberProfileData, RoomMemberProfilesData};
use crate::error::{HubError, HubResult};
use futures_util::{StreamExt, stream};
use matrix_sdk::{
    Room,
    ruma::{
        OwnedUserId, UserId,
        api::{client::state::get_state_event_for_key, error::ErrorKind},
        events::{StateEventType, room::member::RoomMemberEventContent},
    },
};

/// Fetches of member events missing from the store run this many at a time.
const CONCURRENT_FETCHES: usize = 8;

pub async fn get_room_member_profiles(
    room_id: &str,
    user_ids: &[String],
) -> HubResult<RoomMemberProfilesData> {
    let client = current_client().await?;
    let room = known_room(&client, room_id)?;
    let user_ids = user_ids
        .iter()
        .map(|user_id| {
            UserId::parse(user_id)
                .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))
        })
        .collect::<HubResult<Vec<_>>>()?;
    member_profiles(&room, user_ids).await
}

pub(in crate::client) async fn member_profiles(
    room: &Room,
    user_ids: Vec<OwnedUserId>,
) -> HubResult<RoomMemberProfilesData> {
    let mut profiles = Vec::with_capacity(user_ids.len());
    let mut missing = Vec::new();
    for user_id in user_ids {
        let member = room
            .get_member_no_sync(&user_id)
            .await
            .map_err(|error| HubError::sdk("Failed to look up a room member", &error))?;
        match member {
            Some(member) => profiles.push(RoomMemberProfileData {
                user_id: member.user_id().to_string(),
                display_name: member.name().to_owned(),
                avatar_url: member.avatar_url().map(ToString::to_string),
            }),
            None => missing.push(user_id),
        }
    }

    let fetched = stream::iter(missing)
        .map(|user_id| async move {
            let fetched = fetch_member_profile(room, &user_id).await;
            (user_id, fetched)
        })
        .buffer_unordered(CONCURRENT_FETCHES)
        .collect::<Vec<_>>()
        .await;
    let mut failed_user_ids = Vec::new();
    for (user_id, fetched) in fetched {
        match fetched {
            Ok(Some(profile)) => profiles.push(profile),
            Ok(None) => {}
            Err(()) => failed_user_ids.push(user_id.to_string()),
        }
    }
    Ok(RoomMemberProfilesData {
        profiles,
        failed_user_ids,
    })
}

/// `None` when the room has no member event for the user, or the user may
/// not see it; `Err` when asking failed and may succeed later.
async fn fetch_member_profile(
    room: &Room,
    user_id: &UserId,
) -> Result<Option<RoomMemberProfileData>, ()> {
    let request = get_state_event_for_key::v3::Request::new(
        room.room_id().to_owned(),
        StateEventType::RoomMember,
        user_id.to_string(),
    );
    match room.client().send(request).await {
        Ok(response) => {
            let content =
                serde_json::from_str::<RoomMemberEventContent>(response.event_or_content.get())
                    .map_err(|_| ())?;
            Ok(Some(RoomMemberProfileData {
                user_id: user_id.to_string(),
                display_name: content
                    .displayname
                    .filter(|name| !name.is_empty())
                    .unwrap_or_else(|| user_id.localpart().to_owned()),
                avatar_url: content.avatar_url.map(|url| url.to_string()),
            }))
        }
        Err(error)
            if error
                .client_api_error_kind()
                .is_some_and(|kind| matches!(kind, ErrorKind::NotFound | ErrorKind::Forbidden)) =>
        {
            Ok(None)
        }
        Err(error) => {
            eprintln!(
                "meteor: fetching the member {user_id} of {} failed: {error}",
                room.room_id()
            );
            Err(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::member_profiles;
    use crate::client::testing::homeserver::{Requests, Route, routed_client_with_state};
    use matrix_sdk::ruma::{OwnedUserId, UserId};
    use serde_json::json;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    const ROOM: &str = "!reactions:localhost";

    fn member_event(user_id: &str, name: &str) -> serde_json::Value {
        json!({
            "type": "m.room.member",
            "state_key": user_id,
            "sender": user_id,
            "event_id": format!("$member-{name}"),
            "origin_server_ts": 3,
            "content": { "membership": "join", "displayname": name, "avatar_url": "mxc://localhost/a" },
        })
    }

    fn user(user_id: &str) -> Result<OwnedUserId, matrix_sdk::ruma::IdParseError> {
        UserId::parse(user_id)
    }

    #[tokio::test]
    async fn stored_members_resolve_without_requests_and_only_missing_ones_are_fetched()
    -> TestResult {
        let requests = Requests::default();
        let client = routed_client_with_state(
            ROOM,
            vec![member_event("@alice:localhost", "Alice")],
            requests.clone(),
            |line| {
                (line.starts_with("GET") && line.contains("/state/m.room.member/@bob"))
                    .then(|| Route::ok(json!({ "membership": "join", "displayname": "Bob" })))
            },
        )
        .await;
        let room = client
            .get_room(&matrix_sdk::ruma::RoomId::parse(ROOM)?)
            .ok_or("room not synced")?;

        let data = member_profiles(
            &room,
            vec![
                user("@alice:localhost")?,
                user("@bob:localhost")?,
                user("@gone:localhost")?,
            ],
        )
        .await
        .map_err(|error| error.message)?;

        let mut profiles = data
            .profiles
            .iter()
            .map(|profile| {
                (
                    profile.user_id.as_str(),
                    profile.display_name.as_str(),
                    profile.avatar_url.as_deref(),
                )
            })
            .collect::<Vec<_>>();
        profiles.sort();
        assert_eq!(
            profiles,
            [
                ("@alice:localhost", "Alice", Some("mxc://localhost/a")),
                ("@bob:localhost", "Bob", None),
            ]
        );
        assert!(
            data.failed_user_ids.is_empty(),
            "a user without a member event is settled, not failed"
        );
        let lines = requests.beyond_sync();
        assert!(
            !lines.iter().any(|line| line.contains("/members")),
            "never loads the whole member list: {lines:?}"
        );
        assert!(
            !lines.iter().any(|line| line.contains("alice")),
            "stored members need no request: {lines:?}"
        );
        Ok(())
    }

    #[tokio::test]
    async fn a_failed_fetch_is_reported_for_a_later_retry() -> TestResult {
        let client = routed_client_with_state(ROOM, Vec::new(), Requests::default(), |line| {
            line.contains("/state/m.room.member/").then(|| Route {
                status: "400 Bad Request",
                body: json!({ "errcode": "M_UNKNOWN", "error": "down" }).to_string(),
                delay: std::time::Duration::ZERO,
            })
        })
        .await;
        let room = client
            .get_room(&matrix_sdk::ruma::RoomId::parse(ROOM)?)
            .ok_or("room not synced")?;

        let data = member_profiles(&room, vec![user("@bob:localhost")?])
            .await
            .map_err(|error| error.message)?;

        assert!(data.profiles.is_empty());
        assert_eq!(data.failed_user_ids, ["@bob:localhost"]);
        Ok(())
    }
}
