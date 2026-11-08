use super::{
    OutgoingMentions, OutgoingText, Placement, PollDraft, edited_message, edited_poll,
    message_content, new_poll, placed_message, thread_relation,
};
use meteor_dto::HubError;
use ruma::{
    event_id,
    events::{
        Mentions,
        poll::unstable_start::UnstablePollStartEventContent,
        room::message::{
            AudioMessageEventContent, FileMessageEventContent, MessageType,
            RoomMessageEventContent, UnstableVoiceContentBlock,
        },
    },
    owned_mxc_uri, owned_user_id,
};
use serde_json::{Value, json};

const ALICE: &str = "@alice:localhost";
const BOB: &str = "@bob:localhost";

fn plain(body: &str) -> OutgoingText {
    OutgoingText {
        body: body.to_owned(),
        formatted_body: None,
        mentions: OutgoingMentions::default(),
        is_emote: false,
    }
}

fn file_message() -> RoomMessageEventContent {
    RoomMessageEventContent::new(MessageType::File(FileMessageEventContent::plain(
        "report.pdf".to_owned(),
        owned_mxc_uri!("mxc://localhost/file"),
    )))
}

fn as_json(content: RoomMessageEventContent) -> Value {
    match serde_json::to_value(content) {
        Ok(value) => value,
        Err(error) => panic!("{error}"),
    }
}

fn of_users(user_ids: &[String]) -> OutgoingMentions {
    OutgoingMentions {
        user_ids: user_ids.to_vec(),
        room: false,
    }
}

/// The event a text edit puts on the wire.
fn sent_edit(
    original: RoomMessageEventContent,
    body: &str,
    formatted_body: Option<String>,
    mentions: &[String],
) -> Value {
    let edit = edited_message(
        event_id!("$original"),
        original,
        body,
        formatted_body,
        &of_users(mentions),
    );
    match edit {
        Ok(edit) => as_json(edit),
        Err(error) => panic!("{error:?}"),
    }
}

#[test]
fn emotes_go_out_as_m_emote_with_their_html_and_mentions() {
    let content = message_content(OutgoingText {
        body: "waves at Bob".to_owned(),
        formatted_body: Some(
            "waves at <a href=\"https://matrix.to/#/@bob:localhost\">Bob</a>".to_owned(),
        ),
        mentions: of_users(&[BOB.to_owned()]),
        is_emote: true,
    });
    let MessageType::Emote(emote) = &content.msgtype else {
        panic!("expected an emote: {:?}", content.msgtype);
    };
    assert_eq!(emote.body, "waves at Bob");
    assert!(
        emote
            .formatted
            .as_ref()
            .is_some_and(|formatted| formatted.body.contains("matrix.to"))
    );
    assert!(
        content
            .mentions
            .is_some_and(|mentions| mentions.user_ids.len() == 1)
    );

    let plain = message_content(OutgoingText {
        is_emote: true,
        ..plain("shrugs")
    });
    assert!(matches!(plain.msgtype, MessageType::Emote(emote) if emote.formatted.is_none()));
}

#[test]
fn a_room_mention_goes_out_as_m_mentions_room() {
    let content = message_content(OutgoingText {
        mentions: OutgoingMentions {
            user_ids: vec![BOB.to_owned()],
            room: true,
        },
        ..plain("@room lunch")
    });

    assert_eq!(
        as_json(content)["m.mentions"],
        json!({ "user_ids": [BOB], "room": true })
    );
}

#[test]
fn an_edit_that_adds_a_room_mention_notifies_the_room() {
    let mentions = OutgoingMentions {
        user_ids: vec![ALICE.to_owned()],
        room: true,
    };
    let edit = edited_message(
        event_id!("$original"),
        mentioning_alice(),
        "new",
        None,
        &mentions,
    );
    let event = match edit {
        Ok(edit) => as_json(edit),
        Err(error) => panic!("{error:?}"),
    };

    assert_eq!(event["m.mentions"], json!({ "room": true }));
    assert_eq!(
        event["m.new_content"]["m.mentions"],
        json!({ "user_ids": [ALICE], "room": true })
    );
}

