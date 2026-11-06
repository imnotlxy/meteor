//! Which events may replace a message.
//!
//! Anyone can send an event with an `m.replace` relation, and an edit shown
//! as the message puts words in its sender's mouth (CVE-2026-45057). So
//! nothing that shows a message, the room list preview included, takes an
//! edit without [`check_replacement`].

use ruma::{EventId, MilliSecondsSinceUnixEpoch, events::AnySyncTimelineEvent, serde::Raw};
use serde::Deserialize;
use serde_json::{Map, Value};

/// An event as it was received, and whether it was encrypted then: an
/// encrypted message is only replaced by something equally confidential.
#[derive(Clone, Copy)]
pub struct EditEvent<'a> {
    pub raw: &'a Raw<AnySyncTimelineEvent>,
    pub encrypted: bool,
}

/// What deciding between the edits of a message takes from one of them.
pub struct EditCandidate<'a> {
    pub event: EditEvent<'a>,
    pub ts: MilliSecondsSinceUnixEpoch,
    pub event_id: &'a EventId,
}

/// The edits of `original` that count, the latest first: the first one a
/// caller can show is the one in effect. Timestamps decide and not the order
/// of arrival, so that everything showing a message settles on the same edit,
/// with the event ID breaking ties.
pub fn valid_edits_latest_first<'a, T: 'a>(
    original: EditEvent<'_>,
    candidates: impl IntoIterator<Item = &'a T>,
    describe: impl Fn(&'a T) -> EditCandidate<'a>,
) -> impl Iterator<Item = &'a T> {
    let mut candidates: Vec<_> = candidates
        .into_iter()
        .map(|candidate| (candidate, describe(candidate)))
        .collect();
    candidates.sort_by(|(_, a), (_, b)| (b.ts, b.event_id).cmp(&(a.ts, a.event_id)));
    candidates
        .into_iter()
        .filter(move |(_, edit)| check_replacement(original, edit.event).is_ok())
        .map(|(candidate, _)| candidate)
}

/// Why a replacement does not count.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InvalidEdit {
    Malformed,
    DifferentSender,
    NotAReplacementOfTheOriginal,
    DifferentType,
    StateEvent,
    OriginalIsAnEdit,
    MissingNewContent,
    NotEncrypted,
}

#[derive(Deserialize)]
struct Header {
    event_id: String,
    sender: String,
    #[serde(rename = "type")]
    event_type: String,
    state_key: Option<Value>,
    #[serde(default)]
    content: Map<String, Value>,
}

impl Header {
    fn parse(raw: &Raw<AnySyncTimelineEvent>) -> Result<Self, InvalidEdit> {
        serde_json::from_str(raw.json().get()).map_err(|_| InvalidEdit::Malformed)
    }

    fn replaced_event_id(&self) -> Option<&str> {
        let relation = self.content.get("m.relates_to")?;
        (relation.get("rel_type")?.as_str()? == "m.replace")
            .then(|| relation.get("event_id")?.as_str())
            .flatten()
    }
}

