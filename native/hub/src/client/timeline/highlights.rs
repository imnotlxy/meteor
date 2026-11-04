//! Which messages of a timeline mention the user or match one of their
//! keyword push rules.
//!
//! The SDK flags an event as highlighted only from the push actions computed
//! when it arrived: an edit that adds or removes a mention keeps the flag of
//! the original, and changed push rules or a new display name leave every
//! loaded message as it was. Each timeline therefore evaluates its messages
//! itself, with what the message says now and the current push rules, and
//! the synchronous projection reads the result.

use futures_util::{StreamExt, stream::BoxStream};
use matrix_sdk::{
    Room,
    event_handler::EventHandlerSubscriber,
    room::PushContext,
    ruma::{
        OwnedEventId,
        events::{AnySyncTimelineEvent, push_rules::PushRulesEvent},
        push::{Action, PushConditionRoomCtx, Ruleset},
        serde::Raw,
    },
};
use matrix_sdk_ui::timeline::{EventTimelineItem, TimelineItem};
use std::collections::HashSet;

/// What a [`PushContext`] was built from, so a context that would evaluate
/// every message the same as before is not applied again.
#[derive(PartialEq)]
struct ContextKey {
    ruleset: String,
    display_name: String,
    member_count: u64,
    /// Ruma's power levels context implements neither `PartialEq` nor
    /// `Serialize`; its debug output still names every field.
    power_levels: String,
}

struct Evaluation {
    context: PushContext,
    key: ContextKey,
}

/// The highlighted events of one timeline.
#[derive(Default)]
pub(in crate::client) struct Highlights {
    /// `None` until the room has what push rules need, such as the user's
    /// own membership; the SDK's flags stand in meanwhile.
    evaluation: Option<Evaluation>,
    highlighted: HashSet<OwnedEventId>,
}

impl Highlights {
    /// The user's own messages are never highlighted, even when they
    /// mention themselves.
    pub(in crate::client) fn is_highlighted(&self, event: &EventTimelineItem) -> bool {
        if event.is_own() {
            return false;
        }
        match self.evaluation {
            None => event.is_highlighted(),
            Some(_) => event
                .event_id()
                .is_some_and(|event_id| self.highlighted.contains(event_id)),
        }
    }

    /// Reads the room's push context again and, if it changed, evaluates
    /// every one of `items` with it. Returns whether that changed which of
    /// them are highlighted.
    pub(in crate::client) async fn follow_context(
        &mut self,
        room: &Room,
        items: &[impl AsRef<TimelineItem>],
    ) -> bool {
        let Some((context, key)) = current_context(room).await else {
            return false;
        };
        self.adopt(context, key, items).await
    }

    async fn adopt(
        &mut self,
        context: PushContext,
        key: ContextKey,
        items: &[impl AsRef<TimelineItem>],
    ) -> bool {
        if self
            .evaluation
            .as_ref()
            .is_some_and(|evaluation| evaluation.key == key)
        {
            return false;
        }
        let previous = items
            .iter()
            .filter_map(|item| item.as_ref().as_event())
            .filter(|event| self.is_highlighted(event))
            .filter_map(EventTimelineItem::event_id)
            .map(ToOwned::to_owned)
            .collect::<HashSet<_>>();
        self.evaluation = Some(Evaluation { context, key });
        self.highlighted.clear();
        self.evaluate(items.iter().map(AsRef::as_ref)).await;
        let next = items
            .iter()
            .filter_map(|item| item.as_ref().as_event())
            .filter(|event| self.is_highlighted(event))
            .filter_map(EventTimelineItem::event_id)
            .map(ToOwned::to_owned)
            .collect::<HashSet<_>>();
        previous != next
    }

    /// Evaluates `items` as they are now, e.g. those a timeline diff brings,
    /// which may be an edit or a decryption of a message evaluated before.
    pub(in crate::client) async fn evaluate<'a>(
        &mut self,
        items: impl IntoIterator<Item = &'a TimelineItem>,
    ) {
        let Some(evaluation) = &self.evaluation else {
            return;
        };
        for event in items.into_iter().filter_map(TimelineItem::as_event) {
            let Some(event_id) = event.event_id() else {
                continue;
            };
            if highlights(&evaluation.context, event).await {
                self.highlighted.insert(event_id.to_owned());
            } else {
                self.highlighted.remove(event_id);
            }
        }
    }
}