#[test]
fn messages_without_mentions_say_so() {
    for is_emote in [false, true] {
        let content = message_content(OutgoingText {
            is_emote,
            ..plain("hi")
        });

        assert_eq!(as_json(content)["m.mentions"], json!({}));
    }
}

#[test]
fn unparsable_mentions_leave_the_mentions_empty() {
    let content = message_content(OutgoingText {
        mentions: of_users(&["not a user id".to_owned()]),
        ..plain("hi")
    });

    assert_eq!(as_json(content)["m.mentions"], json!({}));
}

#[test]
fn the_relation_of_a_poll_in_a_thread_falls_back_to_the_latest_event() {
    let relation = thread_relation(event_id!("$root"), event_id!("$latest"));
    assert_eq!(relation["rel_type"], "m.thread");
    assert_eq!(relation["event_id"], "$root");
    assert_eq!(relation["is_falling_back"], true);
    assert_eq!(relation["m.in_reply_to"]["event_id"], "$latest");
}

#[test]
fn plain_text_edits_carry_their_escaped_body_as_html() {
    let edits = [
        ("m.text", MessageType::text_plain("old")),
        ("m.notice", MessageType::notice_plain("old")),
        ("m.emote", MessageType::emote_plain("old")),
    ];
    for (msgtype_name, msgtype) in edits {
        let original = RoomMessageEventContent::new(msgtype);
        let event = sent_edit(original, "1 < 2\nnew", None, &[]);

        assert_eq!(event["msgtype"], msgtype_name);
        assert_eq!(event["body"], "* 1 < 2\nnew");
        assert_eq!(event["format"], "org.matrix.custom.html");
        assert_eq!(event["formatted_body"], "* 1 &lt; 2<br/>new");
        let new_content = &event["m.new_content"];
        assert_eq!(new_content["body"], "1 < 2\nnew");
        assert_eq!(new_content["formatted_body"], "1 &lt; 2<br/>new");
    }
}

#[test]
fn formatted_edits_keep_their_html() {
    let original = RoomMessageEventContent::text_plain("old");

    let event = sent_edit(original, "new", Some("<b>new</b>".to_owned()), &[]);

    assert_eq!(event["formatted_body"], "* <b>new</b>");
    assert_eq!(event["m.new_content"]["formatted_body"], "<b>new</b>");
}

#[test]
fn edits_without_mentions_say_so_on_both_levels() {
    let event = sent_edit(RoomMessageEventContent::text_plain("old"), "new", None, &[]);

    assert_eq!(event["m.mentions"], json!({}));
    assert_eq!(event["m.new_content"]["m.mentions"], json!({}));
}

#[test]
fn edits_keep_their_mentions() {
    let original = RoomMessageEventContent::text_plain("old");
    let event = sent_edit(original, "new", None, &[BOB.to_owned()]);

    let bob = json!({ "user_ids": [BOB] });
    assert_eq!(event["m.mentions"], bob);
    assert_eq!(event["m.new_content"]["m.mentions"], bob);
}

fn mentioning_alice() -> RoomMessageEventContent {
    RoomMessageEventContent::text_plain("old").add_mentions(Mentions::with_user_ids([
        owned_user_id!("@alice:localhost"),
    ]))
}

#[test]
fn an_edit_notifies_only_who_it_newly_mentions() {
    let mentions = [ALICE.to_owned(), BOB.to_owned()];
    let event = sent_edit(mentioning_alice(), "new", None, &mentions);

    assert_eq!(event["m.mentions"], json!({ "user_ids": [BOB] }));
    assert_eq!(
        event["m.new_content"]["m.mentions"],
        json!({ "user_ids": [ALICE, BOB] })
    );
}

#[test]
fn an_edit_of_the_text_alone_notifies_nobody_again() {
    let event = sent_edit(mentioning_alice(), "new", None, &[ALICE.to_owned()]);

    assert_eq!(event["m.mentions"], json!({}));
    assert_eq!(
        event["m.new_content"]["m.mentions"],
        json!({ "user_ids": [ALICE] })
    );
}

