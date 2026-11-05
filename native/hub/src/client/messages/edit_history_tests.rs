use super::edit_history::{edit_history, history_of};
use crate::client::testing::homeserver::{
    OWN_USER_ID, ROOM_ID, Requests, Route, routed_client_with_room,
};
use crate::client::timeline::track_live_timeline_for_test;
use crate::dto::{MessageEditHistoryData, MessageVersionData};
use crate::error::HubResult;
use matrix_sdk::{
    Room,
    deserialized_responses::{
        AlgorithmInfo, DecryptedRoomEvent, EncryptionInfo, TimelineEvent, VerificationState,
    },
    ruma::{EventId, OwnedEventId, RoomId, serde::Raw},
};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::sync::Arc;

const ORIGINAL_ID: &str = "$original";
const MALLORY: &str = "@mallory:localhost";

fn original(content: Value) -> Value {
    json!({
        "type": "m.room.message",
        "sender": OWN_USER_ID,
        "event_id": ORIGINAL_ID,
        "origin_server_ts": 1_000,
        "content": content,
    })
}

fn edit(event_id: &str, sender: &str, body: &str, timestamp: u64) -> Value {
    json!({
        "type": "m.room.message",
        "sender": sender,
        "event_id": event_id,
        "origin_server_ts": timestamp,
        "content": {
            "msgtype": "m.text",
            "body": format!("* {body}"),
            "m.new_content": { "msgtype": "m.text", "body": body },
            "m.relates_to": { "rel_type": "m.replace", "event_id": ORIGINAL_ID },
        },
    })
}

fn encrypted_edit(event_id: &str, sender: &str, timestamp: u64) -> Value {
    json!({
        "type": "m.room.encrypted",
        "sender": sender,
        "event_id": event_id,
        "origin_server_ts": timestamp,
        "content": {
            "algorithm": "m.megolm.v1.aes-sha2",
            "ciphertext": "AwgAEnAa",
            "sender_key": "SENDERKEY",
            "device_id": "OTHERDEVICE",
            "session_id": "unknownsession",
            "m.relates_to": { "rel_type": "m.replace", "event_id": ORIGINAL_ID },
        },
    })
}

/// A homeserver that serves [original] on `/event` and the relation `pages`
/// on `/relations`, each page but the last pointing at the next by index.
async fn room_with(original: Value, pages: Vec<Vec<Value>>) -> (Room, Requests) {
    room_showing(original, Vec::new(), pages).await
}

/// [room_with], with `timeline` already synced into the room.
async fn room_showing(
    original: Value,
    timeline: Vec<Value>,
    pages: Vec<Vec<Value>>,
) -> (Room, Requests) {
    let routes = move |line: &str| {
        if line.starts_with("GET") && line.contains("/event/") {
            return Some(Route::ok(original.clone()));
        }
        if !(line.starts_with("GET") && line.contains("/relations/")) {
            return None;
        }
        let index = pages
            .iter()
            .enumerate()
            .skip(1)
            .find(|(index, _)| line.contains(&format!("from=page{index}")))
            .map_or(0, |(index, _)| index);
        let mut body = json!({ "chunk": pages[index] });
        if index + 1 < pages.len() {
            body["next_batch"] = json!(format!("page{}", index + 1));
        }
        Some(Route::ok(body))
    };
    let (client, requests) =
        routed_client_with_room(timeline, Vec::new(), Vec::new(), routes).await;
    match RoomId::parse(ROOM_ID)
        .ok()
        .and_then(|room_id| client.get_room(&room_id))
    {
        Some(room) => (room, requests),
        None => panic!("the synced room is missing"),
    }
}

fn event_id(event_id: &str) -> OwnedEventId {
    match EventId::parse(event_id) {
        Ok(event_id) => event_id,
        Err(error) => panic!("invalid event id: {error}"),
    }
}

async fn history(room: &Room) -> HubResult<MessageEditHistoryData> {
    history_showing(room, None).await
}

async fn history_showing(
    room: &Room,
    shown_edit_event_id: Option<&str>,
) -> HubResult<MessageEditHistoryData> {
    let shown = shown_edit_event_id.map(event_id);
    edit_history(room, &event_id(ORIGINAL_ID), shown.as_deref()).await
}

