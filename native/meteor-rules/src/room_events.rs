//! Structured descriptions of membership, profile and room state events.
//!
//! The timeline, the room list and push notifications all describe these
//! events through this module so they agree; Dart words the resulting
//! `RoomEventData` in the current locale.

use meteor_dto::{RoomEventData, RoomEventKind};
use ruma::{
    OwnedEventId, UserId,
    events::{
        AnySyncStateEvent, SyncStateEvent,
        room::{
            member::{MembershipChange, OriginalSyncRoomMemberEvent},
            pinned_events::{OriginalSyncRoomPinnedEventsEvent, RoomPinnedEventsEventContent},
        },
    },
};
use std::collections::HashSet;

/// A room event whose sender is not resolved yet: the room list scans raw
/// events and only looks up the display name of the one it ends up showing.
#[derive(Clone, Debug, PartialEq)]
pub struct RoomEventDraft {
    kind: RoomEventKind,
    target: Option<RoomEventTarget>,
    value: Option<String>,
    previous_value: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
struct RoomEventTarget {
    user_id: String,
    name: String,
}

impl RoomEventDraft {
    fn new(kind: RoomEventKind) -> Self {
        Self {
            kind,
            target: None,
            value: None,
            previous_value: None,
        }
    }

    fn with_value(mut self, value: Option<String>) -> Self {
        self.value = value;
        self
    }

