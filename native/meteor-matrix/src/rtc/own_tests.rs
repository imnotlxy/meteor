use super::*;
use crate::rtc::members::{CALL_MEMBER, MembershipKind, RTC_MEMBER, StateMembership, call_members};
use crate::rtc::sticky::{StickyEntry, StickyMap};
use crate::rtc::{legacy_livekit_identity, livekit_identity};
use meteor_sync::sticky::StickyEvent;
use ruma::{UInt, owned_event_id, user_id};

fn ts(ms: u64) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(ms))
}

fn transport(value: Value) -> JsonObject {
    match value {
        Value::Object(object) => object,
        other => panic!("not an object: {other}"),
    }
}

fn device() -> OwnDevice<'static> {
    OwnDevice {
        user_id: user_id!("@me:localhost"),
        device_id: "MYDEVICE",
    }
}

#[test]
fn sticky_where_the_server_makes_events_sticky_and_state_elsewhere() {
    assert_eq!(PublishMode::choose(true, false), PublishMode::Sticky);
    assert_eq!(PublishMode::choose(false, false), PublishMode::State);
    assert_eq!(PublishMode::choose(true, true), PublishMode::State);
    assert_eq!(PublishMode::choose(false, true), PublishMode::State);
}

/// What this device sends reads back as the member it means to be, with the
/// identity the SFU gives its token.
#[test]
fn a_sticky_membership_reads_back_as_this_device() {
    let homeserver = transport(json!({ "type": "livekit", "url": "ws://sfu.localhost" }));
    let content = sticky_join(device(), "member-1", CallIntent::Video, &homeserver);
    let event = StickyEvent {
        event_id: owned_event_id!("$own"),
        sender: device().user_id.to_owned(),
        event_type: RTC_MEMBER.to_owned(),
        sticky_key: Some("member-1".to_owned()),
        origin_server_ts: ts(10),
        duration_ms: 3_600_000,
        expires_at: ts(3_600_010),
    };
    let raw = json!({
        "type": RTC_MEMBER, "event_id": "$own", "sender": "@me:localhost",
        "origin_server_ts": 10, "content": content,
    });
    let raw = match serde_json::value::to_raw_value(&raw) {
        Ok(raw) => ruma::serde::Raw::from_json(raw),
        Err(error) => panic!("{error}"),
    };
    let mut map = StickyMap::default();
    let Some(key) = event.key() else {
        panic!("no key");
    };
    map.entries.insert(
        key,
        StickyEntry {
            event,
            raw,
            encrypted: None,
        },
    );

    let members = call_members(&map, &[], ts(20), |_| false).members;

    assert_eq!(members.len(), 1);
    assert_eq!(members[0].kind, MembershipKind::Sticky);
    assert_eq!(members[0].device_id.as_deref(), Some("MYDEVICE"));
    assert_eq!(members[0].intent, Some(CallIntent::Video));
    assert_eq!(
        members[0].livekit_identities,
        [livekit_identity("@me:localhost", "member-1")]
    );
    assert_eq!(content["msc4354_sticky_key"], json!("member-1"));
}

#[test]
fn a_state_membership_reads_back_as_this_device_until_it_expires() {
    let service =
        transport(json!({ "type": "livekit", "livekit_service_url": "https://jwt.localhost" }));
    let content = state_join(device(), CallIntent::Audio, &service, ts(100), ts(1100));
    let event = match json!({
        "type": CALL_MEMBER, "event_id": "$state", "sender": "@me:localhost",
        "state_key": device().state_key(), "origin_server_ts": 500, "content": content,
    }) {
        Value::Object(event) => event,
        _ => panic!("not an object"),
    };
    let state_key = device().state_key();
    let event_id = owned_event_id!("$state");
    let state = [StateMembership {
        state_key: &state_key,
        event_id: &event_id,
        event: &event,
    }];

    let members = call_members(&StickyMap::default(), &state, ts(1000), |_| false);

    assert_eq!(state_key, "_@me:localhost_MYDEVICE_m.call");
    assert_eq!(members.members.len(), 1);
    assert_eq!(members.members[0].member_id, "@me:localhost:MYDEVICE");
    assert_eq!(members.members[0].joined_at, ts(100));
    assert_eq!(
        members.members[0].livekit_identities,
        [legacy_livekit_identity("@me:localhost", "MYDEVICE")]
    );
    assert_eq!(members.next_expiry, Some(ts(1100)));
}

#[test]
fn a_sticky_leave_names_the_member_and_why() {
    let leave = sticky_leave("member-1", LeaveReason::DelayedLeave);

    assert_eq!(
        leave["member"],
        json!({ "id": "member-1", "membership": "leave" })
    );
    assert_eq!(leave["msc4354_sticky_key"], json!("member-1"));
    assert_eq!(leave["leave_reason"]["code"], json!("delayed_leave"));
    assert_eq!(state_leave(), json!({}));
}

fn member(user_id: &str, device_id: &str, member_id: &str, kind: MembershipKind) -> CallMember {
    let user_id = match ruma::UserId::parse(user_id) {
        Ok(user_id) => user_id,
        Err(error) => panic!("{error}"),
    };
    CallMember {
        user_id,
        device_id: Some(device_id.to_owned()),
        member_id: member_id.to_owned(),
        kind,
        event_id: owned_event_id!("$member"),
        joined_at: ts(1),
        intent: None,
        transports: Vec::new(),
        livekit_identities: Vec::new(),
        encrypted_event: None,
    }
}

/// A process that ended without leaving leaves its sticky membership in the
/// call under a member id of its own, which peers take for this device.
#[test]
fn the_sticky_memberships_of_this_device_but_another_member_are_left_behind() {
    let members = [
        member("@me:localhost", "MYDEVICE", "old", MembershipKind::Sticky),
        member(
            "@me:localhost",
            "MYDEVICE",
            "current",
            MembershipKind::Sticky,
        ),
        member(
            "@me:localhost",
            "OTHER",
            "elsewhere",
            MembershipKind::Sticky,
        ),
        member(
            "@you:localhost",
            "MYDEVICE",
            "yours",
            MembershipKind::Sticky,
        ),
        member(
            "@me:localhost",
            "MYDEVICE",
            "@me:localhost:MYDEVICE",
            MembershipKind::State,
        ),
    ];

    assert_eq!(
        sticky_left_behind(&members, device(), Some("current")),
        ["old"]
    );
    assert_eq!(
        sticky_left_behind(&members, device(), None),
        ["old", "current"]
    );
}