async fn current_context(room: &Room) -> Option<(PushContext, ContextKey)> {
    let room_ctx = room.push_condition_room_ctx().await.ok()??;
    let ruleset = room.client().account().push_rules().await.ok()?;
    let key = context_key(&room_ctx, &ruleset)?;
    Some((PushContext::new(room_ctx, ruleset), key))
}

fn context_key(room_ctx: &PushConditionRoomCtx, ruleset: &Ruleset) -> Option<ContextKey> {
    Some(ContextKey {
        ruleset: serde_json::to_string(ruleset).ok()?,
        display_name: room_ctx.user_display_name.clone(),
        member_count: room_ctx.member_count.into(),
        power_levels: format!("{:?}", room_ctx.power_levels),
    })
}

async fn highlights(context: &PushContext, event: &EventTimelineItem) -> bool {
    if event.is_own() || event.content().is_redacted() {
        return false;
    }
    let Some(current) = current_event_json(event) else {
        return false;
    };
    context
        .for_event(&current)
        .await
        .iter()
        .any(Action::is_highlight)
}

/// The original event with the content its latest edit replaces it with,
/// which is what the timeline shows; the edit event itself only carries the
/// mentions it adds and a fallback body starting with "*".
fn current_event_json(event: &EventTimelineItem) -> Option<Raw<AnySyncTimelineEvent>> {
    let original = event.original_json()?;
    let new_content = event.latest_edit_json().and_then(|edit| {
        edit.get_field::<serde_json::Value>("content")
            .ok()
            .flatten()?
            .get_mut("m.new_content")
            .map(serde_json::Value::take)
    });
    let Some(new_content) = new_content else {
        return Some(original.clone());
    };
    let mut current = original.deserialize_as::<serde_json::Value>().ok()?;
    current["content"] = new_content;
    Raw::new(&current).ok().map(Raw::cast_unchecked)
}

/// Yields whenever sync brings changed push rules, from here or another
/// device. The handler stays registered as long as the stream lives.
pub(in crate::client) fn subscribe_to_push_rule_changes(room: &Room) -> BoxStream<'static, ()> {
    let observer = room.client().observe_events::<PushRulesEvent, ()>();
    let subscriber: EventHandlerSubscriber<_> = observer.subscribe();
    futures_util::stream::unfold(
        (observer, subscriber),
        |(observer, mut subscriber)| async move {
            subscriber.next().await?;
            Some(((), (observer, subscriber)))
        },
    )
    .boxed()
}

#[cfg(test)]
mod tests {
    use super::{Highlights, context_key};
    use crate::client::{
        testing::homeserver::{OWN_USER_ID, ROOM_ID, synced_client, text_event},
        timeline::snapshot,
        timeline::track_live_timeline_for_test,
    };
    use matrix_sdk::{
        Room,
        room::PushContext,
        ruma::{
            RoomId,
            push::{Action, NewPatternedPushRule, NewPushRule, Ruleset, Tweak},
        },
    };
    use matrix_sdk_ui::timeline::{RoomExt, TimelineItem};
    use serde_json::{Value, json};
    use std::sync::Arc;

    fn other(event_id: &str, body: &str, timestamp: u64) -> Value {
        let mut event = text_event(event_id, body, timestamp);
        event["sender"] = json!("@other:localhost");
        event
    }

    fn mentioning_me(mut event: Value) -> Value {
        event["content"]["m.mentions"] = json!({ "user_ids": [OWN_USER_ID] });
        event
    }

    fn edit(event_id: &str, target: &str, new_content: Value, timestamp: u64) -> Value {
        json!({
            "type": "m.room.message",
            "sender": "@other:localhost",
            "event_id": event_id,
            "origin_server_ts": timestamp,
            "content": {
                "msgtype": "m.text",
                "body": format!("* {}", new_content["body"].as_str().unwrap_or_default()),
                "m.new_content": new_content,
                "m.relates_to": { "rel_type": "m.replace", "event_id": target },
            },
        })
    }

    async fn room_with(events: Vec<Value>) -> Room {
        let client = synced_client(events, || json!({ "chunk": [] })).await;
        match RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        {
            Some(room) => room,
            None => panic!("the synced room is missing"),
        }
    }

    async fn items_of(room: &Room) -> Vec<Arc<TimelineItem>> {
        let Ok(timeline) = room.timeline_builder().build().await else {
            panic!("building the timeline failed");
        };
        timeline.subscribe().await.0.into_iter().collect()
    }

