//! What items read as in Dart.

use crate::{
    aggregator::LocalEvent,
    item::{ItemId, LocalSendState},
    project::{
        ItemDetails, Profile, Profiles, ProjectionContext, RoomMessagePermissions, project,
        search_result_to_chat_message, thread_event_preview,
    },
    testing::{
        ALICE, BOB, ME, MODERATOR, NoProfiles, Room, edit, encrypted, event, item_id, message,
        power_levels_of, projection_context, redaction, stored, stored_as, text, user,
    },
};
use meteor_dto::{
    ChatAudioData, ChatFileData, ChatImageData, ChatMessageData, ChatMessageSendState,
    ChatReadReceiptData, ChatReplyDetailsData, ChatSpoilerData, ChatThreadSummaryData,
    ChatVideoData, MessageContent, MessageContentKind, MessagePreviewData, RoomEventKind,
};
use ruma::{EventId, MilliSecondsSinceUnixEpoch, UInt, UserId};
use serde_json::{Value, json};
use std::collections::HashSet;

const BLURHASH: &str = "LEHV6nWB2yk8pyo0adR*.7kCMdnj";

fn search_result(content: Value) -> Option<ChatMessageData> {
    let raw = stored(&message("$found", BOB, 1_700_000_000_000, content)).raw;
    search_result_to_chat_message(&raw, "Bob".to_owned(), None, user(ALICE))
}

fn found(content: Value) -> ChatMessageData {
    match search_result(content) {
        Some(message) => message,
        None => panic!("the event is a result"),
    }
}

fn shown(content: Value) -> ChatMessageData {
    Room::with(&[message("$m", ALICE, 1, content)]).message("$m")
}

#[test]
fn search_result_projects_a_text_message() {
    let result = found(json!({ "msgtype": "m.text", "body": "你好 world" }));
    assert_eq!(result.id, "$found");
    assert_eq!(result.event_id.as_deref(), Some("$found"));
    assert_eq!(result.body, "你好 world");
    assert_eq!(result.sender_name, "Bob");
    assert_eq!(result.timestamp_millis, 1_700_000_000_000);
    assert_eq!(result.content_kind, Some(MessageContentKind::Text));
    assert!(!result.is_me);
    assert!(!result.can_pin);
}

#[test]
fn search_result_drops_the_reply_fallback() {
    let result = found(json!({
        "msgtype": "m.text",
        "body": "> <@carol:localhost> quoted\n\nanswer",
        "m.relates_to": { "m.in_reply_to": { "event_id": "$quoted" } },
    }));
    assert_eq!(result.body, "answer");
}

#[test]
fn search_result_drops_the_reply_fallback_of_a_reply_in_a_thread() {
    let result = found(json!({
        "msgtype": "m.text",
        "body": "> <@carol:localhost> quoted\n\nanswer",
        "m.relates_to": {
            "rel_type": "m.thread",
            "event_id": "$root",
            "is_falling_back": false,
            "m.in_reply_to": { "event_id": "$quoted" },
        },
    }));
    assert_eq!(result.body, "answer");
}

#[test]
fn search_result_keeps_a_quote_of_a_message_only_falling_back_to_a_reply() {
    let body = "> <@carol:localhost> my own quote\n\nanswer";
    let result = found(json!({
        "msgtype": "m.text",
        "body": body,
        "m.relates_to": {
            "rel_type": "m.thread",
            "event_id": "$root",
            "is_falling_back": true,
            "m.in_reply_to": { "event_id": "$previous" },
        },
    }));
    assert_eq!(result.body, body);
}

#[test]
fn search_result_skips_edits_and_verification_requests() {
    let edited = edit("$found", BOB, 1, "$m", "x");
    assert!(search_result(edited["content"].clone()).is_none());
    assert!(
        search_result(json!({
            "msgtype": "m.key.verification.request",
            "body": "x",
            "from_device": "D",
            "methods": [],
            "to": ALICE,
        }))
        .is_none()
    );
}

#[test]
fn search_result_keeps_media_kind_and_file_name() {
    let result = found(json!({
        "msgtype": "m.image",
        "body": "cat.png",
        "url": "mxc://localhost/cat",
    }));
    assert_eq!(result.content_kind, Some(MessageContentKind::Image));
    assert_eq!(
        result
            .content
            .image()
            .and_then(|image| image.file_name.as_deref()),
        Some("cat.png")
    );
    assert_eq!(result.formatted_body, None);
}

#[test]
fn search_kinds_follow_the_msgtype() {
    let kind = |msgtype: &str| {
        found(json!({ "msgtype": msgtype, "body": "x", "url": "mxc://localhost/x" })).content_kind
    };
    assert_eq!(kind("m.text"), Some(MessageContentKind::Text));
    assert_eq!(kind("m.notice"), Some(MessageContentKind::Text));
    assert_eq!(kind("org.example.custom"), Some(MessageContentKind::Text));
    assert_eq!(kind("m.video"), Some(MessageContentKind::Video));
    assert_eq!(kind("m.file"), Some(MessageContentKind::File));
    assert_eq!(kind("m.audio"), Some(MessageContentKind::File));
}