#[test]
fn caption_edits_without_mentions_say_so() {
    let event = sent_edit(file_message(), "caption", None, &[]);

    assert_eq!(event["m.new_content"]["m.mentions"], json!({}));
}

#[test]
fn notice_edit_keeps_notice_msgtype() {
    let original = RoomMessageEventContent::notice_plain("old");

    let event = sent_edit(original, "new", None, &[]);

    assert_eq!(event["m.new_content"]["msgtype"], "m.notice");
    assert_eq!(event["m.new_content"]["body"], "new");
}

#[test]
fn file_edit_replaces_only_the_caption() {
    let event = sent_edit(file_message(), "Q3 numbers", None, &[]);

    let new_content = &event["m.new_content"];
    assert_eq!(new_content["body"], "Q3 numbers");
    assert_eq!(new_content["filename"], "report.pdf");
    assert_eq!(new_content["url"], "mxc://localhost/file");
}

#[test]
fn empty_media_caption_removes_it() {
    let event = sent_edit(file_message(), "", Some("<b>x</b>".to_owned()), &[]);

    let new_content = &event["m.new_content"];
    assert_eq!(new_content["body"], "report.pdf");
    assert!(new_content.get("formatted_body").is_none());
    assert!(new_content.get("filename").is_none());
}

#[test]
fn empty_text_edit_is_rejected() {
    let original = RoomMessageEventContent::text_plain("old");

    let edit = edited_message(
        event_id!("$original"),
        original,
        "",
        None,
        &OutgoingMentions::default(),
    );

    assert!(edit.is_err());
}

#[test]
fn voice_messages_are_not_editable() {
    let mut voice = AudioMessageEventContent::plain(
        "voice.ogg".to_owned(),
        owned_mxc_uri!("mxc://localhost/voice"),
    );
    voice.voice = Some(UnstableVoiceContentBlock::new());
    let original = RoomMessageEventContent::new(MessageType::Audio(voice));

    let edit = edited_message(
        event_id!("$original"),
        original,
        "new",
        None,
        &OutgoingMentions::default(),
    );

    assert!(edit.is_err());
}

#[test]
fn a_plain_message_in_the_room_gets_no_relation() {
    let content = message_content(plain("hi"));
    let own_user = owned_user_id!("@alice:localhost");

    let placed = placed_message(content, &own_user, Placement::Room { reply_to: None });

    assert!(as_json(placed).get("m.relates_to").is_none());
}

fn poll_draft(answers: &[&str], max_selections: u32) -> PollDraft {
    PollDraft {
        question: "Lunch?".to_owned(),
        answers: answers.iter().map(ToString::to_string).collect(),
        hide_results_until_closed: false,
        max_selections,
    }
}

fn poll_start(content: Value) -> Value {
    let start = "org.matrix.msc3381.poll.start";
    match content.get("m.new_content") {
        Some(replacement) => replacement[start].clone(),
        None => content[start].clone(),
    }
}

fn start_of(poll: Result<UnstablePollStartEventContent, HubError>) -> Value {
    match poll.map(serde_json::to_value) {
        Ok(Ok(content)) => poll_start(content),
        other => panic!("{other:?}"),
    }
}

#[test]
fn a_poll_lets_nobody_choose_more_answers_than_it_has_nor_none() {
    let most = start_of(new_poll(poll_draft(&["Soup", "Salad"], 9)));
    let least = start_of(new_poll(poll_draft(&["Soup", "Salad"], 0)));

    assert_eq!(most["max_selections"], 2);
    assert_eq!(least["max_selections"], 1);
}

#[test]
fn an_edit_keeps_the_ids_of_unchanged_answers_only() {
    let original = vec![
        ("soup-id".to_owned(), "Soup".to_owned()),
        ("salad-id".to_owned(), "Salad".to_owned()),
    ];

    let edited = edited_poll(
        event_id!("$poll"),
        original,
        poll_draft(&["Salad", "Stew"], 1),
    );

    let start = start_of(edited);
    assert_eq!(start["answers"][0]["id"], "salad-id");
    assert_ne!(start["answers"][1]["id"], "soup-id");
}