    fn highlighted_bodies(highlights: &Highlights, items: &[Arc<TimelineItem>]) -> Vec<String> {
        items
            .iter()
            .filter_map(|item| item.as_event())
            .filter(|event| highlights.is_highlighted(event))
            .filter_map(|event| Some(event.content().as_message()?.body().to_owned()))
            .collect()
    }

    async fn context_with(room: &Room, ruleset: Ruleset) -> (PushContext, super::ContextKey) {
        let Ok(Some(room_ctx)) = room.push_condition_room_ctx().await else {
            panic!("the room has no push context");
        };
        let Some(key) = context_key(&room_ctx, &ruleset) else {
            panic!("the push context has no key");
        };
        (PushContext::new(room_ctx, ruleset), key)
    }

    fn with_keyword(mut ruleset: Ruleset, keyword: &str) -> Ruleset {
        let rule = NewPushRule::Content(NewPatternedPushRule::new(
            keyword.to_owned(),
            keyword.to_owned(),
            vec![
                Action::Notify,
                Action::SetTweak(Tweak::Highlight(true.into())),
            ],
        ));
        if let Err(error) = ruleset.insert(rule, None, None) {
            panic!("inserting the keyword rule failed: {error:?}");
        }
        ruleset
    }

    #[tokio::test(flavor = "current_thread")]
    async fn mentions_of_others_highlight_and_own_messages_never_do() {
        let room = room_with(vec![
            mentioning_me(other("$mention", "hi me", 10)),
            other("$plain", "hello there", 11),
            mentioning_me(text_event("$own", "note to me", 12)),
        ])
        .await;
        let items = items_of(&room).await;
        let mut highlights = Highlights::default();

        highlights.follow_context(&room, &items).await;

        assert_eq!(highlighted_bodies(&highlights, &items), ["hi me"]);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn an_edit_highlights_by_what_the_message_says_now() {
        let room = room_with(vec![
            other("$added", "hello", 10),
            mentioning_me(other("$removed", "hey me", 11)),
            edit(
                "$add",
                "$added",
                json!({ "msgtype": "m.text", "body": "hello me", "m.mentions": { "user_ids": [OWN_USER_ID] } }),
                12,
            ),
            edit(
                "$remove",
                "$removed",
                json!({ "msgtype": "m.text", "body": "hey", "m.mentions": {} }),
                13,
            ),
        ])
        .await;
        let items = items_of(&room).await;
        let mut highlights = Highlights::default();

        highlights.follow_context(&room, &items).await;

        assert_eq!(highlighted_bodies(&highlights, &items), ["hello me"]);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_new_keyword_rule_highlights_loaded_messages() {
        let room = room_with(vec![
            other("$keyword", "the meteor shower", 10),
            other("$plain", "the weather", 11),
        ])
        .await;
        let items = items_of(&room).await;
        let defaults = Ruleset::server_default(room.own_user_id());
        let mut highlights = Highlights::default();
        let (context, key) = context_with(&room, defaults.clone()).await;
        highlights.adopt(context, key, &items).await;
        assert!(highlighted_bodies(&highlights, &items).is_empty());

        let (context, key) = context_with(&room, with_keyword(defaults.clone(), "meteor")).await;
        assert!(highlights.adopt(context, key, &items).await);
        assert_eq!(
            highlighted_bodies(&highlights, &items),
            ["the meteor shower"]
        );

        let (context, key) = context_with(&room, with_keyword(defaults, "meteor")).await;
        assert!(!highlights.adopt(context, key, &items).await);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn the_published_snapshot_tells_dart_which_messages_highlight() {
        let room = room_with(vec![
            mentioning_me(other("$mention", "hi me", 10)),
            other("$plain", "hello there", 11),
        ])
        .await;
        let _room_timeline = track_live_timeline_for_test(&room).await;

        let Some(snapshot) = snapshot::current(ROOM_ID) else {
            panic!("no snapshot was published");
        };
        let flags = snapshot
            .items
            .iter()
            .map(|item| serde_json::from_slice::<Value>(&item.encoded))
            .map(|message| message.ok().and_then(|m| m["isHighlighted"].as_bool()))
            .collect::<Vec<_>>();
        assert_eq!(flags, [Some(true), Some(false)]);
    }
}