    pub fn into_data(
        self,
        sender_id: &str,
        sender_name: String,
        own_user_id: &str,
    ) -> RoomEventData {
        let (target_name, target_id) = self.target.map_or((None, None), |target| {
            (Some(target.name), Some(target.user_id))
        });
        RoomEventData {
            kind: self.kind,
            sender_name,
            sender_is_me: sender_id == own_user_id,
            target_is_me: target_id.as_deref() == Some(own_user_id),
            target_name,
            target_id,
            value: self.value,
            previous_value: self.previous_value,
        }
    }
}

pub fn member_event(member: &OriginalSyncRoomMemberEvent) -> Option<RoomEventDraft> {
    let kind = match member.membership_change() {
        MembershipChange::Joined => RoomEventKind::MemberJoined,
        MembershipChange::Left => RoomEventKind::MemberLeft,
        MembershipChange::Invited => RoomEventKind::MemberInvited,
        MembershipChange::InvitationAccepted => RoomEventKind::InvitationAccepted,
        MembershipChange::InvitationRejected => RoomEventKind::InvitationRejected,
        MembershipChange::InvitationRevoked => RoomEventKind::InvitationRevoked,
        MembershipChange::Kicked => RoomEventKind::MemberKicked,
        MembershipChange::Banned => RoomEventKind::MemberBanned,
        MembershipChange::Unbanned => RoomEventKind::MemberUnbanned,
        MembershipChange::KickedAndBanned => RoomEventKind::MemberKickedAndBanned,
        MembershipChange::Knocked => RoomEventKind::KnockRequested,
        MembershipChange::KnockAccepted => RoomEventKind::KnockAccepted,
        MembershipChange::KnockRetracted => RoomEventKind::KnockRetracted,
        MembershipChange::KnockDenied => RoomEventKind::KnockDenied,
        MembershipChange::ProfileChanged {
            displayname_change,
            avatar_url_change,
        } => {
            return profile_change_event(
                displayname_change.map(|name| (name.old, name.new)),
                avatar_url_change.map(|avatar| avatar.new.is_none()),
            );
        }
        _ => return None,
    };
    let display_name = member.content.displayname.clone().or_else(|| {
        member
            .unsigned
            .prev_content
            .as_ref()
            .and_then(|previous| previous.displayname.clone())
    });
    Some(member_target_event(kind, &member.state_key, display_name))
}

fn member_target_event(
    kind: RoomEventKind,
    user_id: &UserId,
    display_name: Option<String>,
) -> RoomEventDraft {
    RoomEventDraft {
        target: Some(RoomEventTarget {
            user_id: user_id.to_string(),
            name: display_name.unwrap_or_else(|| user_id.to_string()),
        }),
        ..RoomEventDraft::new(kind)
    }
}

/// A display name change wins over an avatar change made in the same event.
fn profile_change_event(
    display_name_change: Option<(Option<&str>, Option<&str>)>,
    avatar_removed: Option<bool>,
) -> Option<RoomEventDraft> {
    if let Some((old_name, new_name)) = display_name_change {
        let kind = if new_name.is_some() {
            RoomEventKind::DisplayNameChanged
        } else {
            RoomEventKind::DisplayNameRemoved
        };
        return Some(RoomEventDraft {
            previous_value: old_name.map(str::to_owned),
            ..RoomEventDraft::new(kind).with_value(new_name.map(str::to_owned))
        });
    }
    let kind = if avatar_removed? {
        RoomEventKind::AvatarRemoved
    } else {
        RoomEventKind::AvatarChanged
    };
    Some(RoomEventDraft::new(kind))
}

/// Room state events without a description stay hidden, as most of them
/// (power levels, join rules, history visibility, ...) mean little to readers.
/// Of redacted state only the creation of the room still says something.
pub fn sync_state_event(event: &AnySyncStateEvent) -> Option<RoomEventDraft> {
    let draft = match event {
        AnySyncStateEvent::RoomMember(SyncStateEvent::Original(member)) => {
            return member_event(member);
        }
        AnySyncStateEvent::RoomCreate(_) => RoomEventDraft::new(RoomEventKind::RoomCreated),
        AnySyncStateEvent::RoomEncryption(SyncStateEvent::Original(_)) => {
            RoomEventDraft::new(RoomEventKind::EncryptionEnabled)
        }
        AnySyncStateEvent::RoomName(SyncStateEvent::Original(event)) => text_change_event(
            &event.content.name,
            RoomEventKind::RoomNameChanged,
            RoomEventKind::RoomNameRemoved,
        ),
        AnySyncStateEvent::RoomTopic(SyncStateEvent::Original(event)) => text_change_event(
            &event.content.topic,
            RoomEventKind::TopicChanged,
            RoomEventKind::TopicRemoved,
        ),
        AnySyncStateEvent::RoomAvatar(SyncStateEvent::Original(event)) => {
            RoomEventDraft::new(if event.content.url.is_some() {
                RoomEventKind::RoomAvatarChanged
            } else {
                RoomEventKind::RoomAvatarRemoved
            })
        }
        AnySyncStateEvent::RoomPinnedEvents(SyncStateEvent::Original(event)) => {
            RoomEventDraft::new(pinned_events_change(event))
        }
        AnySyncStateEvent::RoomPinnedEvents(SyncStateEvent::Redacted(_)) => {
            RoomEventDraft::new(RoomEventKind::PinnedMessagesChanged)
        }
        _ => return None,
    };
    Some(draft)
}

/// What is left to say of a state event its redaction stripped. A member's
/// change is a fact the room's history keeps; of other state only the
/// creation of the room and that pins changed still mean something.
pub fn redacted_state_event(event: &AnySyncStateEvent) -> Option<RoomEventDraft> {
    match event {
        AnySyncStateEvent::RoomMember(SyncStateEvent::Original(member)) => member_event(member),
        AnySyncStateEvent::RoomCreate(_) => Some(RoomEventDraft::new(RoomEventKind::RoomCreated)),
        AnySyncStateEvent::RoomPinnedEvents(_) => {
            Some(RoomEventDraft::new(RoomEventKind::PinnedMessagesChanged))
        }
        _ => None,
    }
}

/// Without previous content the first pin was just added; previous content
/// that lost its list says nothing about what changed.
fn pinned_events_change(event: &OriginalSyncRoomPinnedEventsEvent) -> RoomEventKind {
    let RoomPinnedEventsEventContent { pinned, .. } = &event.content;
    let Some(previous) = &event.unsigned.prev_content else {
        return RoomEventKind::MessagePinned;
    };
    let Some(previously_pinned) = &previous.pinned else {
        return RoomEventKind::PinnedMessagesChanged;
    };
    let current: HashSet<&OwnedEventId> = pinned.iter().collect();
    let previous: HashSet<&OwnedEventId> = previously_pinned.iter().collect();
    let added = current.difference(&previous).next().is_some();
    let removed = previous.difference(&current).next().is_some();
    match (added, removed) {
        (true, false) => RoomEventKind::MessagePinned,
        (false, true) => RoomEventKind::MessageUnpinned,
        _ => RoomEventKind::PinnedMessagesChanged,
    }
}

fn text_change_event(text: &str, changed: RoomEventKind, removed: RoomEventKind) -> RoomEventDraft {
    let text = text.trim();
    if text.is_empty() {
        RoomEventDraft::new(removed)
    } else {
        RoomEventDraft::new(changed).with_value(Some(text.to_owned()))
    }
}

#[cfg(test)]
mod tests {
    use super::{RoomEventDraft, redacted_state_event, sync_state_event};
    use meteor_dto::{RoomEventData, RoomEventKind};
    use ruma::{events::AnySyncStateEvent, serde::Raw};
    use serde_json::{Value, json};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    const ALICE: &str = "@alice:localhost";
    const BOB: &str = "@bob:localhost";