fn current_ids(history: &MessageEditHistoryData) -> Vec<&str> {
    history
        .versions
        .iter()
        .filter(|version| version.is_current)
        .map(|version| version.event_id.as_str())
        .collect()
}

fn bodies(history: &MessageEditHistoryData) -> Vec<&str> {
    history
        .versions
        .iter()
        .map(|version| version.body.as_str())
        .collect()
}

#[tokio::test]
async fn versions_are_newest_first_across_pages_with_the_original_last() -> HubResult<()> {
    let (room, requests) = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![
            vec![
                edit("$edit3", OWN_USER_ID, "third", 4_000),
                edit("$edit2", OWN_USER_ID, "second", 3_000),
            ],
            vec![edit("$edit1", OWN_USER_ID, "edited once", 2_000)],
        ],
    )
    .await;

    let history = history(&room).await?;

    assert_eq!(
        bodies(&history),
        ["third", "second", "edited once", "first"]
    );
    assert_eq!(
        history.versions.first(),
        Some(&MessageVersionData {
            event_id: "$edit3".to_owned(),
            timestamp_millis: 4_000,
            body: "third".to_owned(),
            formatted_body: None,
            is_unable_to_decrypt: false,
            is_current: false,
        })
    );
    assert_eq!(
        history.versions.last().map(|v| v.timestamp_millis),
        Some(1_000)
    );
    let relation_requests = requests
        .beyond_sync()
        .into_iter()
        .filter(|line| line.contains("/relations/"))
        .collect::<Vec<_>>();
    assert_eq!(relation_requests.len(), 2);
    assert!(
        relation_requests
            .iter()
            .all(|line| line.contains("/m.replace"))
    );
    Ok(())
}

#[tokio::test]
async fn edits_by_anyone_but_the_sender_are_ignored() -> HubResult<()> {
    let (room, _) = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            edit("$spoofed", MALLORY, "spoofed", 5_000),
            encrypted_edit("$spoofedEncrypted", MALLORY, 4_500),
            edit("$edit1", OWN_USER_ID, "mine", 2_000),
        ]],
    )
    .await;

    let history = history(&room).await?;

    assert_eq!(bodies(&history), ["mine", "first"]);
    Ok(())
}

#[tokio::test]
async fn undecryptable_edits_are_kept_as_placeholders() -> HubResult<()> {
    let (room, _) = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            encrypted_edit("$encrypted", OWN_USER_ID, 3_000),
            edit("$edit1", OWN_USER_ID, "mine", 2_000),
        ]],
    )
    .await;

    let history = history(&room).await?;

    assert_eq!(
        history.versions.first(),
        Some(&MessageVersionData {
            event_id: "$encrypted".to_owned(),
            timestamp_millis: 3_000,
            body: String::new(),
            formatted_body: None,
            is_unable_to_decrypt: true,
            is_current: false,
        })
    );
    assert_eq!(bodies(&history), ["", "mine", "first"]);
    Ok(())
}

#[tokio::test]
async fn the_original_loses_its_reply_fallback_and_unsafe_html() -> HubResult<()> {
    let (room, _) = room_with(
        original(json!({
            "msgtype": "m.text",
            "body": "> <@other:localhost> quoted\n\nanswer",
            "format": "org.matrix.custom.html",
            "formatted_body": "<mx-reply><blockquote>quoted</blockquote></mx-reply><b>answer</b><script>x</script>",
            "m.relates_to": { "m.in_reply_to": { "event_id": "$quoted" } },
        })),
        vec![Vec::new()],
    )
    .await;

    let history = history(&room).await?;

    assert_eq!(history.versions.len(), 1);
    let original = &history.versions[0];
    assert_eq!(original.body, "answer");
    assert_eq!(original.formatted_body.as_deref(), Some("<b>answer</b>"));
    Ok(())
}

