use super::*;
use ruma::{
    events::room::power_levels::{RoomPowerLevelsEventContent, RoomPowerLevelsSource},
    room_version_rules::AuthorizationRules,
    user_id,
};

fn object(value: Value) -> JsonObject {
    match value {
        Value::Object(object) => object,
        other => panic!("not an object: {other}"),
    }
}

fn parsed(content: &JsonObject) -> RoomPowerLevels {
    let content: RoomPowerLevelsEventContent =
        match serde_json::from_value(Value::Object(content.clone())) {
            Ok(content) => content,
            Err(error) => panic!("{error}"),
        };
    RoomPowerLevels::new(
        RoomPowerLevelsSource::Original(content),
        &AuthorizationRules::V1,
        [],
    )
}

#[test]
fn created_rooms_let_everyone_write_memberships_and_keep_the_other_defaults() {
    let content = creation_power_levels(150);

    assert_eq!(content["events"]["m.call.member"], 0);
    assert_eq!(content["events"]["org.matrix.msc3401.call.member"], 0);
    assert_eq!(content["events"]["m.room.power_levels"], 100);
    assert_eq!(content["events"]["m.room.name"], 50);
    assert_eq!(content["events"]["m.room.tombstone"], 150);
    assert_eq!(content.as_object().map(JsonObject::len), Some(1));
}

#[test]
fn the_membership_level_is_its_own_or_the_state_default() {
    let explicit = object(json!({
        "state_default": 50,
        "events": { "org.matrix.msc3401.call.member": 0, "m.call.member": 100 },
    }));
    let default = object(json!({ "state_default": 30 }));
    let written_as_text = object(json!({ "events": { CALL_MEMBER: "20" } }));

    assert_eq!(state_level(Some(&explicit), CALL_MEMBER), 0);
    assert_eq!(state_level(Some(&explicit), "m.call.member"), 100);
    assert_eq!(state_level(Some(&default), CALL_MEMBER), 30);
    assert_eq!(state_level(Some(&object(json!({}))), CALL_MEMBER), 50);
    assert_eq!(state_level(Some(&written_as_text), CALL_MEMBER), 20);
    assert_eq!(state_level(None, CALL_MEMBER), 0);
}

#[test]
fn opening_to_members_lowers_only_the_membership_levels() {
    let content = object(json!({
        "users": { "@admin:localhost": 100 },
        "state_default": 50,
        "events": { "m.room.name": 50, "m.call.member": 0 },
        "org.example.unknown": true,
    }));

    let Some(opened) = opened_to_members(&content) else {
        panic!("nothing was opened");
    };

    assert_eq!(
        Value::Object(opened),
        json!({
            "users": { "@admin:localhost": 100 },
            "state_default": 50,
            "events": { "m.room.name": 50, "m.call.member": 0, CALL_MEMBER: 0 },
            "org.example.unknown": true,
        })
    );
}

#[test]
fn levels_already_open_are_left_alone() {
    let content = object(json!({
        "events": { "m.call.member": 0, CALL_MEMBER: 0 },
    }));
    let everyone_sends_state = object(json!({ "state_default": 0 }));

    assert_eq!(opened_to_members(&content), None);
    assert_eq!(opened_to_members(&everyone_sends_state), None);
}

#[test]
fn only_who_may_change_the_power_levels_may_open_memberships() {
    let content = object(json!({
        "users": { "@admin:localhost": 100, "@mod:localhost": 50 },
        "events": { "m.room.power_levels": 50, "m.call.member": 75 },
    }));
    let power_levels = parsed(&content);

    assert!(may_open_to_members(
        &power_levels,
        Some(&content),
        user_id!("@admin:localhost")
    ));
    assert!(
        !may_open_to_members(&power_levels, Some(&content), user_id!("@mod:localhost")),
        "a level above its own stays out of its reach"
    );
    assert!(!may_open_to_members(
        &power_levels,
        Some(&content),
        user_id!("@member:localhost")
    ));
}