#[test]
fn only_audio_marked_as_voice_is_a_voice_message() {
    let audio = json!({ "msgtype": "m.audio", "body": "a.ogg", "url": "mxc://localhost/a" });
    let plain = shown(audio.clone());
    assert!(matches!(plain.content, MessageContent::Audio { .. }));
    assert_eq!(plain.content_kind, Some(MessageContentKind::File));
    let mut voice = audio;
    voice["org.matrix.msc3245.voice"] = json!({});
    voice["org.matrix.msc1767.audio"] = json!({ "duration": 1500, "waveform": [0, 512, 1024] });
    let voice = shown(voice);
    assert_eq!(voice.content_kind, Some(MessageContentKind::Voice));
    assert!(
        voice.content
            == MessageContent::Voice {
                audio: ChatAudioData {
                    source: r#"{"url":"mxc://localhost/a"}"#.to_owned(),
                    mime_type: None,
                    duration_millis: Some(1500),
                    size: None,
                    file_name: "a.ogg".to_owned(),
                    waveform: vec![0, 512, 1024],
                },
            }
    );
    assert_eq!(voice.preview, MessagePreviewData::VoiceMessage);
}

#[test]
fn voice_messages_cannot_be_edited_other_audio_can() {
    let audio = json!({ "msgtype": "m.audio", "body": "a.ogg", "url": "mxc://localhost/a" });
    let own = |content| Room::with(&[message("$m", ME, 1, content)]).message("$m");
    assert!(own(audio.clone()).can_edit);
    let mut voice = audio;
    voice["org.matrix.msc3245.voice"] = json!({});
    assert!(!own(voice).can_edit);
}

fn video(info: Value) -> Value {
    json!({
        "msgtype": "m.video",
        "body": "clip.mp4",
        "url": "mxc://localhost/clip",
        "info": info,
    })
}

