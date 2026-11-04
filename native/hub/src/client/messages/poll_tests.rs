//! How polls reach Dart: multiple choice counting, who voted for what, and
//! when the user may still edit their own poll.

use super::actions::{edited_poll_content_for_test, poll_content_for_test};
use crate::client::testing::homeserver::{OWN_USER_ID, ROOM_ID, synced_client};
use crate::client::timeline::track_live_timeline_for_test;
use crate::dto::{ChatMessageData, ChatPollData};
use matrix_sdk::ruma::RoomId;
use serde_json::{Value, json};

const CAROL: &str = "@carol:localhost";
const DAVE: &str = "@dave:localhost";

fn poll_start(sender: &str, kind: &str, max_selections: u64) -> Value {
    json!({
        "type": "org.matrix.msc3381.poll.start",
        "sender": sender,
        "event_id": "$poll",
        "origin_server_ts": 10,
        "content": {
            "org.matrix.msc1767.text": "Lunch?",
            "org.matrix.msc3381.poll.start": {
                "question": { "org.matrix.msc1767.text": "Lunch?" },
                "kind": kind,
                "max_selections": max_selections,
                "answers": [
                    { "id": "pizza", "org.matrix.msc1767.text": "Pizza" },
                    { "id": "sushi", "org.matrix.msc1767.text": "Sushi" },
                    { "id": "salad", "org.matrix.msc1767.text": "Salad" },
                ],
            },
        },
    })
}

const DISCLOSED: &str = "org.matrix.msc3381.poll.disclosed";
const UNDISCLOSED: &str = "org.matrix.msc3381.poll.undisclosed";

fn vote(event_id: &str, sender: &str, answers: &[&str], timestamp: u64) -> Value {
    json!({
        "type": "org.matrix.msc3381.poll.response",
        "sender": sender,
        "event_id": event_id,
        "origin_server_ts": timestamp,
        "content": {
            "org.matrix.msc3381.poll.response": { "answers": answers },
            "m.relates_to": { "rel_type": "m.reference", "event_id": "$poll" },
        },
    })
}

fn end(sender: &str, timestamp: u64) -> Value {
    json!({
        "type": "org.matrix.msc3381.poll.end",
        "sender": sender,
        "event_id": "$end",
        "origin_server_ts": timestamp,
        "content": {
            "org.matrix.msc1767.text": "Ended",
            "org.matrix.msc3381.poll.end": {},
            "m.relates_to": { "rel_type": "m.reference", "event_id": "$poll" },
        },
    })
}

/// The edit Element sends: the new poll in `m.new_content`.
fn poll_edit(timestamp: u64) -> Value {
    json!({
        "type": "org.matrix.msc3381.poll.start",
        "sender": OWN_USER_ID,
        "event_id": "$edit",
        "origin_server_ts": timestamp,
        "content": {
            "org.matrix.msc1767.text": "* Dinner?",
            "m.new_content": {
                "org.matrix.msc1767.text": "Dinner?",
                "org.matrix.msc3381.poll.start": {
                    "question": { "org.matrix.msc1767.text": "Dinner?" },
                    "kind": UNDISCLOSED,
                    "max_selections": 2,
                    "answers": [
                        { "id": "pizza", "org.matrix.msc1767.text": "Pizza" },
                        { "id": "ramen", "org.matrix.msc1767.text": "Ramen" },
                    ],
                },
            },
            "m.relates_to": { "rel_type": "m.replace", "event_id": "$poll" },
        },
    })
}

async fn projected_poll_message(timeline: Vec<Value>) -> ChatMessageData {
    let client = synced_client(timeline, || json!({ "chunk": [], "start": "p0" })).await;
    let Some(room) = RoomId::parse(ROOM_ID)
        .ok()
        .and_then(|room_id| client.get_room(&room_id))
    else {
        panic!("the synced room is missing");
    };
    let room_timeline = track_live_timeline_for_test(&room).await;
    room_timeline.flush_projection().await;
    let messages = room_timeline.messages.read().await;
    let Some(message) = messages
        .iter()
        .find(|message| message.event_id.as_deref() == Some("$poll"))
    else {
        panic!("the poll should be projected");
    };
    message.clone()
}

async fn projected_poll(timeline: Vec<Value>) -> ChatPollData {
    match projected_poll_message(timeline).await.poll {
        Some(poll) => poll,
        None => panic!("the message should be a poll"),
    }
}

fn voters(poll: &ChatPollData) -> Vec<(&str, Vec<(&str, bool)>)> {
    poll.answers
        .iter()
        .map(|answer| {
            (
                answer.id.as_str(),
                answer
                    .voters
                    .iter()
                    .map(|voter| (voter.user_id.as_str(), voter.is_me))
                    .collect(),
            )
        })
        .collect()
}

