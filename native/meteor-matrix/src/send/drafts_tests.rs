use super::{DRAFT_PREVIEW_MAX_CHARS, draft_wording, encoded, preview_of, readable};
use meteor_dto::{ComposerDraftData, ComposerDraftSlotData, ComposerDraftTargetData};
use serde_json::json;

use ComposerDraftSlotData::{Edit, Message};

fn data(text: &str, target: Option<ComposerDraftTargetData>) -> ComposerDraftData {
    ComposerDraftData {
        plain_text: text.to_owned(),
        html_text: Some(format!("<b>{text}</b>")),
        target,
    }
}

fn reply(event_id: &str) -> Option<ComposerDraftTargetData> {
    Some(ComposerDraftTargetData::Reply {
        event_id: event_id.to_owned(),
    })
}

fn edit(event_id: &str) -> Option<ComposerDraftTargetData> {
    Some(ComposerDraftTargetData::Edit {
        event_id: event_id.to_owned(),
    })
}

fn stored(slot: ComposerDraftSlotData, data: ComposerDraftData) -> Vec<u8> {
    match encoded(slot, data) {
        Ok(Some(stored)) => stored,
        other => panic!("the draft wasn't stored: {other:?}"),
    }
}

#[test]
fn message_targets_survive_the_round_trip() {
    for target in [None, reply("$reply:localhost")] {
        let original = data("hi", target);
        let bytes = stored(Message, original.clone());
        assert_eq!(readable(Message, &bytes), Some(original));
    }
}

#[test]
fn edit_draft_survives_the_round_trip() {
    let original = data("fixed", edit("$edit:localhost"));
    let bytes = stored(Edit, original.clone());
    assert_eq!(readable(Edit, &bytes), Some(original));
}

#[test]
fn message_slot_holds_no_edits() {
    assert!(encoded(Message, data("hi", edit("$edit:localhost"))).is_err());
    let bytes = stored(Edit, data("hi", edit("$edit:localhost")));
    assert_eq!(readable(Message, &bytes), None);
}

#[test]
fn blank_composer_removes_the_draft() {
    assert!(matches!(encoded(Message, data("  \n ", None)), Ok(None)));
    assert!(matches!(
        encoded(Message, ComposerDraftData::default()),
        Ok(None)
    ));
    assert!(matches!(
        encoded(Edit, data(" ", edit("$edit:localhost"))),
        Ok(None)
    ));
}

#[test]
fn invalid_target_is_rejected() {
    assert!(encoded(Message, data("hi", reply("not-an-event"))).is_err());
    assert!(encoded(Edit, data("hi", edit("not-an-event"))).is_err());
    assert!(encoded(Edit, data("hi", None)).is_err());
    assert!(encoded(Edit, data("hi", reply("$reply:localhost"))).is_err());
}

#[test]
fn an_unreadable_draft_is_like_none() {
    assert_eq!(readable(Message, b"not json"), None);
    assert_eq!(draft_wording(b"not json"), None);
}

#[test]
fn draft_data_serializes_for_dart() {
    let draft = data("hi", edit("$edit:localhost"));
    let value = serde_json::to_value(&draft).unwrap_or_default();
    assert_eq!(
        value,
        json!({
            "plainText": "hi",
            "htmlText": "<b>hi</b>",
            "target": { "kind": "edit", "eventId": "$edit:localhost" },
        })
    );
    let parsed: Result<ComposerDraftData, _> = serde_json::from_value(value);
    assert!(parsed.is_ok_and(|parsed| parsed == draft));
}

#[test]
fn preview_is_a_single_trimmed_line() {
    assert_eq!(
        preview_of("  hello\n\nworld  ").as_deref(),
        Some("hello world")
    );
    assert_eq!(preview_of(" \n "), None);
    let long = "x".repeat(DRAFT_PREVIEW_MAX_CHARS + 20);
    assert_eq!(
        preview_of(&long).map(|preview| preview.chars().count()),
        Some(DRAFT_PREVIEW_MAX_CHARS)
    );
}

#[test]
fn the_room_list_shows_the_message_being_written() {
    let bytes = stored(Message, data("  half a\nthought ", None));

    assert_eq!(draft_wording(&bytes).as_deref(), Some("half a thought"));
}