/// The rules of the [spec](https://spec.matrix.org/latest/client-server-api/#validity-of-replacement-events).
/// `m.new_content` is required of plaintext replacements too, though the spec
/// only asks it of encrypted ones: without it they have nothing to show.
pub fn check_replacement(
    original: EditEvent<'_>,
    replacement: EditEvent<'_>,
) -> Result<(), InvalidEdit> {
    let target = Header::parse(original.raw)?;
    let edit = Header::parse(replacement.raw)?;
    if target.sender != edit.sender {
        return Err(InvalidEdit::DifferentSender);
    }
    if edit.replaced_event_id() != Some(target.event_id.as_str()) {
        return Err(InvalidEdit::NotAReplacementOfTheOriginal);
    }
    if target.event_type != edit.event_type {
        return Err(InvalidEdit::DifferentType);
    }
    if target.state_key.is_some() || edit.state_key.is_some() {
        return Err(InvalidEdit::StateEvent);
    }
    if target.replaced_event_id().is_some() {
        return Err(InvalidEdit::OriginalIsAnEdit);
    }
    if !edit
        .content
        .get("m.new_content")
        .is_some_and(Value::is_object)
    {
        return Err(InvalidEdit::MissingNewContent);
    }
    if original.encrypted && !replacement.encrypted {
        return Err(InvalidEdit::NotEncrypted);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{
        EditCandidate, EditEvent, InvalidEdit, check_replacement, valid_edits_latest_first,
    };
    use ruma::{EventId, MilliSecondsSinceUnixEpoch, events::AnySyncTimelineEvent, serde::Raw};
    use serde_json::{Value, json};

    const ALICE: &str = "@alice:localhost";

    struct Candidate {
        raw: Raw<AnySyncTimelineEvent>,
        ts: MilliSecondsSinceUnixEpoch,
        event_id: ruma::OwnedEventId,
    }

    fn candidate(id: &str, ts: u32, sender: &str) -> Candidate {
        let mut event = edit();
        event["event_id"] = json!(id);
        event["sender"] = json!(sender);
        Candidate {
            raw: raw(&event),
            ts: MilliSecondsSinceUnixEpoch(ts.into()),
            event_id: EventId::parse(id).unwrap_or_else(|error| panic!("{id}: {error}")),
        }
    }

    fn picked(candidates: &[Candidate]) -> Vec<&str> {
        let original = raw(&original());
        let original = EditEvent {
            raw: &original,
            encrypted: false,
        };
        valid_edits_latest_first(original, candidates, |edit: &Candidate| EditCandidate {
            event: EditEvent {
                raw: &edit.raw,
                encrypted: false,
            },
            ts: edit.ts,
            event_id: &edit.event_id,
        })
        .map(|edit| edit.event_id.as_str())
        .collect()
    }

    #[test]
    fn the_timestamp_orders_edits_whatever_order_they_came_in() {
        let edits = [
            candidate("$newest", 9, ALICE),
            candidate("$oldest", 3, ALICE),
            candidate("$middle", 5, ALICE),
        ];
        assert_eq!(picked(&edits), ["$newest", "$middle", "$oldest"]);
    }

    #[test]
    fn the_event_id_settles_edits_of_the_same_moment() {
        let edits = [candidate("$a", 5, ALICE), candidate("$b", 5, ALICE)];
        assert_eq!(picked(&edits), ["$b", "$a"]);
    }

    #[test]
    fn an_invalid_edit_does_not_take_the_place_of_a_valid_one() {
        let edits = [
            candidate("$valid", 3, ALICE),
            candidate("$forged", 9, "@mallory:localhost"),
        ];
        assert_eq!(picked(&edits), ["$valid"]);
    }

    fn raw(event: &Value) -> Raw<AnySyncTimelineEvent> {
        match Raw::new(event) {
            Ok(raw) => raw.cast_unchecked(),
            Err(error) => panic!("static JSON serializes: {error}"),
        }
    }

    fn original() -> Value {
        json!({
            "type": "m.room.message",
            "event_id": "$original",
            "sender": ALICE,
            "origin_server_ts": 1,
            "content": { "msgtype": "m.text", "body": "hi" },
        })
    }

    fn edit() -> Value {
        json!({
            "type": "m.room.message",
            "event_id": "$edit",
            "sender": ALICE,
            "origin_server_ts": 2,
            "content": {
                "msgtype": "m.text",
                "body": "* hello",
                "m.new_content": { "msgtype": "m.text", "body": "hello" },
                "m.relates_to": { "rel_type": "m.replace", "event_id": "$original" },
            },
        })
    }

    fn check(original: &Value, edit: &Value) -> Result<(), InvalidEdit> {
        check_encrypted(original, false, edit, false)
    }

    fn check_encrypted(
        original: &Value,
        original_encrypted: bool,
        edit: &Value,
        edit_encrypted: bool,
    ) -> Result<(), InvalidEdit> {
        let (original, edit) = (raw(original), raw(edit));
        check_replacement(
            EditEvent {
                raw: &original,
                encrypted: original_encrypted,
            },
            EditEvent {
                raw: &edit,
                encrypted: edit_encrypted,
            },
        )
    }

    #[test]
    fn an_edit_by_the_sender_of_the_same_type_is_valid() {
        assert_eq!(check(&original(), &edit()), Ok(()));
    }

    #[test]
    fn someone_else_cannot_edit_a_message() {
        let mut forged = edit();
        forged["sender"] = json!("@mallory:localhost");
        assert_eq!(
            check(&original(), &forged),
            Err(InvalidEdit::DifferentSender)
        );
    }

    #[test]
    fn an_edit_of_another_event_or_of_no_event_does_not_count() {
        let mut other = edit();
        other["content"]["m.relates_to"]["event_id"] = json!("$other");
        assert_eq!(
            check(&original(), &other),
            Err(InvalidEdit::NotAReplacementOfTheOriginal)
        );
        let mut annotation = edit();
        annotation["content"]["m.relates_to"]["rel_type"] = json!("m.annotation");
        assert_eq!(
            check(&original(), &annotation),
            Err(InvalidEdit::NotAReplacementOfTheOriginal)
        );
    }

    #[test]
    fn an_edit_cannot_change_the_event_type() {
        let mut sticker = edit();
        sticker["type"] = json!("m.sticker");
        assert_eq!(
            check(&original(), &sticker),
            Err(InvalidEdit::DifferentType)
        );
    }

    #[test]
    fn state_events_are_not_edited() {
        let mut state = edit();
        state["state_key"] = json!("");
        assert_eq!(check(&original(), &state), Err(InvalidEdit::StateEvent));
        let mut state = original();
        state["state_key"] = json!("");
        assert_eq!(check(&state, &edit()), Err(InvalidEdit::StateEvent));
    }

    #[test]
    fn an_edit_cannot_be_edited() {
        let mut edit_of_an_edit = edit();
        edit_of_an_edit["event_id"] = json!("$original");
        edit_of_an_edit["content"]["m.relates_to"]["event_id"] = json!("$first");
        let mut second = edit();
        second["event_id"] = json!("$second");
        assert_eq!(
            check(&edit_of_an_edit, &second),
            Err(InvalidEdit::OriginalIsAnEdit)
        );
    }

    #[test]
    fn a_replacement_needs_new_content() {
        for missing in [Value::Null, json!("text")] {
            let mut edit = edit();
            edit["content"]["m.new_content"] = missing;
            assert_eq!(
                check(&original(), &edit),
                Err(InvalidEdit::MissingNewContent)
            );
        }
    }

    #[test]
    fn a_plaintext_event_cannot_replace_an_encrypted_one() {
        assert_eq!(
            check_encrypted(&original(), true, &edit(), false),
            Err(InvalidEdit::NotEncrypted)
        );
        assert_eq!(check_encrypted(&original(), true, &edit(), true), Ok(()));
        assert_eq!(check_encrypted(&original(), false, &edit(), true), Ok(()));
    }

    #[test]
    fn malformed_events_are_rejected_rather_than_trusted() {
        let mut no_sender = edit();
        no_sender["sender"] = Value::Null;
        assert_eq!(check(&original(), &no_sender), Err(InvalidEdit::Malformed));
        let mut no_content = edit();
        no_content["content"] = json!("not an object");
        assert_eq!(check(&original(), &no_content), Err(InvalidEdit::Malformed));
    }
}
