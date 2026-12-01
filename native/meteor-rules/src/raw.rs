//! Reads of an event as it came, for whoever only has to tell what kind of
//! event it is before deciding whether to read it. There are two, and each
//! caller picks one:
//!
//! - The functions peek at the one field they ask for. Nothing else of the
//!   event has to be well-formed, and of a key the event repeats the last
//!   one counts. They are for hints: whether something may have changed,
//!   whether an event is worth a closer look.
//! - The heads read their fields as a parse of the whole event does, which
//!   takes no event that repeats one of them. They are for whoever files an
//!   event under what the head says or acts on it: an event that names two
//!   types is not kept as the second while everything parsing it refuses it.

use ruma::serde::Raw;
use serde::Deserialize;

/// The type of any kind of event: timeline, state, account data, to-device.
pub fn event_type<T>(raw: &Raw<T>) -> Option<String> {
    raw.get_field::<String>("type").ok().flatten()
}

pub fn has_type<T>(raw: &Raw<T>, wanted: &str) -> bool {
    event_type(raw).as_deref() == Some(wanted)
}

/// Whether the event is a state event, wherever it came in.
pub fn is_state<T>(raw: &Raw<T>) -> bool {
    matches!(raw.get_field::<String>("state_key"), Ok(Some(_)))
}

/// The one type of an event.
#[derive(Deserialize)]
pub struct TypeHead {
    #[serde(rename = "type")]
    pub event_type: String,
}

impl TypeHead {
    pub fn of<T>(raw: &Raw<T>) -> Option<Self> {
        raw.deserialize_as_unchecked().ok()
    }
}

/// The one state key of an event, which makes it a state event.
#[derive(Deserialize)]
pub struct StateKeyHead {
    pub state_key: Option<String>,
}

impl StateKeyHead {
    pub fn of<T>(raw: &Raw<T>) -> Option<Self> {
        raw.deserialize_as_unchecked().ok()
    }

    pub fn is_state<T>(raw: &Raw<T>) -> bool {
        Self::of(raw).is_some_and(|head| head.state_key.is_some())
    }
}

/// The type of an event along with the state key that makes it a state
/// event, for telling apart the events of a response in one read each.
#[derive(Deserialize)]
pub struct RawHead {
    #[serde(rename = "type")]
    pub event_type: String,
    pub state_key: Option<String>,
}

impl RawHead {
    pub fn of<T>(raw: &Raw<T>) -> Option<Self> {
        raw.deserialize_as_unchecked().ok()
    }
}

#[cfg(test)]
mod tests {
    use super::{RawHead, StateKeyHead, TypeHead, event_type, has_type, is_state};
    use ruma::{events::AnySyncTimelineEvent, serde::Raw};
    use serde_json::{Value, json, value::RawValue};

    fn raw(event: &Value) -> Raw<AnySyncTimelineEvent> {
        match Raw::new(event) {
            Ok(raw) => raw.cast_unchecked(),
            Err(error) => panic!("static JSON serializes: {error}"),
        }
    }

    #[test]
    fn a_peek_reads_its_field_whatever_else_the_event_holds() {
        let odd = raw(&json!({ "type": "m.room.member", "state_key": 5, "sender": [] }));
        assert_eq!(event_type(&odd).as_deref(), Some("m.room.member"));
        assert!(has_type(&odd, "m.room.member"));
        assert!(!is_state(&odd));
        assert!(RawHead::of(&odd).is_none());
    }

    #[test]
    fn an_event_without_a_type_has_none() {
        assert_eq!(event_type(&raw(&json!({ "state_key": "" }))), None);
        assert_eq!(event_type(&raw(&json!({ "type": 1 }))), None);
        assert_eq!(event_type(&raw(&json!("m.room.message"))), None);
        assert!(is_state(&raw(&json!({ "state_key": "" }))));
    }

    #[test]
    fn the_head_tells_state_from_other_events() {
        let state = RawHead::of(&raw(&json!({ "type": "m.room.name", "state_key": "" })));
        assert!(state.is_some_and(
            |head| head.event_type == "m.room.name" && head.state_key.as_deref() == Some("")
        ));
        let message = RawHead::of(&raw(&json!({ "type": "m.room.message" })));
        assert!(message.is_some_and(|head| head.state_key.is_none()));
    }

    /// As it came off the wire: a `Value` would have merged the keys.
    fn wire(event: &str) -> Raw<AnySyncTimelineEvent> {
        match RawValue::from_string(event.to_owned()) {
            Ok(json) => Raw::from_json(json),
            Err(error) => panic!("static JSON parses: {error}"),
        }
    }

    #[test]
    fn a_repeated_key_is_the_last_to_a_peek_and_no_event_to_a_head() {
        let two_types = wire(r#"{"type":"com.example.other","type":"m.ignored_user_list"}"#);
        assert_eq!(
            event_type(&two_types).as_deref(),
            Some("m.ignored_user_list")
        );
        assert!(TypeHead::of(&two_types).is_none());
        assert!(RawHead::of(&two_types).is_none());

        let two_keys = wire(r#"{"type":"m.room.name","state_key":"a","state_key":""}"#);
        assert!(is_state(&two_keys));
        assert!(!StateKeyHead::is_state(&two_keys));
        assert!(RawHead::of(&two_keys).is_none());
        assert!(TypeHead::of(&two_keys).is_some());
    }

    #[test]
    fn a_head_and_a_peek_agree_on_every_other_event() {
        let events = [
            r#"{"type":"m.room.name","state_key":""}"#,
            r#"{"type":"m.room.message"}"#,
            r#"{"type":"m.room.message","state_key":null}"#,
            r#"{"type":"m.room.message","state_key":5}"#,
            r#"{"type":null,"state_key":""}"#,
            r#"{"type":5}"#,
            r#"{"state_key":""}"#,
            r#"{"type":"m.tag","content":{"type":"inner","state_key":"inner"},"more":[1]}"#,
            r#"{}"#,
            r#""m.room.message""#,
            r#"null"#,
            r#"7"#,
        ];
        for event in events {
            let raw = wire(event);
            let head = TypeHead::of(&raw).map(|head| head.event_type);
            assert_eq!(head, event_type(&raw), "{event}");
            assert_eq!(StateKeyHead::is_state(&raw), is_state(&raw), "{event}");
        }
    }

    /// What a derived parse has always taken: exactly its fields, in their
    /// order.
    #[test]
    fn a_head_reads_an_array_as_its_fields_in_order() {
        let listed = wire(r#"["m.room.name",""]"#);
        assert_eq!(event_type(&listed), None);
        assert!(!is_state(&listed));
        assert!(RawHead::of(&listed).is_some_and(|head| head.state_key.is_some()));
        assert!(TypeHead::of(&listed).is_none());
        let named = TypeHead::of(&wire(r#"["m.room.name"]"#));
        assert!(named.is_some_and(|head| head.event_type == "m.room.name"));
        assert!(StateKeyHead::is_state(&wire(r#"[""]"#)));
    }
}