    fn state_event(
        event_type: &str,
        state_key: &str,
        content: Value,
        prev_content: Option<Value>,
    ) -> Result<Option<RoomEventDraft>, Box<dyn std::error::Error>> {
        let mut event = json!({
            "type": event_type,
            "event_id": "$event:localhost",
            "sender": ALICE,
            "origin_server_ts": 1,
            "state_key": state_key,
            "content": content,
        });
        if let Some(prev_content) = prev_content {
            event["unsigned"] = json!({ "prev_content": prev_content });
        }
        let event: AnySyncStateEvent =
            Raw::from_json(serde_json::value::to_raw_value(&event)?).deserialize()?;
        Ok(sync_state_event(&event))
    }

    fn describe(
        event_type: &str,
        state_key: &str,
        content: Value,
        prev_content: Option<Value>,
        own_user_id: &str,
    ) -> Result<RoomEventData, Box<dyn std::error::Error>> {
        let draft = state_event(event_type, state_key, content, prev_content)?
            .ok_or("event has no description")?;
        Ok(draft.into_data(ALICE, "Alice".to_owned(), own_user_id))
    }

    fn pinned_kind(
        previous: Option<Vec<&str>>,
        current: Vec<&str>,
    ) -> Result<RoomEventKind, Box<dyn std::error::Error>> {
        let prev_content = previous.map(|ids| json!({ "pinned": ids }));
        Ok(describe(
            "m.room.pinned_events",
            "",
            json!({ "pinned": current }),
            prev_content,
            BOB,
        )?
        .kind)
    }

    #[test]
    fn first_pin_reads_as_pinning() -> TestResult {
        assert_eq!(
            pinned_kind(None, vec!["$a:localhost"])?,
            RoomEventKind::MessagePinned
        );
        assert_eq!(
            pinned_kind(Some(vec![]), vec!["$a:localhost"])?,
            RoomEventKind::MessagePinned
        );
        Ok(())
    }

    #[test]
    fn appended_pin_reads_as_pinning() -> TestResult {
        assert_eq!(
            pinned_kind(
                Some(vec!["$a:localhost"]),
                vec!["$a:localhost", "$b:localhost"]
            )?,
            RoomEventKind::MessagePinned
        );
        Ok(())
    }

    #[test]
    fn removed_pin_reads_as_unpinning() -> TestResult {
        assert_eq!(
            pinned_kind(
                Some(vec!["$a:localhost", "$b:localhost"]),
                vec!["$b:localhost"]
            )?,
            RoomEventKind::MessageUnpinned
        );
        Ok(())
    }

    #[test]
    fn replaced_pin_reads_as_a_generic_change() -> TestResult {
        assert_eq!(
            pinned_kind(Some(vec!["$a:localhost"]), vec!["$b:localhost"])?,
            RoomEventKind::PinnedMessagesChanged
        );
        Ok(())
    }

    #[test]
    fn a_previous_state_without_a_pin_list_reads_as_a_generic_change() -> TestResult {
        let kind = describe(
            "m.room.pinned_events",
            "",
            json!({ "pinned": ["$a:localhost"] }),
            Some(json!({})),
            BOB,
        )?
        .kind;
        assert_eq!(kind, RoomEventKind::PinnedMessagesChanged);
        Ok(())
    }

    #[test]
    fn unchanged_pins_read_as_a_generic_change() -> TestResult {
        assert_eq!(
            pinned_kind(Some(vec!["$a:localhost"]), vec!["$a:localhost"])?,
            RoomEventKind::PinnedMessagesChanged
        );
        Ok(())
    }

    #[test]
    fn join_names_the_member_as_target() -> TestResult {
        let event = describe(
            "m.room.member",
            ALICE,
            json!({ "membership": "join", "displayname": "Alice" }),
            None,
            ALICE,
        )?;
        assert_eq!(
            event,
            RoomEventData {
                kind: RoomEventKind::MemberJoined,
                sender_name: "Alice".to_owned(),
                sender_is_me: true,
                target_name: Some("Alice".to_owned()),
                target_is_me: true,
                target_id: Some(ALICE.to_owned()),
                value: None,
                previous_value: None,
            }
        );
        Ok(())
    }

    #[test]
    fn kick_separates_sender_and_target() -> TestResult {
        let event = describe(
            "m.room.member",
            BOB,
            json!({ "membership": "leave" }),
            Some(json!({ "membership": "join", "displayname": "Bob" })),
            BOB,
        )?;
        assert_eq!(event.kind, RoomEventKind::MemberKicked);
        assert!(!event.sender_is_me);
        assert_eq!(event.target_name.as_deref(), Some("Bob"));
        assert!(event.target_is_me);
        Ok(())
    }