#[tokio::test(flavor = "current_thread")]
async fn only_the_latest_response_counts_cut_to_the_first_max_selections_answers() {
    let poll = projected_poll(vec![
        poll_start(CAROL, DISCLOSED, 2),
        vote("$carol-1", CAROL, &["salad"], 20),
        vote("$carol-2", CAROL, &["sushi", "pizza", "salad"], 21),
        vote("$dave-1", DAVE, &["pizza", "salad"], 22),
        vote("$dave-2", DAVE, &["salad"], 23),
        vote("$me", OWN_USER_ID, &["salad", "pizza"], 24),
    ])
    .await;

    assert_eq!(poll.max_selections, 2);
    assert_eq!(
        voters(&poll),
        [
            ("pizza", vec![(OWN_USER_ID, true), (CAROL, false)]),
            ("sushi", vec![(CAROL, false)]),
            ("salad", vec![(OWN_USER_ID, true), (DAVE, false)]),
        ]
    );
    let selected = poll
        .answers
        .iter()
        .filter(|answer| answer.is_selected)
        .map(|answer| answer.id.as_str())
        .collect::<Vec<_>>();
    assert_eq!(selected, ["pizza", "salad"]);
    assert_eq!(poll.total_votes, Some(3));
}

#[tokio::test(flavor = "current_thread")]
async fn an_empty_response_withdraws_the_vote() {
    let poll = projected_poll(vec![
        poll_start(CAROL, DISCLOSED, 2),
        vote("$me-1", OWN_USER_ID, &["pizza"], 20),
        vote("$me-2", OWN_USER_ID, &[], 21),
    ])
    .await;

    assert!(poll.answers.iter().all(|answer| answer.voters.is_empty()));
    assert_eq!(poll.total_votes, Some(0));
}

#[tokio::test(flavor = "current_thread")]
async fn an_undisclosed_poll_names_its_voters_only_once_ended() {
    let timeline = vec![
        poll_start(CAROL, UNDISCLOSED, 1),
        vote("$dave", DAVE, &["sushi"], 20),
    ];
    let open = projected_poll(timeline.clone()).await;
    assert!(open.hide_results_until_closed);
    assert!(!open.results_visible);
    assert!(open.answers.iter().all(|answer| answer.voters.is_empty()));

    let mut ended = timeline;
    ended.push(end(CAROL, 30));
    let ended = projected_poll(ended).await;
    assert!(ended.results_visible);
    assert_eq!(
        voters(&ended),
        [
            ("pizza", vec![]),
            ("sushi", vec![(DAVE, false)]),
            ("salad", vec![])
        ]
    );
}

#[tokio::test(flavor = "current_thread")]
async fn a_hidden_poll_sends_no_counts_only_whether_anyone_voted_and_the_own_choice() {
    for kind in [UNDISCLOSED, "org.example.poll.unknown_kind"] {
        let message = projected_poll_message(vec![
            poll_start(OWN_USER_ID, kind, 1),
            vote("$dave", DAVE, &["sushi"], 20),
            vote("$me", OWN_USER_ID, &["pizza"], 21),
        ])
        .await;
        assert!(!message.can_edit, "{kind}: votes count while hidden");
        let Some(poll) = message.poll else {
            panic!("the message should be a poll");
        };
        assert!(poll.hide_results_until_closed, "{kind}");
        assert!(!poll.results_visible, "{kind}");
        assert!(poll.has_votes, "{kind}");
        assert_eq!(poll.total_votes, None, "{kind}");
        let answers = poll
            .answers
            .iter()
            .map(|answer| {
                (
                    answer.id.as_str(),
                    answer.vote_count,
                    answer.is_selected,
                    answer.voters.len(),
                )
            })
            .collect::<Vec<_>>();
        assert_eq!(
            answers,
            [
                ("pizza", None, true, 0),
                ("sushi", None, false, 0),
                ("salad", None, false, 0)
            ],
            "{kind}"
        );
        let Ok(json) = serde_json::to_value(&poll) else {
            panic!("the poll should serialize");
        };
        assert!(json["totalVotes"].is_null(), "{kind}");
        assert!(json["answers"][1]["voteCount"].is_null(), "{kind}");
    }
}

#[tokio::test(flavor = "current_thread")]
async fn a_hidden_poll_without_votes_stays_editable() {
    let message = projected_poll_message(vec![poll_start(OWN_USER_ID, UNDISCLOSED, 1)]).await;
    assert!(message.can_edit);
    assert!(message.poll.is_some_and(|poll| !poll.has_votes));
}

#[tokio::test(flavor = "current_thread")]
async fn an_unknown_kind_shows_its_results_once_ended() {
    let poll = projected_poll(vec![
        poll_start(CAROL, "org.example.poll.unknown_kind", 1),
        vote("$dave", DAVE, &["sushi"], 20),
        end(CAROL, 30),
    ])
    .await;
    assert!(poll.results_visible);
    assert_eq!(poll.total_votes, Some(1));
    assert_eq!(poll.answers[1].vote_count, Some(1));
    assert_eq!(voters(&poll)[1], ("sushi", vec![(DAVE, false)]));
}

#[tokio::test(flavor = "current_thread")]
async fn a_disclosed_poll_names_its_voters_while_open() {
    let poll = projected_poll(vec![
        poll_start(CAROL, DISCLOSED, 1),
        vote("$dave", DAVE, &["sushi"], 20),
    ])
    .await;

    assert!(!poll.hide_results_until_closed);
    assert_eq!(voters(&poll)[1], ("sushi", vec![(DAVE, false)]));
}

