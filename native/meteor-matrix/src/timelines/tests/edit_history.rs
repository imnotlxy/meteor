//! A message's edit history, from what the server holds of it.

use super::{Chat, Writer, must, room};
use crate::crypto::test_server::{ALICE, BOB};
use meteor_dto::{MessageEditHistoryData, MessageVersionData};
use meteor_net::testing::Route;
use ruma::OwnedEventId;
use serde_json::{Value, json};

const ORIGINAL_ID: &str = "$original";
const MALLORY: &str = "@mallory:localhost";

fn original(content: Value) -> Value {
    json!({
        "type": "m.room.message",
        "sender": ALICE,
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

/// Serves `original` on `/event` and the relation `pages` on `/relations`,
/// each page but the last pointing at the next by index.
fn serve(chat: &Chat, original: Value, pages: Vec<Vec<Value>>) {
    chat.answer(move |line, _| {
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
    });
}

async fn room_with(original: Value, pages: Vec<Vec<Value>>) -> Chat {
    let chat = Chat::start("edit-history", false).await;
    serve(&chat, original, pages);
    chat
}

fn event_id(event_id: &str) -> OwnedEventId {
    must(OwnedEventId::try_from(event_id))
}

async fn history(chat: &Chat) -> MessageEditHistoryData {
    history_showing(chat, None).await
}

async fn history_showing(chat: &Chat, shown: Option<&str>) -> MessageEditHistoryData {
    let shown = shown.map(event_id);
    must(
        chat.session
            .timelines
            .message_edit_history(room(), &event_id(ORIGINAL_ID), shown.as_deref())
            .await,
    )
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn versions_are_newest_first_across_pages_with_the_original_last() {
    let chat = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![
            vec![
                edit("$edit3", ALICE, "third", 4_000),
                edit("$edit2", ALICE, "second", 3_000),
            ],
            vec![edit("$edit1", ALICE, "edited once", 2_000)],
        ],
    )
    .await;

    let history = history(&chat).await;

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
            document: None,
            is_unable_to_decrypt: false,
            is_current: false,
        })
    );
    assert_eq!(
        history.versions.last().map(|v| v.timestamp_millis),
        Some(1_000)
    );
    let relation_requests = chat.requests_with("/relations/");
    assert_eq!(relation_requests.len(), 2);
    assert!(
        relation_requests
            .iter()
            .all(|(line, _)| line.contains("/m.replace"))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn edits_by_anyone_but_the_sender_are_ignored() {
    let chat = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            edit("$spoofed", MALLORY, "spoofed", 5_000),
            encrypted_edit("$spoofedEncrypted", MALLORY, 4_500),
            edit("$edit1", ALICE, "mine", 2_000),
        ]],
    )
    .await;

    let history = history(&chat).await;

    assert_eq!(bodies(&history), ["mine", "first"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn undecryptable_edits_are_kept_as_placeholders() {
    let chat = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            encrypted_edit("$encrypted", ALICE, 3_000),
            edit("$edit1", ALICE, "mine", 2_000),
        ]],
    )
    .await;

    let history = history(&chat).await;

    assert_eq!(
        history.versions.first(),
        Some(&MessageVersionData {
            event_id: "$encrypted".to_owned(),
            timestamp_millis: 3_000,
            body: String::new(),
            formatted_body: None,
            document: None,
            is_unable_to_decrypt: true,
            is_current: false,
        })
    );
    assert_eq!(bodies(&history), ["", "mine", "first"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_original_loses_its_reply_fallback_and_unsafe_html() {
    let chat = room_with(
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

    let history = history(&chat).await;

    assert_eq!(history.versions.len(), 1);
    let original = &history.versions[0];
    assert_eq!(original.body, "answer");
    assert_eq!(original.formatted_body.as_deref(), Some("<b>answer</b>"));
}

/// A reply need not start with the quote older clients put there.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_original_of_a_reply_keeps_a_first_line_that_quotes_no_user() {
    let body = "> <button> is the tag I mean\nkeep this line";
    let chat = room_with(
        original(json!({
            "msgtype": "m.text",
            "body": body,
            "m.relates_to": { "m.in_reply_to": { "event_id": "$quoted" } },
        })),
        vec![Vec::new()],
    )
    .await;

    assert_eq!(bodies(&history(&chat).await), [body]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn media_versions_show_their_caption() {
    let chat = room_with(
        original(json!({
            "msgtype": "m.image",
            "body": "cat.png",
            "url": "mxc://localhost/cat",
        })),
        vec![vec![json!({
            "type": "m.room.message",
            "sender": ALICE,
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

    let history = history(&chat).await;

    assert_eq!(bodies(&history), ["a cat", ""]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn edits_are_ordered_by_timestamp_not_by_server_order() {
    let chat = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            edit("$middle", ALICE, "middle", 3_000),
            edit("$oldest", ALICE, "oldest", 2_000),
            edit("$newest", ALICE, "newest", 4_000),
        ]],
    )
    .await;

    let history = history(&chat).await;

    assert_eq!(bodies(&history), ["newest", "middle", "oldest", "first"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_shown_edit_is_current_wherever_it_sorts() {
    let chat = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            edit("$later", ALICE, "later clock", 5_000),
            edit("$applied", ALICE, "applied", 3_000),
        ]],
    )
    .await;

    let history = history_showing(&chat, Some("$applied")).await;

    assert_eq!(bodies(&history), ["later clock", "applied", "first"]);
    assert_eq!(current_ids(&history), ["$applied"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn no_version_is_current_while_the_shown_edit_is_a_local_echo() {
    let chat = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![edit("$edit1", ALICE, "sent", 2_000)]],
    )
    .await;

    let history = history_showing(&chat, None).await;

    assert!(current_ids(&history).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_undecryptable_edit_is_never_current() {
    let chat = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            encrypted_edit("$encrypted", ALICE, 3_000),
            edit("$edit1", ALICE, "mine", 2_000),
        ]],
    )
    .await;

    let history = history_showing(&chat, Some("$encrypted")).await;

    assert_eq!(bodies(&history), ["", "mine", "first"]);
    assert!(current_ids(&history).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn edits_of_an_edit_are_ignored() {
    let chat = room_with(
        original(json!({
            "msgtype": "m.text",
            "body": "* first",
            "m.new_content": { "msgtype": "m.text", "body": "first" },
            "m.relates_to": { "rel_type": "m.replace", "event_id": "$earlier" },
        })),
        vec![vec![
            edit("$edit1", ALICE, "edited edit", 2_000),
            encrypted_edit("$encrypted", ALICE, 3_000),
        ]],
    )
    .await;

    let history = history(&chat).await;

    assert_eq!(history.versions.len(), 1);
    assert_eq!(history.versions[0].event_id, ORIGINAL_ID);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn edits_of_another_type_or_target_are_ignored() {
    let mut sticker = edit("$sticker", ALICE, "sticker", 3_000);
    sticker["type"] = json!("m.sticker");
    let mut elsewhere = encrypted_edit("$elsewhere", ALICE, 4_000);
    elsewhere["content"]["m.relates_to"]["event_id"] = json!("$other");
    let chat = room_with(
        original(json!({ "msgtype": "m.text", "body": "first" })),
        vec![vec![
            sticker,
            elsewhere,
            edit("$edit1", ALICE, "mine", 2_000),
        ]],
    )
    .await;

    let history = history(&chat).await;

    assert_eq!(bodies(&history), ["mine", "first"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn plaintext_edits_of_an_encrypted_original_are_ignored() {
    let chat = Chat::start("edit-injected", true).await;
    let bob = Writer::new(&chat).await;
    bob.device.send_room_key(ALICE, room()).await;
    let plain = |body: &str| json!({ "msgtype": "m.text", "body": body });
    let (original, _) = bob.encrypted(ORIGINAL_ID, plain("first"), 1_000).await;
    let replacing = json!({
        "msgtype": "m.text",
        "body": "* mine",
        "m.new_content": plain("mine"),
        "m.relates_to": { "rel_type": "m.replace", "event_id": ORIGINAL_ID },
    });
    let (encrypted, _) = bob.encrypted("$encrypted", replacing, 2_000).await;
    let target = chat.open().await;
    chat.say(vec![original.clone()]).await;
    chat.until_bodies(&target, &["first"]).await;
    serve(
        &chat,
        original,
        vec![vec![edit("$plaintext", BOB, "injected", 3_000), encrypted]],
    );

    let history = history_showing(&chat, Some("$encrypted")).await;

    assert_eq!(bodies(&history), ["mine", "first"]);
    assert_eq!(current_ids(&history), ["$encrypted"]);
}

fn edit_with_html(event_id: &str, body: &str, html: &str, timestamp: u64) -> Value {
    let mut event = edit(event_id, ALICE, body, timestamp);
    event["content"]["m.new_content"]["format"] = json!("org.matrix.custom.html");
    event["content"]["m.new_content"]["formatted_body"] = json!(html);
    event
}

/// The HTML of [shown_edit] in the timeline and in the history.
async fn shown_html(body: &str, html: &str) -> (Option<String>, Option<String>) {
    let (shown, version) = shown_edit(body, html).await;
    let shown = shown["formattedBody"].as_str().map(str::to_owned);
    (shown, version.formatted_body)
}

/// The edited [ORIGINAL_ID] as the timeline shows it, next to the newest
/// version in its edit history, for an edit with the given body and HTML.
async fn shown_edit(body: &str, html: &str) -> (Value, MessageVersionData) {
    let original = original(json!({ "msgtype": "m.text", "body": "old" }));
    let edit = edit_with_html("$edit", body, html, 2_000);
    let chat = Chat::start("edit-html", false).await;
    chat.say(vec![original.clone(), edit.clone()]).await;
    serve(&chat, original, vec![vec![edit]]);
    let target = chat.open().await;
    chat.until_shown(&target, |shown| {
        shown.len() == 1 && shown[0]["isEdited"] == true
    })
    .await;
    let shown = chat.shown(&target)[0].clone();

    let mut history = history(&chat).await;
    (shown, history.versions.swap_remove(0))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_nested_too_deep_with_a_spoiler_shows_no_body_in_the_timeline_or_the_history() {
    let html = format!(
        "{}<span data-mx-spoiler>the butler did it</span>",
        "<blockquote>".repeat(13_000)
    );

    let (timeline, history) = shown_edit("the butler did it", &html).await;

    assert_eq!(timeline["body"], "[Spoiler]");
    assert_eq!(timeline["formattedBody"], Value::Null);
    assert_eq!(history.body, "[Spoiler]");
    assert_eq!(history.formatted_body, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_nested_too_deep_without_a_spoiler_shows_its_body() {
    let (timeline, history) = shown_edit("plain", &"<blockquote>".repeat(13_000)).await;

    assert_eq!(timeline["body"], "plain");
    assert_eq!(history.body, "plain");
    assert_eq!(history.formatted_body, None);
}
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_plain_edit_reads_as_plain_text_in_the_timeline_and_the_history() {
    let (timeline, history) = shown_html("a  < b", "a  &lt; b").await;

    assert_eq!(timeline, None);
    assert_eq!(history, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_formatted_edit_keeps_its_html_in_the_timeline_and_the_history() {
    let (timeline, history) = shown_html("bold", "<b>bold</b>").await;

    assert_eq!(timeline.as_deref(), Some("<b>bold</b>"));
    assert_eq!(history.as_deref(), Some("<b>bold</b>"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_source_of_a_script_does_not_pass_for_a_plain_edit() {
    let (timeline, history) = shown_html("alert(1)", "<script>alert(1)</script>").await;

    assert_eq!(timeline.as_deref(), Some(""));
    assert_eq!(history.as_deref(), Some(""));
}
