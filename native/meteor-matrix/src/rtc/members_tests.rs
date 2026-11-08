use super::*;
use crate::rtc::sticky::StickyEntry;
use meteor_sync::sticky::StickyEvent;
use ruma::{UInt, owned_event_id, user_id};
use serde_json::{Value, json};

const ALICE: &str = "@alice:localhost";
const BOB: &str = "@bob:localhost";

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}
const LIVEKIT: &str = "ws://sfu.localhost";

fn ts(ms: u64) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(ms))
}

fn object(value: Value) -> JsonObject {
    match value {
        Value::Object(object) => object,
        other => panic!("not an object: {other}"),
    }
}

fn sticky_content(member_id: &str, user: &str, device: &str) -> Value {
    json!({
        "application": { "type": "m.call", "m.call.intent": "video" },
        "slot_id": "m.call#ROOM",
        "member": { "id": member_id, "device_id": device, "user_id": user, "membership": "join" },
        "msc4354_sticky_key": member_id,
        "transports": { "published": [{ "type": "livekit", "url": LIVEKIT }], "can_subscribe": ["livekit"] },
    })
}

fn map_of(events: Vec<(&str, &str, u64, Value)>) -> StickyMap {
    let mut map = StickyMap::default();
    for (event_id, sender, origin, content) in events {
        let sticky_key = content["msc4354_sticky_key"].as_str().map(str::to_owned);
        let raw = json!({
            "type": RTC_MEMBER, "event_id": event_id, "sender": sender,
            "origin_server_ts": origin, "content": content,
        });
        let event = StickyEvent {
            event_id: match event_id.try_into() {
                Ok(id) => id,
                Err(error) => panic!("{error}"),
            },
            sender: match sender.try_into() {
                Ok(id) => id,
                Err(error) => panic!("{error}"),
            },
            event_type: RTC_MEMBER.to_owned(),
            sticky_key,
            origin_server_ts: ts(origin),
            duration_ms: 3_600_000,
            expires_at: ts(origin + 3_600_000),
        };
        let Some(key) = event.key() else {
            panic!("no key");
        };
        let raw = match serde_json::value::to_raw_value(&raw) {
            Ok(raw) => ruma::serde::Raw::from_json(raw),
            Err(error) => panic!("{error}"),
        };
        map.entries.insert(
            key,
            StickyEntry {
                event,
                raw,
                encrypted: None,
            },
        );
    }
    map
}

fn state_event(sender: &str, device: &str, origin: u64, content: Value) -> (String, JsonObject) {
    let state_key = format!("_{sender}_{device}_m.call");
    let event = object(json!({
        "type": CALL_MEMBER, "event_id": format!("$state-{device}"), "sender": sender,
        "state_key": state_key, "origin_server_ts": origin, "content": content,
    }));
    (state_key, event)
}

fn state_content(sender: &str, device: &str, transport: Value) -> Value {
    json!({
        "application": "m.call", "call_id": "", "scope": "m.room", "device_id": device,
        "membershipID": format!("{sender}:{device}"), "expires": 1000, "m.call.intent": "audio",
        "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
        "foci_preferred": [transport],
    })
}

fn members_of(
    sticky: &StickyMap,
    state: &[(String, JsonObject)],
    now: u64,
    gone: &[&str],
) -> CallMembers {
    let event_ids: Vec<OwnedEventId> = state
        .iter()
        .map(
            |(_, event)| match event["event_id"].as_str().map(OwnedEventId::try_from) {
                Some(Ok(id)) => id,
                _ => panic!("no event id"),
            },
        )
        .collect();
    let memberships: Vec<StateMembership<'_>> = state
        .iter()
        .zip(&event_ids)
        .map(|((state_key, event), event_id)| StateMembership {
            state_key,
            event_id,
            event,
        })
        .collect();
    call_members(sticky, &memberships, ts(now), |user| {
        gone.contains(&user.as_str())
    })
}