#[tokio::test(flavor = "current_thread")]
async fn only_an_own_open_poll_without_votes_is_editable() {
    let own = poll_start(OWN_USER_ID, DISCLOSED, 1);
    assert!(projected_poll_message(vec![own.clone()]).await.can_edit);
    assert!(
        !projected_poll_message(vec![own.clone(), vote("$dave", DAVE, &["sushi"], 20)])
            .await
            .can_edit
    );
    assert!(
        !projected_poll_message(vec![
            poll_start(OWN_USER_ID, UNDISCLOSED, 1),
            vote("$dave", DAVE, &["sushi"], 20)
        ])
        .await
        .can_edit,
        "votes count even while the results are hidden"
    );
    assert!(
        !projected_poll_message(vec![own, end(OWN_USER_ID, 20)])
            .await
            .can_edit
    );
    assert!(
        !projected_poll_message(vec![poll_start(CAROL, DISCLOSED, 1)])
            .await
            .can_edit
    );
}

#[tokio::test(flavor = "current_thread")]
async fn the_timeline_shows_the_edited_poll() {
    let message =
        projected_poll_message(vec![poll_start(OWN_USER_ID, DISCLOSED, 1), poll_edit(20)]).await;

    assert!(message.is_edited);
    let Some(poll) = message.poll else {
        panic!("the edited message should still be a poll");
    };
    assert_eq!(poll.question, "Dinner?");
    let answers = poll
        .answers
        .iter()
        .map(|answer| (answer.id.as_str(), answer.text.as_str()))
        .collect::<Vec<_>>();
    assert_eq!(answers, [("pizza", "Pizza"), ("ramen", "Ramen")]);
    assert_eq!(poll.max_selections, 2);
    assert!(poll.hide_results_until_closed);
}

#[tokio::test(flavor = "current_thread")]
async fn an_edit_sent_before_the_end_applies_even_when_it_arrives_after_it() {
    let message = projected_poll_message(vec![
        poll_start(OWN_USER_ID, DISCLOSED, 1),
        end(OWN_USER_ID, 30),
        poll_edit(25),
    ])
    .await;

    assert!(message.is_edited);
    let Some(poll) = message.poll else {
        panic!("the edited message should still be a poll");
    };
    assert!(poll.is_closed);
    assert_eq!(poll.question, "Dinner?");
    let answers = poll
        .answers
        .iter()
        .map(|answer| answer.id.as_str())
        .collect::<Vec<_>>();
    assert_eq!(answers, ["pizza", "ramen"]);
    assert_eq!(poll.max_selections, 2);
}

#[tokio::test(flavor = "current_thread")]
async fn an_edit_sent_after_the_end_is_ignored_whichever_arrives_first() {
    for edit_arrives_first in [false, true] {
        let mut timeline = vec![
            poll_start(OWN_USER_ID, DISCLOSED, 1),
            vote("$dave", DAVE, &["sushi"], 20),
        ];
        if edit_arrives_first {
            timeline.extend([poll_edit(35), end(OWN_USER_ID, 30)]);
        } else {
            timeline.extend([end(OWN_USER_ID, 30), poll_edit(35)]);
        }
        let message = projected_poll_message(timeline).await;

        assert!(!message.is_edited, "edit first: {edit_arrives_first}");
        let Some(poll) = message.poll else {
            panic!("the message should still be a poll");
        };
        assert_eq!(poll.question, "Lunch?", "edit first: {edit_arrives_first}");
        assert_eq!(poll.answers.len(), 3);
        assert_eq!(poll.answers[1].vote_count, Some(1));
    }
}

#[test]
fn max_selections_is_clamped_to_the_answers() {
    let answers = || vec!["A".to_owned(), " ".to_owned(), "B".to_owned()];
    for (requested, expected) in [(0, 1), (1, 1), (2, 2), (5, 2)] {
        let poll = match poll_content_for_test("Q", answers(), false, requested) {
            Ok(poll) => poll,
            Err(error) => panic!("the poll should be valid: {}", error.message),
        };
        assert_eq!(u64::from(poll.max_selections), expected);
        assert_eq!(poll.answers.len(), 2);
    }
}

#[test]
fn an_edit_keeps_the_ids_of_unchanged_answers_only() {
    let original = vec![
        ("a".to_owned(), "Pizza".to_owned()),
        ("b".to_owned(), "Sushi".to_owned()),
    ];
    let edited = vec!["Sushi".to_owned(), "Ramen".to_owned(), "Pizza".to_owned()];
    let poll = match edited_poll_content_for_test(original, edited) {
        Ok(poll) => poll,
        Err(error) => panic!("the edit should be valid: {}", error.message),
    };
    let ids = poll
        .answers
        .iter()
        .map(|answer| answer.id.as_str())
        .collect::<Vec<_>>();
    assert_eq!(ids[0], "b");
    assert_eq!(ids[2], "a");
    assert!(ids[1].starts_with("meteor-answer-") && !["a", "b"].contains(&ids[1]));
}