#[tokio::test]
async fn media_versions_show_their_caption() -> HubResult<()> {
    let (room, _) = room_with(
        original(json!({
            "msgtype": "m.image",
            "body": "cat.png",
            "url": "mxc://localhost/cat",
        })),
        vec![vec![json!({
            "type": "m.room.message",
            "sender": OWN_USER_ID,
            "event_id": "$caption",
            "origin_server_ts": 2_000,
            "content": {
                "msgtype": "m.image",
                "body": "* a cat",
                "url": "mxc://localhost/cat",
                "m.new_content": {
                    "msgtype": "m.image",
                    "body": "a cat",
                    "filename": "cat.png",
                    "url": "mxc://localhost/cat",
                },
                "m.relates_to": { "rel_type": "m.replace", "event_id": ORIGINAL_ID },
            },
        })]],
    )
    .await;

    let history = history(&room).await?;

    assert_eq!(bodies(&history), ["a cat", ""]);
    Ok(())
}

#[tokio::test]
async fn edits_are_ordered_by_timestamp_not_by_server_order() -> HubResult<()> {
    let (room, _) = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            edit("$middle", OWN_USER_ID, "middle", 3_000),
            edit("$oldest", OWN_USER_ID, "oldest", 2_000),
            edit("$newest", OWN_USER_ID, "newest", 4_000),
        ]],
    )
    .await;

    let history = history(&room).await?;

    assert_eq!(bodies(&history), ["newest", "middle", "oldest", "first"]);
    Ok(())
}

#[tokio::test]
async fn the_shown_edit_is_current_wherever_it_sorts() -> HubResult<()> {
    let (room, _) = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            edit("$later", OWN_USER_ID, "later clock", 5_000),
            edit("$applied", OWN_USER_ID, "applied", 3_000),
        ]],
    )
    .await;

    let history = history_showing(&room, Some("$applied")).await?;

    assert_eq!(bodies(&history), ["later clock", "applied", "first"]);
    assert_eq!(current_ids(&history), ["$applied"]);
    Ok(())
}

#[tokio::test]
async fn no_version_is_current_while_the_shown_edit_is_a_local_echo() -> HubResult<()> {
    let (room, _) = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![edit("$edit1", OWN_USER_ID, "sent", 2_000)]],
    )
    .await;

    let history = history_showing(&room, None).await?;

    assert!(current_ids(&history).is_empty());
    Ok(())
}

#[tokio::test]
async fn an_undecryptable_edit_is_never_current() -> HubResult<()> {
    let (room, _) = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            encrypted_edit("$encrypted", OWN_USER_ID, 3_000),
            edit("$edit1", OWN_USER_ID, "mine", 2_000),
        ]],
    )
    .await;

    let history = history_showing(&room, Some("$encrypted")).await?;

    assert_eq!(bodies(&history), ["", "mine", "first"]);
    assert!(current_ids(&history).is_empty());
    Ok(())
}

#[tokio::test]
async fn edits_of_an_edit_are_ignored() -> HubResult<()> {
    let (room, _) = room_with(
        original(json!({
            "msgtype": "m.text",
            "body": "* first",
            "m.new_content": { "msgtype": "m.text", "body": "first" },
            "m.relates_to": { "rel_type": "m.replace", "event_id": "$earlier" },
        })),
        vec![vec![
            edit("$edit1", OWN_USER_ID, "edited edit", 2_000),
            encrypted_edit("$encrypted", OWN_USER_ID, 3_000),
        ]],
    )
    .await;

    let history = history(&room).await?;

    assert_eq!(history.versions.len(), 1);
    assert_eq!(history.versions[0].event_id, ORIGINAL_ID);
    Ok(())
}

#[tokio::test]
async fn edits_of_another_type_or_target_are_ignored() -> HubResult<()> {
    let mut sticker = edit("$sticker", OWN_USER_ID, "sticker", 3_000);
    sticker["type"] = json!("m.sticker");
    let mut elsewhere = encrypted_edit("$elsewhere", OWN_USER_ID, 4_000);
    elsewhere["content"]["m.relates_to"]["event_id"] = json!("$other");
    let (room, _) = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            sticker,
            elsewhere,
            edit("$edit1", OWN_USER_ID, "mine", 2_000),
        ]],
    )
    .await;

    let history = history(&room).await?;

    assert_eq!(bodies(&history), ["mine", "first"]);
    Ok(())
}

