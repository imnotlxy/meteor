//! Which messages mention the user or match one of their keyword push rules.
//!
//! A message is judged by what it says now, under the current push rules:
//! an edit can add or remove a mention, and rules and display names change
//! after a message arrived.

use ruma::{
    events::AnySyncTimelineEvent,
    push::{Action, PushConditionRoomCtx, Ruleset},
    serde::Raw,
};
use serde_json::Value;
use std::{
    pin::pin,
    task::{Context, Poll, Waker},
};

/// What push rules need of the room and the account.
pub struct PushEvaluator {
    pub ruleset: Ruleset,
    pub room: PushConditionRoomCtx,
}

impl PushEvaluator {
    /// `event` as [`current_event`] returns it.
    pub fn highlights(&self, event: &Raw<AnySyncTimelineEvent>) -> bool {
        // `get_actions` only suspends in the thread subscription condition,
        // and only on the lookup a room context may be given; this one has
        // none, so a single poll finishes it and projections can stay
        // synchronous.
        let actions = pin!(self.ruleset.get_actions(event, &self.room));
        match actions.poll(&mut Context::from_waker(Waker::noop())) {
            Poll::Ready(actions) => actions.iter().any(Action::is_highlight),
            Poll::Pending => false,
        }
    }
}

/// `original` with the content `latest_edit` replaces it with, which is what
/// the timeline shows; the edit itself only carries the mentions it adds and
/// a fallback body starting with "*".
pub fn current_event(
    original: &Raw<AnySyncTimelineEvent>,
    latest_edit: Option<&Raw<AnySyncTimelineEvent>>,
) -> Option<Raw<AnySyncTimelineEvent>> {
    let new_content = latest_edit.and_then(|edit| {
        edit.get_field::<Value>("content")
            .ok()
            .flatten()?
            .get_mut("m.new_content")
            .map(Value::take)
    });
    let Some(new_content) = new_content else {
        return Some(original.clone());
    };
    let mut current: Value = serde_json::from_str(original.json().get()).ok()?;
    *current.get_mut("content")? = new_content;
    Raw::new(&current).ok().map(Raw::cast_unchecked)
}

#[cfg(test)]
mod tests {
    use super::{PushEvaluator, current_event};
    use ruma::{
        events::AnySyncTimelineEvent,
        owned_room_id, owned_user_id,
        push::{Action, NewPatternedPushRule, NewPushRule, PushConditionRoomCtx, Ruleset, Tweak},
        serde::Raw,
        uint,
    };
    use serde_json::{Value, json};

    const ME: &str = "@me:localhost";

    fn evaluator() -> PushEvaluator {
        let me = owned_user_id!("@me:localhost");
        PushEvaluator {
            ruleset: Ruleset::server_default(&me),
            room: PushConditionRoomCtx::new(
                owned_room_id!("!room:localhost"),
                uint!(5),
                me,
                "Me".to_owned(),
            ),
        }
    }

    fn raw(event: &Value) -> Raw<AnySyncTimelineEvent> {
        match Raw::new(event) {
            Ok(raw) => raw.cast_unchecked(),
            Err(error) => panic!("static JSON serializes: {error}"),
        }
    }

    fn message(content: Value) -> Value {
        json!({
            "type": "m.room.message",
            "event_id": "$event",
            "sender": "@other:localhost",
            "origin_server_ts": 1,
            "content": content,
        })
    }

    fn mention() -> Value {
        json!({ "msgtype": "m.text", "body": "hey", "m.mentions": { "user_ids": [ME] } })
    }

    fn plain() -> Value {
        json!({ "msgtype": "m.text", "body": "hello" })
    }

    fn edit(new_content: Value) -> Value {
        message(json!({
            "msgtype": "m.text",
            "body": "* hey",
            "m.mentions": { "user_ids": [ME] },
            "m.new_content": new_content,
            "m.relates_to": { "rel_type": "m.replace", "event_id": "$event" },
        }))
    }

    fn shown(original: &Value, edit: Option<&Value>) -> Raw<AnySyncTimelineEvent> {
        let edit = edit.map(raw);
        match current_event(&raw(original), edit.as_ref()) {
            Some(event) => event,
            None => panic!("the events have content"),
        }
    }

    #[test]
    fn a_mention_highlights() {
        assert!(evaluator().highlights(&raw(&message(mention()))));
        assert!(!evaluator().highlights(&raw(&message(plain()))));
    }

    #[test]
    fn an_edit_highlights_by_what_the_message_says_now() {
        let added = edit(mention());
        let removed = edit(plain());
        assert!(evaluator().highlights(&shown(&message(plain()), Some(&added))));
        assert!(!evaluator().highlights(&shown(&message(mention()), Some(&removed))));
    }

    #[test]
    fn a_new_keyword_rule_applies_to_messages_at_hand() {
        let mut evaluator = evaluator();
        let event = raw(&message(plain()));
        assert!(!evaluator.highlights(&event));

        let rule = NewPushRule::Content(NewPatternedPushRule::new(
            "hello".to_owned(),
            "hello".to_owned(),
            vec![
                Action::Notify,
                Action::SetTweak(Tweak::Highlight(true.into())),
            ],
        ));
        if let Err(error) = evaluator.ruleset.insert(rule, None, None) {
            panic!("inserting the keyword rule failed: {error:?}");
        }
        assert!(evaluator.highlights(&event));
    }
}
