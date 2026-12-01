//! What a row shows of the room's last events.

use super::{
    BOB, Fixture, ME, ROOM, TestResult, edit_by, encrypted, encrypted_relation, event, in_thread,
    joined_room, member, redaction, room_id, rules_with_display_name, state_event, text, text_by,
    update,
};
use meteor_store::SendKind;
use ruma::OwnedTransactionId;
use serde_json::{Value, json};
use std::collections::BTreeSet;

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_latest_event_keeps_its_event_id() -> TestResult {
    let fixture = Fixture::new("latest").await?;
    fixture
        .joined(ROOM, vec![text("$a", "one"), text("$b", "two")])
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$b"));
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("two"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_edits_by_the_original_sender_change_the_preview() -> TestResult {
    let fixture = Fixture::new("foreign-edit").await?;
    fixture
        .joined(
            ROOM,
            vec![
                text("$a", "one"),
                edit_by("@mallory:localhost", "$e", "$a", "forged"),
            ],
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    fixture
        .sync_room(ROOM, update(vec![edit_by(BOB, "$e2", "$a", "uno")]))
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("uno"));
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$a"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_sender_is_known_without_asking_the_server_for_members() -> TestResult {
    let fixture = Fixture::new("sender").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["lastMessage"]["senderId"], json!(BOB));
    assert_eq!(row["lastMessage"]["senderName"], json!("Bob"));
    assert_eq!(row["lastMessage"]["isOwnMessage"], json!(false));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_events_whose_push_actions_highlight_are_mentions() -> TestResult {
    let fixture = Fixture::new("mention").await?;
    fixture
        .global_data("m.push_rules", rules_with_display_name())
        .await?;
    fixture.joined(ROOM, vec![text("$a", "hello")]).await?;
    assert_eq!(fixture.row(ROOM)?["lastMessage"]["isMention"], json!(false));
    fixture
        .sync_room(ROOM, update(vec![text("$b", "Me: hello")]))
        .await?;
    assert_eq!(fixture.row(ROOM)?["lastMessage"]["isMention"], json!(true));
    Ok(())
}

fn hidden(id: &str) -> Value {
    event(
        BOB,
        id,
        "m.room.message",
        json!({ "msgtype": "org.example.hidden", "body": "hidden" }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn hidden_events_leave_the_preview_to_the_message_before() -> TestResult {
    let fixture = Fixture::new("hidden").await?;
    fixture
        .joined(ROOM, vec![text("$a", "one"), hidden("$h")])
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn thread_replies_and_their_edits_leave_the_preview_to_the_main_timeline() -> TestResult {
    let fixture = Fixture::new("thread").await?;
    fixture
        .joined(
            ROOM,
            vec![
                text("$root", "root"),
                in_thread("$reply", "$root", "reply"),
                edit_by(BOB, "$edit", "$reply", "still in a thread"),
            ],
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("root"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn state_events_show_as_system_lines() -> TestResult {
    let fixture = Fixture::new("system").await?;
    let mut joined = member("@carol:localhost", "join", Some("Carol"));
    joined["event_id"] = json!("$join");
    fixture.joined(ROOM, vec![joined]).await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["lastMessage"]["isSystem"], json!(true));
    assert_eq!(row["lastMessage"]["eventId"], json!("$join"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_without_its_original_stands_in_without_its_content() -> TestResult {
    let fixture = Fixture::new("orphan-edit").await?;
    let mut entry = joined_room(vec![edit_by(BOB, "$e", "$gone", "secret words")]);
    entry["limited"] = json!(true);
    entry["prev_batch"] = json!("older");
    fixture.sync_room(ROOM, entry).await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["lastMessage"]["isReplacement"], json!(true));
    assert_eq!(row["lastMessage"]["eventId"], json!("$gone"));
    assert_eq!(row["lastMessage"]["preview"]["type"], json!("message"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_without_its_original_leaves_an_older_message_shown() -> TestResult {
    let fixture = Fixture::new("orphan-older").await?;
    fixture
        .joined(
            ROOM,
            vec![text("$a", "one"), edit_by(BOB, "$e", "$gone", "words")],
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn edits_of_a_hidden_or_deleted_original_do_not_stand_in() -> TestResult {
    let fixture = Fixture::new("hidden-original").await?;
    fixture
        .joined(
            ROOM,
            vec![
                text("$first", "first"),
                hidden("$h"),
                edit_by(BOB, "$e1", "$h", "words"),
                text("$deleted", "soon gone"),
                redaction("$r", "$deleted"),
                edit_by(BOB, "$e2", "$deleted", "words"),
            ],
        )
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$first"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_edit_gives_the_message_its_words_back() -> TestResult {
    let fixture = Fixture::new("edit-taken-back").await?;
    fixture
        .joined(
            ROOM,
            vec![
                text("$a", "one"),
                edit_by(BOB, "$edit", "$a", "uno"),
                redaction("$r", "$edit"),
            ],
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_gives_the_preview_to_the_message_before() -> TestResult {
    let fixture = Fixture::new("redaction").await?;
    fixture
        .joined(
            ROOM,
            vec![text("$a", "one"), text("$b", "two"), redaction("$r", "$b")],
        )
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$a"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_undecrypted_message_shows_until_it_decrypts() -> TestResult {
    let fixture = Fixture::new("undecrypted").await?;
    fixture
        .sync_room(ROOM, joined_room(vec![encrypted("$a")]))
        .await?;
    assert_eq!(
        fixture.row(ROOM)?["lastMessage"]["preview"]["type"],
        json!("unableToDecrypt")
    );
    fixture
        .decrypt(
            ROOM,
            "$a",
            "m.room.message",
            json!({ "msgtype": "m.text", "body": "clear" }),
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("clear"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_hold_nobody_saw_through_is_set_right_by_the_next_publish() -> TestResult {
    let fixture = Fixture::new("hold-end").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    let holds = fixture
        .sync_room_held(ROOM, update(vec![encrypted("$b")]))
        .await?;
    let rooms = BTreeSet::from([room_id(ROOM)]);
    fixture.model.refresh(rooms).await?;
    let last_message = |row: Value| row["lastMessage"].clone();
    assert_eq!(last_message(fixture.row(ROOM)?)["awaitsKey"], json!(true));

    drop(holds);
    fixture.model.refresh(BTreeSet::new()).await?;

    let told = last_message(fixture.row(ROOM)?);
    assert_eq!(told["preview"]["type"], json!("unableToDecrypt"));
    assert_eq!(told.get("awaitsKey"), None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_decryption_revealing_something_hidden_gives_way() -> TestResult {
    let fixture = Fixture::new("decrypted-hidden").await?;
    fixture
        .joined(ROOM, vec![text("$a", "one"), encrypted("$b")])
        .await?;
    fixture
        .decrypt(
            ROOM,
            "$b",
            "m.room.message",
            json!({ "msgtype": "org.example.hidden", "body": "x" }),
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_decrypted_late_reaches_the_preview() -> TestResult {
    let fixture = Fixture::new("late-edit").await?;
    let edit = encrypted_relation("$e", "m.replace", "$a");
    fixture.joined(ROOM, vec![text("$a", "one"), edit]).await?;
    fixture.model.refresh(BTreeSet::new()).await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    assert_eq!(fixture.row(ROOM)?["lastMessage"].get("awaitsKey"), None);
    fixture
        .decrypt(
            ROOM,
            "$e",
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "* uno",
                "m.new_content": { "msgtype": "m.text", "body": "uno" },
                "m.relates_to": { "rel_type": "m.replace", "event_id": "$a" },
            }),
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("uno"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_undecrypted_reaction_leaves_the_preview_alone() -> TestResult {
    let fixture = Fixture::new("undecrypted-reaction").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    let holds = fixture
        .sync_room_held(
            ROOM,
            update(vec![encrypted_relation("$r", "m.annotation", "$a")]),
        )
        .await?;
    assert!(
        holds.contains_key(&room_id(ROOM)),
        "the timelines still try to decrypt it and ask for its key"
    );
    drop(holds);
    fixture.model.refresh(BTreeSet::new()).await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$a"));
    assert_eq!(fixture.row(ROOM)?["lastMessage"].get("awaitsKey"), None);
    fixture
        .decrypt(
            ROOM,
            "$r",
            "m.reaction",
            json!({ "m.relates_to": { "rel_type": "m.annotation", "event_id": "$a", "key": "x" } }),
        )
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$a"));
    Ok(())
}

/// Servers that ignore `$LAZY` list a room without the member event of
/// whoever wrote its latest message.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sender_without_a_member_event_shows_by_their_localpart_until_named() -> TestResult {
    let fixture = Fixture::new("unnamed-sender").await?;
    fixture
        .joined(ROOM, vec![text_by("@carol:localhost", "$a", "one")])
        .await?;
    assert_eq!(
        fixture.row(ROOM)?["lastMessage"]["senderName"],
        json!("carol")
    );
    fixture
        .sync_room(
            ROOM,
            json!({ "required_state": [member("@carol:localhost", "join", Some("Carol"))] }),
        )
        .await?;
    assert_eq!(
        fixture.row(ROOM)?["lastMessage"]["senderName"],
        json!("Carol")
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_being_sent_shows_with_the_own_name() -> TestResult {
    let fixture = Fixture::new("sending").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    let since = ruma::MilliSecondsSinceUnixEpoch(ruma::uint!(500));
    let room = room_id(ROOM);
    let txn_id = OwnedTransactionId::from("txn");
    let queued = txn_id.clone();
    fixture
        .store
        .write_durable(move |tx| tx.enqueue_send(&queued, &room, SendKind::Message, b"{}", since))
        .await?;
    fixture
        .model
        .refresh(BTreeSet::from([room_id(ROOM)]))
        .await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["lastMessage"]["preview"]["type"], json!("sending"));
    assert_eq!(row["lastMessage"]["senderName"], json!("Me"));
    assert_eq!(row["lastMessage"]["timestampMillis"], json!(500));
    fixture
        .store
        .write_durable(move |tx| tx.remove_send(&txn_id))
        .await?;
    fixture
        .model
        .refresh(BTreeSet::from([room_id(ROOM)]))
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    Ok(())
}

fn invite_state(inviter: Option<&str>) -> Value {
    let name = json!({
        "type": "m.room.name",
        "state_key": "",
        "sender": BOB,
        "content": { "name": "Party" },
    });
    let mut state = vec![name];
    if let Some(inviter) = inviter {
        state.push(json!({
            "type": "m.room.member",
            "state_key": ME,
            "sender": inviter,
            "content": { "membership": "invite" },
            "origin_server_ts": 4242,
        }));
    }
    json!({ "initial": true, "invite_state": state })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_is_dated_by_its_member_event_rather_than_by_its_sync() -> TestResult {
    let fixture = Fixture::new("invite-date").await?;
    fixture.sync_room(ROOM, invite_state(Some(BOB))).await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["isInvited"], json!(true));
    assert_eq!(row["name"], json!("Party"));
    assert_eq!(row["lastMessage"]["preview"]["type"], json!("invitation"));
    assert_eq!(row["lastMessage"]["timestampMillis"], json!(4242));
    assert_eq!(row["inviter"]["userId"], json!(BOB));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_names_its_inviter_with_the_avatar_the_invite_carries() -> TestResult {
    let fixture = Fixture::new("invite-inviter-profile").await?;
    let mut entry = invite_state(Some(BOB));
    if let Some(state) = entry["invite_state"].as_array_mut() {
        state.push(json!({
            "type": "m.room.member",
            "state_key": BOB,
            "sender": BOB,
            "content": {
                "membership": "join",
                "displayname": "Bob",
                "avatar_url": "mxc://localhost/bob",
            },
        }));
    }
    fixture.sync_room(ROOM, entry).await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["inviter"]["displayName"], json!("Bob"));
    assert_eq!(row["inviter"]["avatarUrl"], json!("mxc://localhost/bob"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_without_a_date_keeps_the_time_it_was_first_seen() -> TestResult {
    let fixture = Fixture::new("invite-first-seen").await?;
    let mut entry = invite_state(Some(BOB));
    entry["invite_state"][1]
        .as_object_mut()
        .ok_or("no member")?
        .remove("origin_server_ts");
    fixture.sync_room(ROOM, entry.clone()).await?;
    let first_seen = fixture.row(ROOM)?["lastMessage"]["timestampMillis"].clone();
    assert!(first_seen.as_i64().is_some_and(|millis| millis > 0));
    let later = ruma::MilliSecondsSinceUnixEpoch(ruma::uint!(100_000));
    fixture
        .sync_received_at(json!({ "rooms": { ROOM: entry } }), later)
        .await?;
    assert_eq!(
        fixture.row(ROOM)?["lastMessage"]["timestampMillis"],
        first_seen
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_from_an_unknown_inviter_names_no_sender() -> TestResult {
    let fixture = Fixture::new("invite-unknown").await?;
    fixture.sync_room(ROOM, invite_state(None)).await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["inviter"], Value::Null);
    assert_eq!(row["lastMessage"]["senderName"], json!(""));
    assert_eq!(row["lastMessage"]["senderId"], json!(""));
    assert_eq!(row["lastMessage"]["isSystem"], json!(true));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_power_level_change_alone_is_no_message() -> TestResult {
    let fixture = Fixture::new("hidden-state").await?;
    let mut state = state_event("m.room.power_levels", "", json!({ "users": {} }));
    state["event_id"] = json!("$levels");
    fixture
        .joined(ROOM, vec![text_by(ME, "$a", "one"), state])
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$a"));
    Ok(())
}

/// What the row shows for `timeline`, oldest first.
async fn shown(name: &str, timeline: Vec<Value>) -> Result<Value, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture.model.set_hide_unknown_msgtypes(false).await?;
    fixture.joined(ROOM, timeline).await?;
    Ok(fixture.row(ROOM)?["lastMessage"]["preview"].clone())
}

fn message(id: &str, content: Value) -> Value {
    event(BOB, id, "m.room.message", content)
}

const BLURHASH: &str = "LEHV6nWB2yk8pyo0adR*.7kCMdnj";

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_polls_the_timeline_shows_are_previewed() -> TestResult {
    let unstable = event(
        BOB,
        "$poll",
        "org.matrix.msc3381.poll.start",
        json!({
            "org.matrix.msc1767.text": "Lunch?",
            "org.matrix.msc3381.poll.start": {
                "question": { "org.matrix.msc1767.text": "Lunch?" },
                "answers": [
                    { "id": "a", "org.matrix.msc1767.text": "Yes" },
                    { "id": "b", "org.matrix.msc1767.text": "No" },
                ],
            },
        }),
    );
    let stable = event(
        BOB,
        "$stable",
        "m.poll.start",
        json!({
            "m.text": [{ "body": "Lunch?" }],
            "m.poll": {
                "question": { "m.text": [{ "body": "Lunch?" }] },
                "answers": [
                    { "m.id": "a", "m.text": [{ "body": "Yes" }] },
                    { "m.id": "b", "m.text": [{ "body": "No" }] },
                ],
            },
        }),
    );
    let preview = shown("polls", vec![unstable, stable]).await?;
    assert_eq!(preview, json!({ "type": "poll", "question": "Lunch?" }));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edited_image_shows_the_blurhash_of_its_replacement() -> TestResult {
    const EDITED_BLURHASH: &str = "00TI:j";
    let original = message(
        "$original",
        json!({
            "msgtype": "m.image",
            "body": "cat.png",
            "url": "mxc://localhost/cat",
            "info": { "xyz.amorgan.blurhash": BLURHASH },
        }),
    );
    let edit = message(
        "$edit",
        json!({
            "msgtype": "m.image",
            "body": "* cat.png",
            "url": "mxc://localhost/dog",
            "m.new_content": {
                "msgtype": "m.image",
                "body": "dog.png",
                "url": "mxc://localhost/dog",
                "info": { "blurhash": EDITED_BLURHASH },
            },
            "m.relates_to": { "rel_type": "m.replace", "event_id": "$original" },
        }),
    );
    let preview = shown("edited-image", vec![original, edit]).await?;
    let thumbnail = &preview["thumbnail"];
    assert!(
        thumbnail["source"]
            .as_str()
            .is_some_and(|source| source.contains("mxc://localhost/dog"))
    );
    assert_eq!(thumbnail["blurhash"], json!(EDITED_BLURHASH));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn image_previews_carry_caption_and_thumbnail() -> TestResult {
    let image = message(
        "$image",
        json!({
            "msgtype": "m.image",
            "body": "Sunset over the bay",
            "filename": "sunset.jpg",
            "url": "mxc://localhost/sunset",
            "info": { "thumbnail_url": "mxc://localhost/sunset-thumb", "blurhash": BLURHASH },
        }),
    );
    let preview = shown("image", vec![image]).await?;
    assert_eq!(preview["type"], json!("image"));
    assert_eq!(preview["caption"], json!("Sunset over the bay"));
    assert_eq!(preview["thumbnail"]["blurhash"], json!(BLURHASH));
    assert_eq!(preview["thumbnail"]["isSpoiler"], json!(false));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn image_without_caption_has_none_and_spoilers_are_flagged() -> TestResult {
    let image = message(
        "$image",
        json!({
            "msgtype": "m.image",
            "body": "cat.png",
            "url": "mxc://localhost/cat",
            "m.spoiler": {},
            "info": { "blurhash": BLURHASH },
        }),
    );
    let preview = shown("spoiler", vec![image]).await?;
    assert_eq!(preview["caption"], Value::Null);
    assert_eq!(preview["thumbnail"]["isSpoiler"], json!(true));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn stickers_carry_their_description_and_image() -> TestResult {
    let sticker = event(
        BOB,
        "$sticker",
        "m.sticker",
        json!({ "body": "😺", "url": "mxc://localhost/cat-sticker", "info": {} }),
    );
    let preview = shown("sticker", vec![sticker]).await?;
    assert_eq!(preview["type"], json!("sticker"));
    assert_eq!(preview["body"], json!("😺"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn text_with_custom_emoticons_has_spans() -> TestResult {
    let party = message(
        "$party",
        json!({
            "msgtype": "m.text",
            "body": "Party :party:",
            "format": "org.matrix.custom.html",
            "formatted_body": "Party <img data-mx-emoticon src=\"mxc://localhost/party\" alt=\":party:\" title=\":party:\" height=\"32\" />",
        }),
    );
    let preview = shown("emoticons", vec![party]).await?;
    assert_eq!(preview["spans"][1]["url"], json!("mxc://localhost/party"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn plain_text_has_no_spans_and_one_line() -> TestResult {
    let preview = shown("plain", vec![text("$a", "hello\n  world")]).await?;
    assert_eq!(preview, json!({ "type": "text", "body": "hello world" }));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn formatted_messages_preview_the_text_of_their_html() -> TestResult {
    let markdown = message(
        "$a",
        json!({
            "msgtype": "m.text",
            "body": "**bold** and `code`",
            "format": "org.matrix.custom.html",
            "formatted_body": "<strong>bold</strong> and <code>code</code>",
        }),
    );
    let preview = shown("html", vec![markdown]).await?;
    assert_eq!(preview["body"], json!("bold and code"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_previews_what_it_says_rather_than_what_it_quotes() -> TestResult {
    let reply = message(
        "$a",
        json!({
            "msgtype": "m.text",
            "body": "> <@alice:localhost> quoted\n\n_answer_",
            "format": "org.matrix.custom.html",
            "formatted_body": "<mx-reply><blockquote>quoted</blockquote></mx-reply><em>answer</em>",
            "m.relates_to": { "m.in_reply_to": { "event_id": "$quoted" } },
        }),
    );
    let preview = shown("reply", vec![reply]).await?;
    assert_eq!(preview["body"], json!("answer"));
    Ok(())
}

/// A reply need not start with the quote older clients put there.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_keeps_a_first_line_that_quotes_no_user() -> TestResult {
    let reply = message(
        "$a",
        json!({
            "msgtype": "m.text",
            "body": "> <button> is the tag I mean\nkeep this line",
            "m.relates_to": { "m.in_reply_to": { "event_id": "$q" } },
        }),
    );
    let preview = shown("reply-own-quote", vec![reply]).await?;
    assert_eq!(
        preview["body"],
        json!("> <button> is the tag I mean keep this line")
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn emotes_preview_as_emotes() -> TestResult {
    let emote = message("$a", json!({ "msgtype": "m.emote", "body": "waves" }));
    let preview = shown("emote", vec![emote]).await?;
    assert_eq!(preview["isEmote"], json!(true));
    Ok(())
}

/// An edit to `**edit**`, sent like Element and Meteor do: `body` keeps the
/// Markdown source.
fn markdown_edit(msgtype: &str) -> Value {
    message(
        "$edit",
        json!({
            "msgtype": msgtype,
            "body": "* **edit**",
            "format": "org.matrix.custom.html",
            "formatted_body": "* <strong>edit</strong>",
            "m.new_content": {
                "msgtype": msgtype,
                "body": "**edit**",
                "format": "org.matrix.custom.html",
                "formatted_body": "<strong>edit</strong>",
            },
            "m.relates_to": { "rel_type": "m.replace", "event_id": "$original" },
        }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn edits_preview_the_text_of_their_html_not_the_markdown_source() -> TestResult {
    for msgtype in ["m.text", "m.notice", "m.emote"] {
        let original = message("$original", json!({ "msgtype": msgtype, "body": "hello" }));
        let preview = shown(msgtype, vec![original, markdown_edit(msgtype)]).await?;
        assert_eq!(preview["body"], json!("edit"), "{msgtype}");
        assert_eq!(preview["isEmote"] == json!(true), msgtype == "m.emote");
    }
    Ok(())
}

fn weather(id: &str) -> Value {
    message(
        id,
        json!({
            "msgtype": "org.example.weather",
            "body": "**Sunny**",
            "format": "org.matrix.custom.html",
            "formatted_body": "<strong>Sunny</strong>",
        }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn unknown_msgtypes_preview_the_text_of_their_html() -> TestResult {
    let preview = shown("unknown", vec![weather("$weather")]).await?;
    assert_eq!(preview["body"], json!("Sunny"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn hidden_unknown_msgtypes_leave_the_preview_to_the_message_before() -> TestResult {
    let fixture = Fixture::new("toggle-unknown").await?;
    fixture
        .joined(ROOM, vec![text("$before", "before"), weather("$weather")])
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("before"));
    fixture.model.set_hide_unknown_msgtypes(false).await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("Sunny"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn edited_captions_preview_the_text_of_their_html() -> TestResult {
    let media = json!({ "filename": "cat.png", "url": "mxc://localhost/cat" });
    let original = message(
        "$original",
        json!({
            "msgtype": "m.image",
            "body": "cat",
            "filename": "cat.png",
            "url": "mxc://localhost/cat",
        }),
    );
    let mut edit = markdown_edit("m.image");
    for content in ["/content", "/content/m.new_content"] {
        if let Some(content) = edit.pointer_mut(content).and_then(Value::as_object_mut)
            && let Some(media) = media.as_object()
        {
            content.extend(media.clone());
        }
    }
    let preview = shown("edited-caption", vec![original, edit]).await?;
    assert_eq!(preview["caption"], json!("edit"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_verification_request_is_no_message() -> TestResult {
    let fixture = Fixture::new("verification").await?;
    let request = message(
        "$verify",
        json!({
            "msgtype": "m.key.verification.request",
            "body": "wants to verify",
            "from_device": "DEVICE",
            "methods": ["m.sas.v1"],
            "to": ME,
        }),
    );
    fixture
        .joined(ROOM, vec![text("$a", "one"), request])
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$a"));
    Ok(())
}

/// CVE-2026-45057's room list side: an encrypted message can't be replaced
/// by something anyone could read.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_plaintext_edit_of_an_encrypted_message_does_not_count() -> TestResult {
    let fixture = Fixture::new("plain-edit").await?;
    let mut edit = edit_by(BOB, "$e", "$a", "forged");
    edit["origin_server_ts"] = json!(200);
    fixture.joined(ROOM, vec![encrypted("$a"), edit]).await?;
    fixture
        .decrypt(
            ROOM,
            "$a",
            "m.room.message",
            json!({ "msgtype": "m.text", "body": "real" }),
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("real"));
    Ok(())
}

fn edit_at(id: &str, target: &str, body: &str, ts: u64) -> Value {
    let mut edit = edit_by(BOB, id, target, body);
    edit["origin_server_ts"] = json!(ts);
    edit
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_edit_with_the_latest_time_stands_whatever_came_in_last() -> TestResult {
    let fixture = Fixture::new("edit-order").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    fixture
        .sync_room(ROOM, update(vec![edit_at("$later", "$a", "later", 300)]))
        .await?;
    fixture
        .sync_room(
            ROOM,
            update(vec![edit_at("$earlier", "$a", "earlier", 200)]),
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("later"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn edits_of_the_same_time_go_by_their_ids_as_in_the_timeline() -> TestResult {
    for (name, first, second) in [
        ("edit-tie-up", ("$edit-a", "a"), ("$edit-b", "b")),
        ("edit-tie-down", ("$edit-b", "b"), ("$edit-a", "a")),
    ] {
        let fixture = Fixture::new(name).await?;
        fixture.joined(ROOM, vec![text("$a", "one")]).await?;
        for (id, body) in [first, second] {
            fixture
                .sync_room(ROOM, update(vec![edit_at(id, "$a", body, 200)]))
                .await?;
        }
        assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("b"));
    }
    Ok(())
}

fn mentioning_me(id: &str, body: &str) -> Value {
    let mut message = text(id, body);
    message["content"]["m.mentions"] = json!({ "user_ids": [ME] });
    message
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_adding_a_mention_highlights_the_preview_and_not_the_count() -> TestResult {
    let fixture = Fixture::new("edit-adds-mention").await?;
    fixture.joined(ROOM, vec![text("$a", "hello")]).await?;
    let mut edit = edit_by(BOB, "$edit", "$a", "hello you");
    edit["content"]["m.new_content"]["m.mentions"] = json!({ "user_ids": [ME] });
    fixture.sync_room(ROOM, update(vec![edit])).await?;
    assert_eq!(fixture.row(ROOM)?["lastMessage"]["isMention"], json!(true));
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_taking_a_mention_out_clears_the_preview_and_keeps_the_count() -> TestResult {
    let fixture = Fixture::new("edit-drops-mention").await?;
    fixture
        .joined(ROOM, vec![mentioning_me("$a", "hello you")])
        .await?;
    assert_eq!(fixture.row(ROOM)?["lastMessage"]["isMention"], json!(true));
    fixture
        .sync_room(ROOM, update(vec![edit_by(BOB, "$edit", "$a", "hello")]))
        .await?;
    assert_eq!(fixture.row(ROOM)?["lastMessage"]["isMention"], json!(false));
    assert_eq!(fixture.counts(ROOM)?, (1, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_that_does_not_count_leaves_the_mention_of_the_original() -> TestResult {
    let fixture = Fixture::new("forged-edit-mention").await?;
    fixture
        .joined(ROOM, vec![mentioning_me("$a", "hello you")])
        .await?;
    fixture
        .sync_room(ROOM, update(vec![edit_by(ME, "$edit", "$a", "hello")]))
        .await?;
    assert_eq!(fixture.row(ROOM)?["lastMessage"]["isMention"], json!(true));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_shows_by_its_notification_and_not_by_its_memberships() -> TestResult {
    let fixture = Fixture::new("call").await?;
    let membership = |id: &str, membership: &str| {
        event(
            BOB,
            id,
            "org.matrix.msc4143.rtc.member",
            json!({
                "application": { "type": "m.call", "m.call.intent": "video" },
                "slot_id": "m.call#ROOM",
                "member": { "id": "BOB", "device_id": "BOB", "membership": membership },
                "msc4354_sticky_key": "BOB",
            }),
        )
    };
    let notification = event(
        BOB,
        "$ring",
        "org.matrix.msc4075.rtc.notification",
        json!({
            "slot_id": "m.call#ROOM",
            "notification_type": "ring",
            "m.mentions": { "user_ids": [ME], "room": false },
            "sender_ts": 100,
            "lifetime": 90_000,
            "m.call.intent": "video",
        }),
    );
    fixture
        .joined(
            ROOM,
            vec![
                text("$a", "one"),
                membership("$in", "join"),
                notification,
                membership("$out", "leave"),
            ],
        )
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$ring"));
    let preview = &fixture.row(ROOM)?["lastMessage"]["preview"];
    assert_eq!(preview["type"], json!("call"));
    assert_eq!(preview["isVideo"], json!(true));
    Ok(())
}
