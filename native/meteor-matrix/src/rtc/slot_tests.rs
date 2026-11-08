use super::*;
use ruma::{
    events::room::power_levels::{
        RoomPowerLevels, RoomPowerLevelsEventContent, RoomPowerLevelsSource,
    },
    int, owned_user_id,
    room_version_rules::AuthorizationRules,
    user_id,
};

fn object(value: Value) -> Option<JsonObject> {
    match value {
        Value::Object(object) => Some(object),
        other => panic!("not an object: {other}"),
    }
}

#[test]
fn a_room_without_a_slot_lets_only_an_ongoing_call_be_joined() {
    let slot = Slot::of([None, None, None, None]).access(true);

    assert_eq!(slot, SlotAccess::Absent);
    assert!(!slot.allows_joining(false));
    assert!(slot.allows_joining(true));
    assert!(slot.holds_members());
}

#[test]
fn an_open_slot_lets_calls_start_and_a_closed_one_none() {
    let open = Slot::of([object(open_slot_content(true))]).access(true);
    let closed = Slot::of([object(
        json!({ "status": "closed", "application": { "type": "m.call" } }),
    )])
    .access(true);

    assert!(open.allows_joining(false));
    assert_eq!(closed, SlotAccess::Closed);
    assert!(!closed.allows_joining(true));
    assert!(!closed.holds_members());
}

#[test]
fn a_slot_of_another_application_is_closed_for_calls() {
    let slot = Slot::of([object(
        json!({ "status": "open", "application": { "type": "m.other" } }),
    )]);

    assert_eq!(slot.status, SlotStatus::Closed);
}

#[test]
fn the_first_place_with_a_slot_decides() {
    let closed = object(json!({ "status": "closed", "application": { "type": "m.call" } }));
    let slot = Slot::of([None, closed, object(open_slot_content(false))]);

    assert_eq!(slot.status, SlotStatus::Closed);
}

#[test]
fn media_is_encrypted_as_the_slot_says_and_as_the_room_is_without_one() {
    let encrypted = Slot::of([object(open_slot_content(true))]);
    let plain = Slot::of([object(open_slot_content(false))]);
    let absent = Slot::of([None]);

    assert!(encrypted.access(true).media_encrypted(true));
    assert!(encrypted.access(false).media_encrypted(false));
    assert!(!plain.access(false).media_encrypted(false));
    assert!(absent.access(true).media_encrypted(true));
    assert!(!absent.access(false).media_encrypted(false));
}

#[test]
fn an_encrypted_room_takes_no_call_without_encryption() {
    let plain = Slot::of([object(open_slot_content(false))]).access(true);

    assert_eq!(plain, SlotAccess::EncryptionMissing);
    assert!(!plain.allows_joining(true));
    assert!(!plain.holds_members());
    assert!(
        plain.may_be_opened(),
        "opening it again adds the encryption"
    );
    assert!(plain.media_encrypted(true));
}

#[test]
fn an_unknown_encryption_is_neither_joined_nor_taken_for_none() {
    for encryption in [json!({ "type": "m.other_scheme" }), json!({}), json!("x")] {
        let content = object(json!({
            "status": "open",
            "application": { "type": "m.call" },
            "encryption": encryption,
        }));
        let slot = Slot::of([content]);

        assert_eq!(slot.encryption, SlotEncryption::Unknown, "{encryption}");
        for room_encrypted in [true, false] {
            let access = slot.access(room_encrypted);
            assert_eq!(access, SlotAccess::UnknownEncryption);
            assert!(!access.allows_joining(true));
            assert!(access.media_encrypted(room_encrypted));
            assert!(!access.may_be_opened());
        }
    }
}

#[test]
fn the_stable_per_member_encryption_counts_too() {
    let slot = Slot::of([object(json!({
        "status": "open",
        "application": { "type": "m.call" },
        "encryption": { "type": "m.per_member" },
    }))]);

    assert_eq!(
        slot.access(true),
        SlotAccess::Open {
            media_encrypted: true
        }
    );
}

#[test]
fn the_slot_content_asks_for_encryption_only_in_encrypted_rooms() {
    assert_eq!(
        open_slot_content(true)["encryption"],
        json!({ "type": "org.matrix.msc4143.per_member" })
    );
    assert!(open_slot_content(false).get("encryption").is_none());
}

#[test]
fn admins_and_moderators_may_open_the_slot_and_others_not() {
    let mut content = RoomPowerLevelsEventContent::new(&AuthorizationRules::V1);
    content
        .users
        .insert(owned_user_id!("@admin:localhost"), int!(100));
    content
        .users
        .insert(owned_user_id!("@mod:localhost"), int!(50));
    let power_levels = RoomPowerLevels::new(
        RoomPowerLevelsSource::Original(content),
        &AuthorizationRules::V1,
        [],
    );

    assert!(may_open_slot(&power_levels, user_id!("@admin:localhost")));
    assert!(may_open_slot(&power_levels, user_id!("@mod:localhost")));
    assert!(!may_open_slot(&power_levels, user_id!("@member:localhost")));
}