fn encryption_info() -> Arc<EncryptionInfo> {
    Arc::new(EncryptionInfo {
        sender: match OWN_USER_ID.try_into() {
            Ok(user_id) => user_id,
            Err(error) => panic!("invalid user id: {error}"),
        },
        sender_device: None,
        forwarder: None,
        algorithm_info: AlgorithmInfo::MegolmV1AesSha2 {
            curve25519_key: "SENDERKEY".to_owned(),
            sender_claimed_keys: BTreeMap::new(),
            session_id: Some("session".to_owned()),
        },
        verification_state: VerificationState::Verified,
    })
}

fn decrypted(event: Value) -> TimelineEvent {
    let mut event = event;
    event["room_id"] = json!(ROOM_ID);
    match Raw::from_json_string(event.to_string()) {
        Ok(event) => TimelineEvent::from_decrypted(
            DecryptedRoomEvent {
                event,
                encryption_info: encryption_info(),
                unsigned_encryption_info: None,
            },
            None,
        ),
        Err(error) => panic!("invalid event: {error}"),
    }
}

fn plaintext(event: Value) -> TimelineEvent {
    match Raw::from_json_string(event.to_string()) {
        Ok(event) => TimelineEvent::from_plaintext(event),
        Err(error) => panic!("invalid event: {error}"),
    }
}

#[test]
fn plaintext_edits_of_an_encrypted_original_are_ignored() -> HubResult<()> {
    let history = history_of(
        &decrypted(original(json!({ "msgtype": "m.text", "body": "first" }))),
        &event_id(ORIGINAL_ID),
        vec![
            plaintext(edit("$plaintext", OWN_USER_ID, "injected", 3_000)),
            decrypted(edit("$encrypted", OWN_USER_ID, "mine", 2_000)),
        ],
        Some(&event_id("$encrypted")),
    )?;

    assert_eq!(bodies(&history), ["mine", "first"]);
    assert_eq!(current_ids(&history), ["$encrypted"]);
    Ok(())
}

fn edit_with_html(event_id: &str, body: &str, html: &str, timestamp: u64) -> Value {
    let mut event = edit(event_id, OWN_USER_ID, body, timestamp);
    event["content"]["m.new_content"]["format"] = json!("org.matrix.custom.html");
    event["content"]["m.new_content"]["formatted_body"] = json!(html);
    event
}

/// What the timeline shows for the edited [ORIGINAL_ID], next to the newest
/// version in its edit history, for an edit with the given body and HTML.
async fn shown_html(body: &str, html: &str) -> HubResult<(Option<String>, Option<String>)> {
    let original = original(json!({ "msgtype": "m.text", "body": "old" }));
    let edit = edit_with_html("$edit", body, html, 2_000);
    let events = vec![original.clone(), edit.clone()];
    let (room, _) = room_showing(original, events, vec![vec![edit]]).await;

    let room_timeline = track_live_timeline_for_test(&room).await;
    room_timeline.flush_projection().await;
    let messages = room_timeline.messages.read().await;
    let Some(message) = messages
        .iter()
        .find(|message| message.event_id.as_deref() == Some(ORIGINAL_ID))
    else {
        panic!("the message should be projected");
    };
    assert!(message.is_edited);

    let history = history(&room).await?;
    Ok((
        message.formatted_body.clone(),
        history.versions[0].formatted_body.clone(),
    ))
}

#[tokio::test]
async fn a_plain_edit_reads_as_plain_text_in_the_timeline_and_the_history() -> HubResult<()> {
    let (timeline, history) = shown_html("a  < b", "a  &lt; b").await?;

    assert_eq!(timeline, None);
    assert_eq!(history, None);
    Ok(())
}

#[tokio::test]
async fn a_formatted_edit_keeps_its_html_in_the_timeline_and_the_history() -> HubResult<()> {
    let (timeline, history) = shown_html("bold", "<b>bold</b>").await?;

    assert_eq!(timeline.as_deref(), Some("<b>bold</b>"));
    assert_eq!(history.as_deref(), Some("<b>bold</b>"));
    Ok(())
}

#[tokio::test]
async fn the_source_of_a_script_does_not_pass_for_a_plain_edit() -> HubResult<()> {
    let (timeline, history) = shown_html("alert(1)", "<script>alert(1)</script>").await?;

    assert_eq!(timeline.as_deref(), Some(""));
    assert_eq!(history.as_deref(), Some(""));
    Ok(())
}