#[test]
fn videos_carry_their_thumbnail_blurhash_duration_and_size() {
    let message = shown(video(json!({
        "duration": 1500,
        "w": 640,
        "h": 360,
        "size": 1000,
        "mimetype": "video/mp4",
        "thumbnail_url": "mxc://localhost/thumb",
        "xyz.amorgan.blurhash": BLURHASH,
    })));
    let expected = MessageContent::Video {
        file: ChatFileData {
            source: r#"{"url":"mxc://localhost/clip"}"#.to_owned(),
            name: "clip.mp4".to_owned(),
            mime_type: Some("video/mp4".to_owned()),
            size: Some(1000),
        },
        video: ChatVideoData {
            thumbnail_source: Some(r#"{"url":"mxc://localhost/thumb"}"#.to_owned()),
            blurhash: Some(BLURHASH.to_owned()),
            duration_millis: Some(1500),
            width: Some(640),
            height: Some(360),
            loops: false,
        },
        spoiler: None,
    };
    assert!(message.content == expected);
}

#[test]
fn a_video_preview_shows_the_blurhash_only_the_event_json_carries() {
    let message = shown(video(json!({
        "thumbnail_url": "mxc://localhost/thumb",
        "blurhash": BLURHASH,
    })));
    let MessagePreviewData::Video {
        thumbnail: Some(thumbnail),
        ..
    } = &message.preview
    else {
        panic!("the preview shows the video's still");
    };
    assert_eq!(thumbnail.blurhash.as_deref(), Some(BLURHASH));
}

#[test]
fn a_gif_stand_in_loops() {
    let message = shown(video(json!({ "fi.mau.gif": true })));
    assert!(message.content.video().is_some_and(|video| video.loops));
}

#[test]
fn images_carry_what_saving_them_needs() {
    let message = shown(json!({
        "msgtype": "m.image",
        "body": "cat.png",
        "url": "mxc://localhost/cat",
        "info": {
            "w": 10,
            "h": 20,
            "mimetype": "image/png",
            "size": 30,
            "is_animated": true,
            "xyz.amorgan.blurhash": BLURHASH,
        },
    }));
    let expected = MessageContent::Image {
        image: ChatImageData {
            source: r#"{"url":"mxc://localhost/cat"}"#.to_owned(),
            thumbnail_source: None,
            blurhash: Some(BLURHASH.to_owned()),
            width: Some(10),
            height: Some(20),
            file_name: Some("cat.png".to_owned()),
            mime_type: Some("image/png".to_owned()),
            size: Some(30),
            is_animated: Some(true),
        },
        spoiler: None,
    };
    assert!(message.content == expected);
}

#[test]
fn a_caption_is_the_body_and_a_bare_file_name_is_not() {
    let bare = shown(json!({ "msgtype": "m.image", "body": "cat.png", "url": "mxc://l/c" }));
    assert_eq!(bare.body, "");
    let captioned = shown(json!({
        "msgtype": "m.image",
        "body": "look",
        "filename": "cat.png",
        "url": "mxc://l/c",
    }));
    assert_eq!(captioned.body, "look");
    assert_eq!(
        captioned
            .content
            .image()
            .and_then(|image| image.file_name.as_deref()),
        Some("cat.png")
    );
}

#[test]
fn a_spoiler_stays_with_the_media_through_a_caption_edit() {
    let mut caption_edit = edit("$e", ALICE, 2, "$m", "x");
    caption_edit["content"]["m.new_content"] = json!({
        "msgtype": "m.image",
        "body": "new caption",
        "filename": "cat.png",
        "url": "mxc://localhost/cat",
    });
    let room = Room::with(&[
        message(
            "$m",
            ALICE,
            1,
            json!({
                "msgtype": "m.image",
                "body": "cat.png",
                "url": "mxc://localhost/cat",
                "page.codeberg.everypizza.msc4193.spoiler": true,
                "page.codeberg.everypizza.msc4193.spoiler.reason": "cute",
            }),
        ),
        caption_edit,
    ]);
    let shown = room.message("$m");
    assert_eq!(shown.body, "new caption");
    assert!(
        shown.content.spoiler()
            == Some(&ChatSpoilerData {
                reason: Some("cute".to_owned())
            })
    );
}

#[test]
fn stickers_show_their_description_and_no_file_name() {
    let room = Room::with(&[event(
        "m.sticker",
        "$s",
        ALICE,
        1,
        json!({
            "body": "a cat",
            "url": "mxc://localhost/cat",
            "info": { "w": 10, "h": 20, "xyz.amorgan.blurhash": BLURHASH },
        }),
    )]);
    let sticker = room.message("$s");
    assert_eq!(sticker.body, "a cat");
    let MessageContent::Sticker { image } = &sticker.content else {
        panic!("a sticker shows as one");
    };
    assert_eq!(image.file_name, None);
    assert_eq!(image.width, Some(10));
    assert_eq!(image.blurhash.as_deref(), Some(BLURHASH));
    assert_eq!(sticker.content_kind, None);
    assert!(sticker.can_forward);
}

#[test]
fn emotes_and_notices_keep_their_msgtype() {
    let emote = shown(json!({ "msgtype": "m.emote", "body": "waves" }));
    assert!(emote.content == MessageContent::Emote);
    let notice = shown(json!({ "msgtype": "m.notice", "body": "note" }));
    assert!(notice.content == MessageContent::Notice);
}

#[test]
fn messages_of_unknown_types_show_their_body_and_html() {
    let message = shown(json!({
        "msgtype": "org.example.weather",
        "body": "Sunny",
        "format": "org.matrix.custom.html",
        "formatted_body": "<b>Sunny</b><script>alert(1)</script>",
    }));
    assert_eq!(message.body, "Sunny");
    assert_eq!(message.formatted_body.as_deref(), Some("<b>Sunny</b>"));
    assert_eq!(message.content_kind, Some(MessageContentKind::Text));
}

/// The document a message comes with, as Dart reads it.
fn document_of(message: &ChatMessageData) -> Value {
    json!(message.document)
}

fn html_text(html: &str) -> Value {
    json!({
        "msgtype": "m.text",
        "body": "plain",
        "format": "org.matrix.custom.html",
        "formatted_body": html,
    })
}

#[test]
fn a_message_with_html_comes_with_the_document_of_what_is_shown() {
    let message = shown(html_text("<b>Sunny</b><script>alert(1)</script> day"));

    assert_eq!(message.formatted_body.as_deref(), Some("<b>Sunny</b> day"));
    assert_eq!(
        document_of(&message),
        json!({
            "blocks": [{"text": {"text": "Sunny day", "runs": [[0, 5, 0]]}}],
            "styles": [{"bold": true}],
        })
    );
}

#[test]
fn the_document_of_a_reply_leaves_out_the_fallback() {
    let message = shown(json!({
        "msgtype": "m.text",
        "body": "> <@bob:localhost> rain?\n\nSunny",
        "format": "org.matrix.custom.html",
        "formatted_body": "<mx-reply><blockquote>rain?</blockquote></mx-reply><i>Sunny</i>",
        "m.relates_to": { "m.in_reply_to": { "event_id": "$asked" } },
    }));

    assert_eq!(
        document_of(&message),
        json!({
            "blocks": [{"text": {"text": "Sunny", "runs": [[0, 5, 0]]}}],
            "styles": [{"italic": true}],
        })
    );
}

#[test]
fn a_message_of_an_unknown_type_comes_with_its_document() {
    let message = shown(json!({
        "msgtype": "org.example.weather",
        "body": "Sunny",
        "format": "org.matrix.custom.html",
        "formatted_body": "<b>Sunny</b><script>alert(1)</script>",
    }));

    assert_eq!(
        document_of(&message),
        json!({
            "blocks": [{"text": {"text": "Sunny", "runs": [[0, 5, 0]]}}],
            "styles": [{"bold": true}],
        })
    );
}

#[test]
fn a_caption_comes_with_its_document_and_a_bare_file_name_with_none() {
    let image = |filename: Option<&str>| {
        let mut content = json!({
            "msgtype": "m.image",
            "body": "look",
            "url": "mxc://localhost/cat",
            "format": "org.matrix.custom.html",
            "formatted_body": "<b>look</b>",
        });
        if let Some(filename) = filename {
            content["filename"] = json!(filename);
        }
        shown(content)
    };

    let captioned = image(Some("cat.png"));
    let bare = image(None);

    assert_eq!(captioned.formatted_body.as_deref(), Some("<b>look</b>"));
    assert_eq!(
        document_of(&captioned)["blocks"][0]["text"]["text"],
        json!("look")
    );
    assert_eq!(bare.formatted_body, None);
    assert_eq!(bare.document, None);
}

#[test]
fn messages_without_html_shown_come_without_a_document() {
    let plain = shown(json!({ "msgtype": "m.text", "body": "plain" }));
    let too_deep = shown(html_text(&html_nested_as_deep_as_an_event_holds()));
    let unknown_too_deep = shown(json!({
        "msgtype": "org.example.weather",
        "body": "plain",
        "format": "org.matrix.custom.html",
        "formatted_body": html_nested_as_deep_as_an_event_holds(),
    }));
    let found = found(html_text("<b>Sunny</b>"));

    for message in [plain, too_deep, unknown_too_deep, found] {
        assert_eq!(message.formatted_body, None);
        assert_eq!(message.document, None);
        assert_eq!(message.emote_document, None);
    }
}

fn html_emote(html: &str) -> Value {
    json!({
        "msgtype": "m.emote",
        "body": "plain",
        "format": "org.matrix.custom.html",
        "formatted_body": html,
    })
}

#[test]
fn an_emote_with_html_also_comes_with_a_document_that_has_room_for_its_sender() {
    let emote = shown(html_emote("<p><b>waves</b><script>alert(1)</script></p>"));

    assert_eq!(emote.formatted_body.as_deref(), Some("<p><b>waves</b></p>"));
    assert_eq!(
        document_of(&emote),
        json!({
            "blocks": [{"text": {"text": "waves", "runs": [[0, 5, 0]]}}],
            "styles": [{"bold": true}],
        })
    );
    assert_eq!(
        json!(emote.emote_document),
        json!({"document": {
            "blocks": [{"text": {"text": "\u{fffc}waves", "runs": [[1, 6, 0]]}}],
            "styles": [{"bold": true}],
        }})
    );
}

#[test]
fn only_an_emote_with_html_shown_has_a_document_with_room_for_its_sender() {
    let text = shown(html_text("<b>Sunny</b>"));
    let plain_emote = shown(json!({ "msgtype": "m.emote", "body": "waves" }));
    let too_deep = shown(html_emote(&html_nested_as_deep_as_an_event_holds()));
    let found = found(html_emote("<b>waves</b>"));

    for message in [text, plain_emote, too_deep, found] {
        assert_eq!(message.emote_document, None);
    }
}

#[test]
fn an_emote_edited_to_plain_text_leaves_no_document_of_the_original() {
    let room = Room::with(&[
        message("$m", ALICE, 1, html_emote("<b>first</b>")),
        edit("$e", ALICE, 2, "$m", "second"),
    ]);
    let plain = room.message("$m");

    assert_eq!(plain.formatted_body, None);
    assert_eq!(plain.emote_document, None);
}

/// A message is a few times as large as its HTML however that is written,
/// since Dart decodes every item of a timeline it shows: see
/// `document_size_tests.rs` of `meteor-rules` for what is tried there.
#[test]
fn an_item_stays_in_proportion_to_the_html_of_its_message() {
    let url = format!("https://example.org/{}", "u".repeat(8_000));
    let around_runs = format!("<a href=\"{url}\">{}</a>", "<b>a</b>b".repeat(1_000));
    let opened_anew = format!(
        "<p><a href=\"{url}\"><object><p>x</p>{}</object></a></p>",
        "<p>x</p>".repeat(1_000)
    );
    for html in [around_runs, opened_anew] {
        for content in [html_text(&html), html_emote(&html)] {
            let message = shown(content);
            let shown_html = message.formatted_body.as_deref().unwrap_or_default();
            let encoded = serde_json::to_string(&message).unwrap_or_default();

            assert!(!shown_html.is_empty());
            assert!(
                encoded.len() <= 8 * shown_html.len(),
                "an item of {} bytes for {} bytes of HTML",
                encoded.len(),
                shown_html.len()
            );
            assert!(
                encoded.matches(&url).count() <= 3,
                "the HTML and each document"
            );
        }
    }
}

#[test]
fn an_edit_to_plain_text_leaves_no_document_of_the_original() {
    let room = Room::with(&[
        message("$m", ALICE, 1, html_text("<b>first</b>")),
        edit("$e", ALICE, 2, "$m", "second"),
    ]);
    let plain = room.message("$m");
    assert_eq!(plain.body, "second");
    assert_eq!(plain.formatted_body, None);
    assert_eq!(plain.document, None);
}

/// 13 000 levels of nesting fit into an event, and each is a level of
/// recursion for whoever sanitizes, reads or drops the tree.
fn html_nested_as_deep_as_an_event_holds() -> String {
    "<blockquote>".repeat(13_000)
}

#[test]
fn a_message_nested_too_deep_shows_and_previews_its_plain_body() {
    let message = shown(json!({
        "msgtype": "m.text",
        "body": "plain",
        "format": "org.matrix.custom.html",
        "formatted_body": html_nested_as_deep_as_an_event_holds(),
    }));
    assert_eq!(message.body, "plain");
    assert_eq!(message.formatted_body, None);
    assert_eq!(preview_text(&message), "plain");
}

#[test]
fn a_message_of_an_unknown_type_nested_too_deep_shows_its_plain_body() {
    let message = shown(json!({
        "msgtype": "org.example.weather",
        "body": "Sunny",
        "format": "org.matrix.custom.html",
        "formatted_body": html_nested_as_deep_as_an_event_holds(),
    }));
    assert_eq!(message.body, "Sunny");
    assert_eq!(message.formatted_body, None);
    assert_eq!(preview_text(&message), "Sunny");
}

#[test]
fn a_search_result_nested_too_deep_shows_its_plain_body() {
    let result = found(json!({
        "msgtype": "m.text",
        "body": "plain",
        "format": "org.matrix.custom.html",
        "formatted_body": html_nested_as_deep_as_an_event_holds(),
    }));
    assert_eq!(result.body, "plain");
    assert_eq!(preview_text(&result), "plain");
}

/// HTML too deep to read which of its text a spoiler hides, with a body that
/// repeats that text.
fn spoiling_content(msgtype: &str) -> Value {
    json!({
        "msgtype": msgtype,
        "body": "the butler did it",
        "format": "org.matrix.custom.html",
        "formatted_body": format!(
            "{}<span data-mx-spoiler>the butler did it</span>",
            html_nested_as_deep_as_an_event_holds()
        ),
    })
}

#[test]
fn a_message_nested_too_deep_with_a_spoiler_shows_and_previews_no_body() {
    let message = shown(spoiling_content("m.text"));
    assert_eq!(message.body, "[Spoiler]");
    assert_eq!(message.formatted_body, None);
    assert_eq!(preview_text(&message), "[Spoiler]");
}

#[test]
fn a_message_of_an_unknown_type_nested_too_deep_with_a_spoiler_shows_no_body() {
    let message = shown(spoiling_content("org.example.weather"));
    assert_eq!(message.body, "[Spoiler]");
    assert_eq!(message.formatted_body, None);
    assert_eq!(preview_text(&message), "[Spoiler]");
}

#[test]
fn a_search_result_nested_too_deep_with_a_spoiler_shows_no_body() {
    let result = found(spoiling_content("m.text"));
    assert_eq!(result.body, "[Spoiler]");
    assert_eq!(preview_text(&result), "[Spoiler]");

    let unknown = found(spoiling_content("org.example.weather"));
    assert_eq!(unknown.body, "[Spoiler]");
    assert_eq!(preview_text(&unknown), "[Spoiler]");
}

#[test]
fn a_caption_nested_too_deep_with_a_spoiler_is_not_previewed() {
    let mut content = spoiling_content("m.image");
    content["filename"] = json!("cat.png");
    content["url"] = json!("mxc://localhost/cat");
    let result = found(content);
    assert_eq!(result.body, "[Spoiler]");
    match &result.preview {
        MessagePreviewData::Image { caption, .. } => {
            assert_eq!(caption.as_deref(), Some("[Spoiler]"));
        }
        other => panic!("an image preview, not {other:?}"),
    }
}

fn preview_text(message: &ChatMessageData) -> String {
    match &message.preview {
        MessagePreviewData::Text { body, .. } => body.clone(),
        other => panic!("a text preview, not {other:?}"),
    }
}

#[test]
fn a_preview_says_no_more_than_the_bubble_of_an_unknown_type() {
    let message = shown(json!({
        "msgtype": "org.example.weather",
        "body": "Sunny",
        "format": "org.matrix.custom.html",
        "formatted_body": "<b>Sunny</b><script>alert(1)</script>",
    }));
    assert_eq!(message.formatted_body.as_deref(), Some("<b>Sunny</b>"));
    assert_eq!(preview_text(&message), "Sunny");
}

#[test]
fn a_preview_with_emoticons_says_no_more_than_the_bubble() {
    let message = shown(json!({
        "msgtype": "org.example.weather",
        "body": "Sunny",
        "format": "org.matrix.custom.html",
        "formatted_body": "Sunny <img data-mx-emoticon src=\"mxc://localhost/sun\" alt=\":sun:\"><style>p{}</style><script>alert(1)</script>",
    }));
    let MessagePreviewData::Text { body, spans, .. } = &message.preview else {
        panic!("a text preview");
    };
    assert!(!spans.is_empty());
    assert_eq!(body, "Sunny :sun:");
}

#[test]
fn a_preview_of_a_caption_says_no_more_than_the_bubble() {
    let message = shown(json!({
        "msgtype": "m.image",
        "body": "look",
        "filename": "cat.png",
        "url": "mxc://localhost/cat",
        "format": "org.matrix.custom.html",
        "formatted_body": "<b>look</b><script>alert(1)</script>",
    }));
    assert_eq!(message.formatted_body.as_deref(), Some("<b>look</b>"));
    let MessagePreviewData::Image { caption, .. } = &message.preview else {
        panic!("an image preview");
    };
    assert_eq!(caption.as_deref(), Some("look"));
}

#[test]
fn a_preview_of_a_reply_of_an_unknown_type_leaves_out_the_quote() {
    for content in [
        json!({ "body": "> <@bob:localhost> rain?\n\nSunny" }),
        json!({
            "body": "Sunny",
            "format": "org.matrix.custom.html",
            "formatted_body": "<mx-reply><blockquote>rain?</blockquote></mx-reply>Sunny",
        }),
    ] {
        let mut content = content;
        content["msgtype"] = json!("org.example.weather");
        content["m.relates_to"] = json!({ "m.in_reply_to": { "event_id": "$q" } });
        assert_eq!(preview_text(&shown(content)), "Sunny");
    }
}

#[test]
fn a_preview_of_a_quote_after_a_sanitized_reply_keeps_it() {
    let message = shown(json!({
        "msgtype": "m.text",
        "body": "> <@bob:localhost> rain?\n\n> <@carol:localhost> quoted by hand\n\nSunny",
        "m.relates_to": { "m.in_reply_to": { "event_id": "$q" } },
    }));
    assert_eq!(message.body, "> <@carol:localhost> quoted by hand\n\nSunny");
    assert_eq!(
        preview_text(&message),
        "> <@carol:localhost> quoted by hand Sunny"
    );
}

#[test]
fn a_reply_of_an_unknown_type_loses_its_fallback() {
    let message = shown(json!({
        "msgtype": "org.example.weather",
        "body": "> <@bob:localhost> rain?\n\nSunny",
        "m.relates_to": { "m.in_reply_to": { "event_id": "$q" } },
    }));
    assert_eq!(message.body, "Sunny");
}

#[test]
fn a_reply_loses_its_fallback_in_text_and_html() {
    let message = shown(json!({
        "msgtype": "m.text",
        "body": "> <@bob:localhost> rain?\n\nSunny",
        "format": "org.matrix.custom.html",
        "formatted_body": "<mx-reply><blockquote>rain?</blockquote></mx-reply><b>Sunny</b>",
        "m.relates_to": { "m.in_reply_to": { "event_id": "$q" } },
    }));
    assert_eq!(message.body, "Sunny");
    assert_eq!(message.formatted_body.as_deref(), Some("<b>Sunny</b>"));
    assert_eq!(message.reply_to_event_id.as_deref(), Some("$q"));
    assert!(matches!(
        message.reply_details,
        Some(ChatReplyDetailsData::Unavailable)
    ));
}

/// A reply need not start with the quote older clients put there: what
/// names no user is the sender's own first line.
#[test]
fn a_reply_keeps_a_first_line_that_quotes_no_user() {
    let body = "> <button> is the tag I mean\nkeep this line";
    let reply = |msgtype: &str| {
        json!({
            "msgtype": msgtype,
            "body": body,
            "m.relates_to": { "m.in_reply_to": { "event_id": "$q" } },
        })
    };
    for msgtype in ["m.text", "m.notice", "m.emote", "org.example.weather"] {
        let message = shown(reply(msgtype));
        assert_eq!(message.body, body, "{msgtype}");
        assert_eq!(
            preview_text(&message),
            "> <button> is the tag I mean keep this line",
            "{msgtype}"
        );
        assert_eq!(message.reply_to_event_id.as_deref(), Some("$q"));
        assert_eq!(found(reply(msgtype)).body, body, "{msgtype}");
    }
}

#[test]
fn a_message_that_only_looks_like_a_reply_keeps_its_quote() {
    let body = "> just a quote\n\nmine";
    assert_eq!(
        shown(json!({ "msgtype": "m.text", "body": body })).body,
        body
    );
}

#[test]
fn thread_fallback_reply_is_ignored_and_an_explicit_one_kept() {
    let relates_to = |is_falling_back| {
        json!({
            "rel_type": "m.thread",
            "event_id": "$root",
            "is_falling_back": is_falling_back,
            "m.in_reply_to": { "event_id": "$previous" },
        })
    };
    let in_thread = |is_falling_back| {
        shown(json!({
            "msgtype": "m.text",
            "body": "x",
            "m.relates_to": relates_to(is_falling_back),
        }))
        .reply_to_event_id
    };
    assert_eq!(in_thread(true), None);
    assert_eq!(in_thread(false).as_deref(), Some("$previous"));
}

#[test]
fn an_undecryptable_reply_still_says_what_it_replies_to() {
    let mut room = Room::new();
    room.apply_stored(stored_as(
        &encrypted(
            "$m",
            ALICE,
            1,
            Some(json!({ "m.in_reply_to": { "event_id": "$q" } })),
        ),
        crate::event::Encryption::Undecryptable,
    ));
    let shown = room.message("$m");
    assert!(shown.content == MessageContent::UnableToDecrypt);
    assert_eq!(shown.reply_to_event_id.as_deref(), Some("$q"));
    assert_eq!(shown.preview, MessagePreviewData::UnableToDecrypt);
    assert!(!shown.content.is_system());
}

#[test]
fn script_source_never_shows_nor_does_it_pass_for_formatting() {
    let message = shown(json!({
        "msgtype": "m.text",
        "body": "ab",
        "format": "org.matrix.custom.html",
        "formatted_body": "<p>a<script>alert(1)</script><STYLE>p{}</STYLE>b</p>",
    }));
    assert_eq!(message.formatted_body.as_deref(), Some("<p>ab</p>"));
}

#[test]
fn an_edit_whose_html_only_repeats_its_body_shows_as_plain_text() {
    let mut plain_html = edit("$e", ALICE, 2, "$m", "a  b");
    plain_html["content"]["m.new_content"]["format"] = json!("org.matrix.custom.html");
    plain_html["content"]["m.new_content"]["formatted_body"] = json!("a  b");
    let room = Room::with(&[text("$m", ALICE, 1, "x"), plain_html]);
    assert_eq!(room.message("$m").formatted_body, None);
}

#[test]
fn a_spoiler_repeated_in_the_body_is_replaced_by_its_fallback() {
    let message = shown(json!({
        "msgtype": "m.text",
        "body": "the butler did it",
        "format": "org.matrix.custom.html",
        "formatted_body": "the <span data-mx-spoiler=\"\">butler did it</span>",
    }));
    assert_eq!(message.body, "the [Spoiler]");
}

#[test]
fn state_events_read_as_system_messages_with_a_preview() {
    let mut name = event("m.room.name", "$s", ALICE, 1, json!({ "name": "Lobby" }));
    name["state_key"] = json!("");
    let shown = Room::with(&[name]).message("$s");
    assert!(shown.content.is_system());
    let Some(room_event) = shown.content.room_event() else {
        panic!("the state event is described");
    };
    assert_eq!(room_event.kind, RoomEventKind::RoomNameChanged);
    assert!(matches!(
        shown.preview,
        MessagePreviewData::RoomEvent { .. }
    ));
    assert_eq!(shown.content_kind, None);
    assert!(!shown.can_delete);
    assert!(!shown.can_pin);
    assert!(!shown.can_react);
}

#[test]
fn a_redacted_member_change_stays_a_fact_and_a_redacted_name_change_goes() {
    let mut join = event(
        "m.room.member",
        "$j",
        ALICE,
        1,
        json!({ "membership": "join" }),
    );
    join["state_key"] = json!(ALICE);
    let mut name = event("m.room.name", "$n", ALICE, 2, json!({ "name": "Lobby" }));
    name["state_key"] = json!("");
    let room = Room::with(&[
        join,
        name,
        redaction("$r1", ALICE, 3, "$j"),
        redaction("$r2", ALICE, 4, "$n"),
    ]);
    assert!(room.message("$j").content.room_event().is_some());
    assert!(room.item(&item_id("$n")).is_none());
}

fn projected_with(
    room: &Room,
    id: &ItemId,
    permissions: RoomMessagePermissions,
    pinned: &HashSet<String>,
) -> ChatMessageData {
    let ctx = ProjectionContext {
        permissions,
        ..projection_context(pinned)
    };
    match room.item(id) {
        Some(item) => project(&item, &ctx),
        None => panic!("{id:?} has no item"),
    }
}

#[test]
fn reacting_takes_the_power_level_of_reactions() {
    let levels = power_levels_of(json!({
        "events": { "m.reaction": 50 },
        "users": { MODERATOR: 50 },
    }));

    assert!(RoomMessagePermissions::from_power_levels(&levels, user(MODERATOR)).can_react);
    let member = RoomMessagePermissions::from_power_levels(&levels, user(ME));
    assert!(!member.can_react);
    assert!(member.can_send_room_message);
}

#[test]
fn permissions_decide_by_whose_message_it_is() {
    let room = Room::with(&[text("$own", ME, 1, "hi"), text("$other", ALICE, 2, "hi")]);
    let none = HashSet::new();
    let moderator = RoomMessagePermissions {
        can_redact_own: false,
        can_redact_others: true,
        can_send_room_message: false,
        can_pin: true,
        can_react: false,
    };
    let own = projected_with(&room, &item_id("$own"), moderator, &none);
    assert!(!own.can_delete);
    assert!(!own.can_edit);
    assert!(own.can_pin);
    assert!(!own.can_react);
    let other = projected_with(&room, &item_id("$other"), moderator, &none);
    assert!(other.can_delete);
    assert!(!other.can_edit);

    let member = RoomMessagePermissions::of_plain_member();
    let own = projected_with(&room, &item_id("$own"), member, &none);
    assert!(own.can_delete);
    assert!(own.can_edit);
    assert!(own.can_forward);
    assert!(!own.can_pin);
    assert!(own.can_react);
    assert!(!projected_with(&room, &item_id("$other"), member, &none).can_edit);
}

#[test]
fn pins_are_read_from_the_room() {
    let room = Room::with(&[text("$m", ALICE, 1, "hi")]);
    let pinned = HashSet::from(["$m".to_owned()]);
    let shown = projected_with(
        &room,
        &item_id("$m"),
        RoomMessagePermissions::of_plain_member(),
        &pinned,
    );
    assert!(shown.is_pinned);
}

#[test]
fn local_echoes_in_a_paused_queue_are_waiting() {
    let mut room = Room::new();
    room.aggregator.set_local_event(LocalEvent {
        transaction_id: "t1".into(),
        sender: user(ME).to_owned(),
        event_type: "m.room.message".to_owned(),
        content: json!({ "msgtype": "m.text", "body": "hi" }),
        timestamp: MilliSecondsSinceUnixEpoch(UInt::from(1_u32)),
        send_state: LocalSendState::Queued,
    });
    let pins = HashSet::new();
    let ctx = ProjectionContext {
        send_queue_paused: true,
        ..projection_context(&pins)
    };
    let Some(item) = room.item(&ItemId::Local("t1".into())) else {
        panic!("the row shows");
    };
    assert_eq!(
        project(&item, &ctx).send_state,
        Some(ChatMessageSendState::Waiting)
    );
}

struct Named;

impl Profiles for Named {
    fn profile(&self, user_id: &UserId) -> Option<Profile> {
        (user_id == user(ALICE)).then(|| Profile {
            display_name: Some("Alice".to_owned()),
            avatar_url: Some("mxc://localhost/alice".to_owned()),
        })
    }
}

struct Details;

impl ItemDetails for Details {
    fn reply_details(&self, _: &str) -> ChatReplyDetailsData {
        ChatReplyDetailsData::Pending
    }

    fn thread_summary(&self, _: &EventId) -> Option<ChatThreadSummaryData> {
        Some(ChatThreadSummaryData {
            num_replies: 3,
            latest_reply: None,
        })
    }

    fn read_receipts(&self, _: &EventId) -> Vec<ChatReadReceiptData> {
        vec![ChatReadReceiptData {
            user_id: BOB.to_owned(),
            timestamp: None,
        }]
    }
}

#[test]
fn profiles_and_details_come_from_the_caller_and_unknown_senders_show_their_localpart() {
    let room = Room::with(&[
        text("$a", ALICE, 1, "hi"),
        text("$b", BOB, 2, "hi"),
        message(
            "$r",
            ALICE,
            3,
            json!({
                "msgtype": "m.text",
                "body": "x",
                "m.relates_to": { "m.in_reply_to": { "event_id": "$a" } },
            }),
        ),
    ]);
    let pins = HashSet::new();
    let ctx = ProjectionContext {
        profiles: &Named,
        details: &Details,
        ..projection_context(&pins)
    };
    let of = |id: &str| match room.item(&item_id(id)) {
        Some(item) => project(&item, &ctx),
        None => panic!("{id} has no item"),
    };
    let known = of("$a");
    assert_eq!(known.sender_name, "Alice");
    assert_eq!(
        known.sender_avatar_url.as_deref(),
        Some("mxc://localhost/alice")
    );
    assert_eq!(known.read_receipts.len(), 1);
    assert_eq!(
        known.thread_summary.map(|summary| summary.num_replies),
        Some(3)
    );
    assert_eq!(of("$b").sender_name, "bob");
    assert!(matches!(
        of("$r").reply_details,
        Some(ChatReplyDetailsData::Pending)
    ));
}

#[test]
fn a_deleter_shows_by_their_room_name() {
    let room = Room::with(&[text("$m", BOB, 1, "hi"), redaction("$r", ALICE, 2, "$m")]);
    let pins = HashSet::new();
    let ctx = ProjectionContext {
        profiles: &Named,
        ..projection_context(&pins)
    };
    let Some(item) = room.item(&item_id("$m")) else {
        panic!("the message has an item");
    };
    let deleted = project(&item, &ctx);
    assert_eq!(
        deleted
            .content
            .redaction()
            .and_then(|deleted| deleted.redacted_by_name.as_deref()),
        Some("Alice")
    );
}

#[test]
fn thread_previews_read_like_the_room_list() {
    let room = Room::with(&[
        text("$m", ALICE, 1, "original"),
        edit("$e", ALICE, 2, "$m", "edited"),
    ]);
    let Some(item) = room.item(&item_id("$m")) else {
        panic!("the message has an item");
    };
    let preview = thread_event_preview(&item, &NoProfiles);
    assert_eq!(preview.event_id.as_deref(), Some("$m"));
    assert_eq!(preview.sender_name, "alice");
    let MessagePreviewData::Text { body, .. } = preview.preview else {
        panic!("a text message previews as text");
    };
    assert_eq!(body, "edited");
}

#[test]
fn a_message_carries_the_previews_its_sender_bundled() {
    let previews = |message: &ChatMessageData| {
        message.link_previews.as_ref().map(|previews| {
            previews
                .iter()
                .map(|preview| preview.title.clone().unwrap_or_default())
                .collect::<Vec<_>>()
        })
    };
    let bundled = shown(json!({
        "msgtype": "m.text",
        "body": "https://example.org/",
        "m.url_previews": [{ "matched_url": "https://example.org/", "og:title": "Example" }],
    }));
    let plain = shown(json!({ "msgtype": "m.text", "body": "https://example.org/" }));

    assert_eq!(previews(&bundled), Some(vec!["Example".to_owned()]));
    assert_eq!(previews(&plain), None);
}

#[test]
fn an_edit_brings_its_own_previews_and_drops_the_original_ones() {
    let mut replacement = edit("$e", ALICE, 2, "$m", "https://example.net/");
    replacement["content"]["m.new_content"]["m.url_previews"] = json!([]);
    let room = Room::with(&[
        message(
            "$m",
            ALICE,
            1,
            json!({
                "msgtype": "m.text",
                "body": "https://example.org/",
                "m.url_previews": [{ "matched_url": "https://example.org/", "og:title": "Old" }],
            }),
        ),
        replacement,
    ]);

    assert_eq!(room.message("$m").link_previews, Some(Vec::new()));
}