#[test]
fn sticky_and_state_members_make_one_list_in_the_order_they_joined() {
    let sticky = map_of(vec![(
        "$s",
        BOB,
        200,
        sticky_content("bob-call", BOB, "BOBDEV"),
    )]);
    let state = vec![state_event(
        ALICE,
        "ALICEDEV",
        100,
        state_content(
            ALICE,
            "ALICEDEV",
            json!({ "type": "livekit", "url": LIVEKIT }),
        ),
    )];

    let members = members_of(&sticky, &state, 150, &[]);

    let who: Vec<(&str, MembershipKind)> = members
        .members
        .iter()
        .map(|member| (member.user_id.as_str(), member.kind))
        .collect();
    assert_eq!(
        who,
        [
            (ALICE, MembershipKind::State),
            (BOB, MembershipKind::Sticky)
        ]
    );
    let bob = &members.members[1];
    assert_eq!(bob.member_id, "bob-call");
    assert_eq!(bob.device_id.as_deref(), Some("BOBDEV"));
    assert_eq!(bob.intent, Some(CallIntent::Video));
    assert_eq!(bob.livekit_identities, [livekit_identity(BOB, "bob-call")]);
    let alice = &members.members[0];
    assert_eq!(alice.intent, Some(CallIntent::Audio));
    assert_eq!(alice.member_id, format!("{ALICE}:ALICEDEV"));
    assert_eq!(
        alice.livekit_identities,
        [livekit_identity(ALICE, &format!("{ALICE}:ALICEDEV"))]
    );
    assert_eq!(members.next_expiry, Some(ts(1100)));
}

#[test]
fn a_device_in_both_kinds_counts_once_as_its_sticky_membership() {
    let sticky = map_of(vec![(
        "$s",
        ALICE,
        200,
        sticky_content("new", ALICE, "DEV"),
    )]);
    let state = vec![state_event(
        ALICE,
        "DEV",
        100,
        state_content(ALICE, "DEV", json!({ "type": "livekit", "url": LIVEKIT })),
    )];

    let members = members_of(&sticky, &state, 150, &[]);

    assert_eq!(members.members.len(), 1);
    assert_eq!(members.members[0].kind, MembershipKind::Sticky);
    assert_eq!(members.next_expiry, None);
}

#[test]
fn two_devices_of_one_user_are_two_members() {
    let sticky = map_of(vec![
        ("$a", ALICE, 100, sticky_content("phone", ALICE, "PHONE")),
        ("$b", ALICE, 200, sticky_content("laptop", ALICE, "LAPTOP")),
    ]);

    let members = members_of(&sticky, &[], 150, &[]);

    let devices: Vec<_> = members
        .members
        .iter()
        .map(|member| member.device_id.as_deref())
        .collect();
    assert_eq!(devices, [Some("PHONE"), Some("LAPTOP")]);
}

#[test]
fn both_spellings_of_the_slot_and_the_intent_count() {
    let mut content = sticky_content("m", BOB, "DEV");
    content["slot_id"] = json!("m.call#room");
    content["application"] = json!({ "type": "m.call", "intent": "m.audio" });
    let sticky = map_of(vec![("$s", BOB, 100, content)]);

    let members = members_of(&sticky, &[], 150, &[]);

    assert_eq!(members.members.len(), 1);
    assert_eq!(members.members[0].intent, Some(CallIntent::Audio));
}

#[test]
fn left_foreign_and_other_slot_memberships_do_not_count() {
    let mut left = sticky_content("left", BOB, "LEFT");
    left["member"] = json!({ "id": "left", "membership": "leave" });
    let mut forged = sticky_content("forged", BOB, "FORGED");
    forged["member"]["user_id"] = json!(ALICE);
    let mut other_slot = sticky_content("other", BOB, "OTHER");
    other_slot["slot_id"] = json!("m.call#other");
    let mut other_application = sticky_content("app", BOB, "APP");
    other_application["application"]["type"] = json!("m.other");
    let sticky = map_of(vec![
        ("$l", BOB, 100, left),
        ("$f", BOB, 100, forged),
        ("$o", BOB, 100, other_slot),
        ("$a", BOB, 100, other_application),
    ]);
    let empty = state_event(ALICE, "EMPTY", 100, json!({}));
    let (_, mut foreign) = state_event(
        BOB,
        "BOBDEV",
        100,
        state_content(BOB, "BOBDEV", json!({ "type": "livekit", "url": LIVEKIT })),
    );
    foreign["sender"] = json!(ALICE);
    let foreign = (format!("_{BOB}_BOBDEV_m.call"), foreign);

    let members = members_of(&sticky, &[empty, foreign], 150, &[]);

    assert_eq!(members.members, []);
}

#[test]
fn a_state_membership_counts_until_it_expires() {
    let state = vec![state_event(
        ALICE,
        "DEV",
        100,
        state_content(ALICE, "DEV", json!({ "type": "livekit", "url": LIVEKIT })),
    )];

    assert_eq!(
        members_of(&StickyMap::default(), &state, 1099, &[])
            .members
            .len(),
        1
    );
    let expired = members_of(&StickyMap::default(), &state, 1100, &[]);
    assert_eq!(expired.members.len(), 0);
    assert_eq!(expired.next_expiry, None);
}