    #[test]
    fn member_without_display_name_falls_back_to_user_id() -> TestResult {
        let event = describe(
            "m.room.member",
            BOB,
            json!({ "membership": "invite" }),
            None,
            ALICE,
        )?;
        assert_eq!(event.kind, RoomEventKind::MemberInvited);
        assert_eq!(event.target_name.as_deref(), Some(BOB));
        Ok(())
    }

    #[test]
    fn display_name_change_keeps_both_names() -> TestResult {
        let event = describe(
            "m.room.member",
            ALICE,
            json!({ "membership": "join", "displayname": "Alicia" }),
            Some(json!({ "membership": "join", "displayname": "Alice" })),
            BOB,
        )?;
        assert_eq!(event.kind, RoomEventKind::DisplayNameChanged);
        assert_eq!(event.value.as_deref(), Some("Alicia"));
        assert_eq!(event.previous_value.as_deref(), Some("Alice"));
        Ok(())
    }

    #[test]
    fn avatar_only_change_is_described() -> TestResult {
        let kind = describe(
            "m.room.member",
            ALICE,
            json!({ "membership": "join", "avatar_url": "mxc://localhost/b" }),
            Some(json!({ "membership": "join", "avatar_url": "mxc://localhost/a" })),
            BOB,
        )?
        .kind;
        assert_eq!(kind, RoomEventKind::AvatarChanged);
        Ok(())
    }

    #[test]
    fn room_name_and_topic_carry_the_new_value() -> TestResult {
        let name = describe("m.room.name", "", json!({ "name": "Lobby" }), None, BOB)?;
        assert_eq!(name.kind, RoomEventKind::RoomNameChanged);
        assert_eq!(name.value.as_deref(), Some("Lobby"));
        let topic = describe("m.room.topic", "", json!({ "topic": "  " }), None, BOB)?;
        assert_eq!(topic.kind, RoomEventKind::TopicRemoved);
        assert_eq!(topic.value, None);
        Ok(())
    }

    #[test]
    fn room_lifecycle_events_are_described() -> TestResult {
        let created = describe(
            "m.room.create",
            "",
            json!({ "room_version": "11" }),
            None,
            ALICE,
        )?;
        assert_eq!(created.kind, RoomEventKind::RoomCreated);
        assert!(created.sender_is_me);
        let encrypted = describe(
            "m.room.encryption",
            "",
            json!({ "algorithm": "m.megolm.v1.aes-sha2" }),
            None,
            ALICE,
        )?;
        assert_eq!(encrypted.kind, RoomEventKind::EncryptionEnabled);
        let avatar = describe("m.room.avatar", "", json!({}), None, ALICE)?;
        assert_eq!(avatar.kind, RoomEventKind::RoomAvatarRemoved);
        Ok(())
    }

    #[test]
    fn a_redaction_leaves_only_what_still_means_something() -> TestResult {
        let redacted = |event_type: &str, state_key: &str, content: Value| {
            let event: AnySyncStateEvent =
                Raw::from_json(serde_json::value::to_raw_value(&json!({
                    "type": event_type,
                    "event_id": "$event:localhost",
                    "sender": ALICE,
                    "origin_server_ts": 1,
                    "state_key": state_key,
                    "content": content,
                }))?)
                .deserialize()?;
            Ok::<_, Box<dyn std::error::Error>>(
                redacted_state_event(&event)
                    .map(|draft| draft.into_data(ALICE, "Alice".to_owned(), BOB).kind),
            )
        };
        assert_eq!(
            redacted("m.room.member", BOB, json!({ "membership": "invite" }))?,
            Some(RoomEventKind::MemberInvited)
        );
        assert_eq!(
            redacted("m.room.create", "", json!({ "room_version": "11" }))?,
            Some(RoomEventKind::RoomCreated)
        );
        assert_eq!(
            redacted("m.room.pinned_events", "", json!({ "pinned": [] }))?,
            Some(RoomEventKind::PinnedMessagesChanged)
        );
        assert_eq!(redacted("m.room.name", "", json!({ "name": "x" }))?, None);
        Ok(())
    }

    #[test]
    fn a_custom_join_rule_stays_hidden_without_failing() -> TestResult {
        let event = state_event(
            "m.room.join_rules",
            "",
            json!({ "join_rule": "org.example.custom", "extra": { "deep": [1, 2] } }),
            None,
        )?;
        assert_eq!(event, None);
        Ok(())
    }

    #[test]
    fn undescribed_state_stays_hidden() -> TestResult {
        let event = state_event(
            "m.room.join_rules",
            "",
            json!({ "join_rule": "public" }),
            None,
        )?;
        assert_eq!(event, None);
        Ok(())
    }
}
