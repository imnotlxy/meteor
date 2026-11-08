//! Who may write call memberships. Rooms Meteor creates let every member do
//! so, as Element X's do, and opening an older room for calls lets them too
//! where the user may change the power levels.
//!
//! The levels are read from the content as it was sent: ruma takes
//! `m.call.member` and `org.matrix.msc3401.call.member` for one type, while
//! servers check the one the membership is sent as. Sticky memberships are
//! message events, which `events_default` governs.

use super::members::CALL_MEMBER;
use ruma::{
    Int, UserId,
    events::{StateEventType, room::power_levels::RoomPowerLevels},
    serde::JsonObject,
};
use serde_json::{Value, json};

/// The state types of call memberships, the stable one Element X lets members
/// write too, and the one Meteor and Element Call write.
pub const MEMBERSHIP_STATE_TYPES: [&str; 2] = ["m.call.member", CALL_MEMBER];

/// The `events` of the power levels of a room Meteor creates: the defaults
/// of the reference homeserver, and call memberships for everyone. The whole
/// map goes along, as servers replace the default one with it rather than
/// merging. `tombstone` is 150 where room creators outrank admins.
pub fn creation_power_levels(tombstone: i64) -> Value {
    let mut events = json!({
        "m.room.name": 50,
        "m.room.power_levels": 100,
        "m.room.history_visibility": 100,
        "m.room.canonical_alias": 50,
        "m.room.avatar": 50,
        "m.room.tombstone": tombstone,
        "m.room.server_acl": 100,
        "m.room.encryption": 100,
    });
    for event_type in MEMBERSHIP_STATE_TYPES {
        events[event_type] = json!(0);
    }
    json!({ "events": events })
}

fn level(value: &Value) -> Option<i64> {
    // Room versions before 10 take levels written as strings.
    value
        .as_i64()
        .or_else(|| value.as_str().and_then(|text| text.trim().parse().ok()))
}

/// The level set for `event_type` itself, if any.
fn explicit_level(content: &JsonObject, event_type: &str) -> Option<i64> {
    content
        .get("events")
        .and_then(|events| events.get(event_type))
        .and_then(level)
}

/// The level a state event of `event_type` needs under the power levels
/// `content`, with no power levels letting everyone send state.
pub fn state_level(content: Option<&JsonObject>, event_type: &str) -> i64 {
    let Some(content) = content else {
        return 0;
    };
    explicit_level(content, event_type)
        .or_else(|| content.get("state_default").and_then(level))
        .unwrap_or(50)
}

/// The power levels `content` with call memberships open to every member, or
/// `None` where they are already.
pub fn opened_to_members(content: &JsonObject) -> Option<JsonObject> {
    let mut opened = content.clone();
    let mut changed = false;
    for event_type in MEMBERSHIP_STATE_TYPES {
        if state_level(Some(content), event_type) <= 0 {
            continue;
        }
        let events = opened
            .entry("events")
            .or_insert_with(|| Value::Object(JsonObject::new()));
        if !events.is_object() {
            *events = Value::Object(JsonObject::new());
        }
        if let Some(events) = events.as_object_mut() {
            events.insert(event_type.to_owned(), json!(0));
            changed = true;
        }
    }
    changed.then_some(opened)
}

/// Whether `user_id` may open call memberships to every member: send the
/// power levels, with no level it changes above its own.
pub fn may_open_to_members(
    power_levels: &RoomPowerLevels,
    content: Option<&JsonObject>,
    user_id: &UserId,
) -> bool {
    let Some(content) = content else {
        return false;
    };
    let own = power_levels.for_user(user_id);
    power_levels.user_can_send_state(user_id, StateEventType::RoomPowerLevels)
        && MEMBERSHIP_STATE_TYPES.iter().all(|event_type| {
            explicit_level(content, event_type).is_none_or(|old| own >= Int::new_saturating(old))
        })
}

#[cfg(test)]
#[path = "power_tests.rs"]
mod tests;
