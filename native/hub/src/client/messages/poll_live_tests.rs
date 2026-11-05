//! A multiple choice poll and its edit against a real homeserver, read back
//! as raw JSON by another member, in the MSC3381 shapes Element sends and
//! reads. Ignored by default, like the SAS live tests:
//!
//! ```text
//! mt-hs up polls          # prints HS=http://localhost:PORT
//! METEOR_TEST_HOMESERVER=http://localhost:PORT \
//!     cargo nextest run -p hub --run-ignored only -E 'test(/poll_live_tests/)'
//! mt-hs down polls
//! ```

use super::actions::{edit_room_poll, send_room_poll};
use crate::client::timeline::{TimelineTarget, ensure_timeline};
use crate::client::{
    accept_room_invite,
    encryption::verification::live_tests::{
        PASSWORD, homeserver, login_meteor, meteor_client, nonce, register, within,
    },
};
use crate::dto::PollEditOutcome;
use matrix_sdk::{
    Client, Room,
    ruma::{
        EventId, OwnedEventId, RoomId, UserId,
        api::client::room::create_room::v3::Request as CreateRoomRequest,
        events::{
            AnyMessageLikeEventContent, poll::unstable_response::UnstablePollResponseEventContent,
        },
    },
};
use serde_json::Value;
use std::time::Duration;

async fn peer(homeserver: &str, user_id: &UserId) -> Client {
    let client = match Client::builder().homeserver_url(homeserver).build().await {
        Ok(client) => client,
        Err(error) => panic!("building the peer failed: {error:?}"),
    };
    if let Err(error) = client
        .matrix_auth()
        .login_username(user_id, PASSWORD)
        .send()
        .await
    {
        panic!("peer login failed: {error:?}");
    }
    client
}