#[test]
fn a_state_membership_runs_from_when_it_was_created() {
    let mut content = state_content(ALICE, "DEV", json!({ "type": "livekit", "url": LIVEKIT }));
    content["created_ts"] = json!(50);
    content["expires"] = json!(2000);
    let state = vec![state_event(ALICE, "DEV", 1500, content)];

    let members = members_of(&StickyMap::default(), &state, 1600, &[]);

    assert_eq!(members.members[0].joined_at, ts(50));
    assert_eq!(members.next_expiry, Some(ts(2050)));
}

#[test]
fn members_that_left_the_room_are_not_in_its_call() {
    let sticky = map_of(vec![
        ("$a", ALICE, 100, sticky_content("a", ALICE, "A")),
        ("$b", BOB, 100, sticky_content("b", BOB, "B")),
    ]);

    let members = members_of(&sticky, &[], 150, &[BOB]);

    assert_eq!(members.members.len(), 1);
    assert_eq!(members.members[0].user_id, user_id!("@alice:localhost"));
}

#[test]
fn a_member_of_a_jwt_service_has_the_identity_it_gives() {
    let state = vec![state_event(
        ALICE,
        "DEV",
        100,
        state_content(
            ALICE,
            "DEV",
            json!({ "type": "livekit", "livekit_service_url": "https://jwt.localhost" }),
        ),
    )];

    let members = members_of(&StickyMap::default(), &state, 150, &[]);

    assert_eq!(
        members.members[0].livekit_identities,
        [format!("{ALICE}:DEV")]
    );
    assert_eq!(members.members[0].event_id, owned_event_id!("$state-DEV"));
}

#[test]
fn a_state_membership_without_an_id_has_the_one_of_its_device() {
    let mut content = state_content(ALICE, "DEV", json!({ "type": "livekit", "url": LIVEKIT }));
    content
        .as_object_mut()
        .map(|content| content.remove("membershipID"));
    let state = vec![state_event(ALICE, "DEV", 100, content)];

    let members = members_of(&StickyMap::default(), &state, 150, &[]);

    assert_eq!(members.members[0].member_id, format!("{ALICE}:DEV"));
}

#[test]
fn own_joins_and_leaves_of_the_call_tell_when_the_user_was_active_in_it() {
    let mut left = sticky_content("left", BOB, "LEFT");
    left["member"] = json!({ "id": "left", "membership": "leave" });
    let mut other_slot = sticky_content("other", BOB, "OTHER");
    other_slot["slot_id"] = json!("m.call#other");
    let sticky = map_of(vec![
        ("$joined", BOB, 100, sticky_content("joined", BOB, "JOINED")),
        ("$left", BOB, 200, left),
        ("$other", BOB, 300, other_slot),
        (
            "$alice",
            ALICE,
            400,
            sticky_content("alice", ALICE, "ALICE"),
        ),
    ]);
    let state = [
        state_event(
            BOB,
            "STATE",
            500,
            state_content(BOB, "STATE", json!({ "type": "livekit", "url": LIVEKIT })),
        ),
        state_event(BOB, "GONE", 600, json!({})),
        state_event(BOB, "ELSE", 700, json!({ "application": "m.other" })),
        state_event(ALICE, "ALICE", 800, json!({})),
    ];
    let event_id = owned_event_id!("$state");
    let memberships: Vec<StateMembership<'_>> = state
        .iter()
        .map(|(state_key, event)| StateMembership {
            state_key,
            event_id: &event_id,
            event,
        })
        .collect();

    let mut activity = own_activity(&sticky, &memberships, user_id!("@bob:localhost"));

    activity.sort();
    assert_eq!(activity, [ts(100), ts(200), ts(500), ts(600)]);
}

#[test]
fn a_member_that_came_encrypted_keeps_the_event_as_it_came() {
    let mut sticky = map_of(vec![
        ("$s", BOB, 200, sticky_content("bob-call", BOB, "BOBDEV")),
        (
            "$t",
            ALICE,
            300,
            sticky_content("alice-call", ALICE, "ALICEDEV"),
        ),
    ]);
    let wire = r#"{"type":"m.room.encrypted","sender":"@bob:localhost"}"#;
    for entry in sticky.entries.values_mut() {
        if entry.event.sender == BOB {
            entry.encrypted = Some(must(ruma::serde::Raw::from_json_string(wire.to_owned())));
        }
    }

    let members = members_of(&sticky, &[], 400, &[]);

    let sealed: Vec<(&str, Option<&str>)> = members
        .members
        .iter()
        .map(|member| (member.user_id.as_str(), member.encrypted_event.as_deref()))
        .collect();
    assert_eq!(sealed, [(BOB, Some(wire)), (ALICE, None)]);
}