/// The poll in Meteor's timeline once the homeserver acknowledged it, with
/// the id of the latest edit it shows.
async fn sent_poll(room_id: &RoomId) -> (OwnedEventId, Option<OwnedEventId>) {
    let room_timeline = match ensure_timeline(TimelineTarget::room(room_id.as_str())).await {
        Ok(room_timeline) => room_timeline,
        Err(error) => panic!("no timeline: {}", error.message),
    };
    loop {
        let items = room_timeline.timeline.items().await;
        let poll = items
            .iter()
            .filter_map(|item| item.as_event())
            .find(|event| event.content().as_poll().is_some());
        if let Some(event) = poll
            && let Some(event_id) = event.event_id()
        {
            let edit_id = event
                .latest_edit_json()
                .and_then(|json| json.get_field::<OwnedEventId>("event_id").ok().flatten());
            return (event_id.to_owned(), edit_id);
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

async fn has_votes(room_id: &RoomId, poll_event_id: &EventId) -> bool {
    let Ok(room_timeline) = ensure_timeline(TimelineTarget::room(room_id.as_str())).await else {
        return false;
    };
    room_timeline
        .timeline
        .item_by_event_id(poll_event_id)
        .await
        .and_then(|item| item.content().as_poll().map(|poll| poll.results()))
        .is_some_and(|result| result.votes.values().any(|voters| !voters.is_empty()))
}

async fn raw_event(room: &Room, event_id: &EventId) -> Value {
    let event = match room.event(event_id, None).await {
        Ok(event) => event,
        Err(error) => panic!("fetching {event_id} failed: {error:?}"),
    };
    match serde_json::from_str(event.raw().json().get()) {
        Ok(json) => json,
        Err(error) => panic!("{event_id} is not JSON: {error}"),
    }
}

async fn edit(room_id: &RoomId, poll_event_id: &EventId, answers: &[&str]) -> PollEditOutcome {
    match edit_room_poll(
        TimelineTarget::room(room_id.as_str()),
        poll_event_id.as_str(),
        "Dinner?".to_owned(),
        answers.iter().map(|answer| (*answer).to_owned()).collect(),
        true,
        2,
    )
    .await
    {
        Ok(outcome) => outcome,
        Err(error) => panic!("editing the poll failed: {}", error.message),
    }
}

#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn a_multiple_choice_poll_is_edited_until_the_first_vote() {
    let homeserver = homeserver();
    let run = nonce();
    let creator = register(&homeserver, &format!("pollster-{run}")).await;
    let voter = register(&homeserver, &format!("voter-{run}")).await;
    let peer = peer(&homeserver, &voter).await;
    let _app = login_meteor(&homeserver, &creator, "POLLS").await;
    let meteor = meteor_client().await;

    let mut request = CreateRoomRequest::new();
    request.invite = vec![creator.clone()];
    let shared = match peer.create_room(request).await {
        Ok(room) => room,
        Err(error) => panic!("creating the room failed: {error:?}"),
    };
    let room_id = shared.room_id().to_owned();
    within("the invite on Meteor", async {
        while meteor.get_room(&room_id).is_none() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    if let Err(error) = accept_room_invite(room_id.as_str()).await {
        panic!("joining failed: {}", error.message);
    }

    if let Err(error) = send_room_poll(
        TimelineTarget::room(room_id.as_str()),
        "Lunch?".to_owned(),
        vec!["Pizza".to_owned(), "Sushi".to_owned(), "Salad".to_owned()],
        false,
        2,
    )
    .await
    {
        panic!("sending the poll failed: {}", error.message);
    }
    let (poll_id, _) = within("the poll's remote echo", sent_poll(&room_id)).await;
    let start = raw_event(&shared, &poll_id).await;
    assert_eq!(start["type"], "org.matrix.msc3381.poll.start");
    let block = &start["content"]["org.matrix.msc3381.poll.start"];
    assert_eq!(block["max_selections"], 2);
    assert_eq!(block["kind"], "org.matrix.msc3381.poll.disclosed");
    assert_eq!(block["question"]["org.matrix.msc1767.text"], "Lunch?");
    assert_eq!(block["answers"].as_array().map(Vec::len), Some(3));
    let pizza_id = block["answers"][0]["id"].clone();

    assert_eq!(
        edit(&room_id, &poll_id, &["Pizza", "Ramen"]).await,
        PollEditOutcome::Sent
    );
    let edit_id = within("the edit's remote echo", async {
        loop {
            if let (_, Some(edit_id)) = sent_poll(&room_id).await {
                return edit_id;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    let edit_event = raw_event(&shared, &edit_id).await;
    assert_eq!(edit_event["type"], "org.matrix.msc3381.poll.start");
    let content = &edit_event["content"];
    assert_eq!(content["m.relates_to"]["rel_type"], "m.replace");
    assert_eq!(content["m.relates_to"]["event_id"], poll_id.as_str());
    let new_block = &content["m.new_content"]["org.matrix.msc3381.poll.start"];
    assert_eq!(new_block["question"]["org.matrix.msc1767.text"], "Dinner?");
    assert_eq!(new_block["kind"], "org.matrix.msc3381.poll.undisclosed");
    assert_eq!(new_block["max_selections"], 2);
    assert_eq!(new_block["answers"][0]["id"], pizza_id);
    assert_eq!(new_block["answers"][1]["org.matrix.msc1767.text"], "Ramen");

    let vote = UnstablePollResponseEventContent::new(
        vec![pizza_id.as_str().unwrap_or_default().to_owned()],
        poll_id.clone(),
    );
    if let Err(error) = shared
        .send(AnyMessageLikeEventContent::UnstablePollResponse(vote))
        .await
    {
        panic!("voting failed: {error:?}");
    }
    within("the vote on Meteor", async {
        while !has_votes(&room_id, &poll_id).await {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    assert_eq!(
        edit(&room_id, &poll_id, &["Tacos", "Curry"]).await,
        PollEditOutcome::HasVotes
    );
}
