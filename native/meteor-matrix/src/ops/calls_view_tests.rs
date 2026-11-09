use super::*;
use crate::rtc::{MembershipKind, open_slot_content};
use ruma::{UInt, owned_event_id, room_id, user_id};
use serde_json::json;

const ME: &str = "@me:localhost";

fn own() -> OwnDevice<'static> {
    OwnDevice {
        user_id: user_id!("@me:localhost"),
        device_id: "MINE",
    }
}

fn member(user: &str, device: &str, joined_at: u64) -> CallMember {
    CallMember {
        user_id: match UserId::parse(user) {
            Ok(user) => user,
            Err(error) => panic!("{error}"),
        },
        device_id: Some(device.to_owned()),
        member_id: format!("{device}-member"),
        kind: MembershipKind::Sticky,
        event_id: owned_event_id!("$member"),
        joined_at: MilliSecondsSinceUnixEpoch(UInt::new_saturating(joined_at)),
        intent: Some(CallIntent::Video),
        transports: Vec::new(),
        livekit_identities: vec![format!("{user}:{device}")],
        encrypted_event: None,
    }
}

fn slot(content: Option<serde_json::Value>) -> Slot {
    Slot::of([content.and_then(|content| match content {
        serde_json::Value::Object(object) => Some(object),
        _ => None,
    })])
}

fn call(slot: Slot, members: Vec<CallMember>) -> RoomCall {
    RoomCall {
        slot: slot.access(true),
        room_encrypted: true,
        members: CallMembers {
            members,
            next_expiry: None,
        },
        may_open_slot: false,
        may_publish_state: true,
        may_publish_sticky: true,
        members_may_publish_state: true,
        members_may_publish_sticky: true,
        may_open_to_members: false,
        power_levels: None,
    }
}

fn data(call: &RoomCall, status: Option<&OwnStatus>) -> CallSessionData {
    session_data(room_id!("!room:localhost"), call, own(), status, None, None)
}

#[test]
fn an_open_slot_lets_a_call_start() {
    let open = call(slot(Some(open_slot_content(true))), Vec::new());

    let data = data(&open, None);

    assert!(data.can_join);
    assert_eq!(data.slot.status, CallSlotStatusData::Open);
    assert!(data.media_encrypted);
    assert_eq!(data.own.state, OwnCallStateData::Idle);
}

#[test]
fn without_a_slot_only_a_call_of_others_can_be_joined() {
    let nobody = call(slot(None), vec![member(ME, "MINE", 1)]);
    let others = call(slot(None), vec![member("@bob:localhost", "BOB", 1)]);

    assert!(
        !data(&nobody, None).can_join,
        "its own membership is no call"
    );
    assert!(data(&others, None).can_join);
}

#[test]
fn a_closed_slot_lets_nobody_in() {
    let closed = json!({ "status": "closed", "application": { "type": "m.call" } });
    let ongoing = call(slot(Some(closed)), vec![member("@bob:localhost", "BOB", 1)]);

    let data = data(&ongoing, None);

    assert!(!data.can_join);
    assert_eq!(data.slot.status, CallSlotStatusData::Closed);
}

#[test]
fn the_power_levels_of_the_membership_kind_decide() {
    let mut no_state = call(slot(Some(open_slot_content(true))), Vec::new());
    no_state.may_publish_state = false;
    let sticky = Capabilities {
        delayed_leave: true,
        sticky: true,
        sfu: true,
    };
    let state = Capabilities {
        sticky: false,
        ..sticky
    };

    assert!(no_state.may_join(own(), Some(sticky)));
    assert!(!no_state.may_join(own(), Some(state)));
    assert!(!no_state.may_join(own(), None), "unknown is taken as state");
}

#[test]
fn a_device_in_the_call_cannot_join_it_again() {
    let open = call(
        slot(Some(open_slot_content(true))),
        vec![member(ME, "MINE", 1)],
    );
    let joined = OwnStatus {
        state: OwnCallStateData::Joined,
        intent: CallIntent::Audio,
        member_id: Some("MINE-member".to_owned()),
        error: None,
        ended: None,
        ring: None,
    };

    let data = data(&open, Some(&joined));

    assert!(!data.can_join);
    assert_eq!(data.own.state, OwnCallStateData::Joined);
    assert_eq!(data.own.intent, Some(CallIntentData::Audio));
    assert_eq!(data.own.member_id.as_deref(), Some("MINE-member"));
}

#[test]
fn only_this_device_is_the_own_one() {
    let members = vec![
        member(ME, "OTHER", 1),
        member(ME, "MINE", 2),
        member("@bob:localhost", "MINE", 3),
    ];
    let both = call(slot(Some(open_slot_content(true))), members);

    let data = data(&both, None);

    let own: Vec<bool> = data
        .participants
        .iter()
        .map(|participant| participant.is_own_device)
        .collect();
    assert_eq!(own, [false, true, false]);
    assert_eq!(data.participants[0].joined_at_millis, 1);
    assert_eq!(
        data.participants[0].livekit_identities,
        [format!("{ME}:OTHER")]
    );
}

#[test]
fn media_is_unencrypted_in_an_unencrypted_room() {
    let mut plain = call(slot(Some(open_slot_content(false))), Vec::new());
    plain.room_encrypted = false;
    plain.slot = slot(Some(open_slot_content(false))).access(false);
    let mut no_slot = call(slot(None), Vec::new());
    no_slot.room_encrypted = false;

    assert!(!data(&plain, None).media_encrypted);
    assert!(!data(&no_slot, None).media_encrypted);
}

#[test]
fn capabilities_are_told_once_known() {
    let open = call(slot(Some(open_slot_content(true))), Vec::new());
    let capabilities = Capabilities {
        delayed_leave: false,
        sticky: true,
        sfu: true,
    };

    let data = session_data(
        room_id!("!room:localhost"),
        &open,
        own(),
        None,
        Some(capabilities),
        None,
    );

    assert_eq!(
        data.capabilities,
        Some(CallCapabilitiesData {
            delayed_leave: false,
            sticky_membership: true,
            sfu: true,
        })
    );
}

#[test]
fn an_encrypted_room_tells_why_its_open_slot_takes_no_call() {
    let unencrypted = call(slot(Some(open_slot_content(false))), Vec::new());
    let unknown = call(
        slot(Some(json!({
            "status": "open",
            "application": { "type": "m.call" },
            "encryption": { "type": "m.other_scheme" },
        }))),
        vec![member("@bob:localhost", "BOB", 1)],
    );

    let unencrypted = data(&unencrypted, None);
    let unknown = data(&unknown, None);

    assert_eq!(
        unencrypted.slot.status,
        CallSlotStatusData::EncryptionMissing
    );
    assert!(!unencrypted.can_join);
    assert_eq!(unknown.slot.status, CallSlotStatusData::UnknownEncryption);
    assert!(!unknown.can_join);
    assert!(unknown.media_encrypted);
}

#[test]
fn a_call_that_ended_without_hanging_up_says_why_and_may_be_joined_again() {
    let open = call(slot(Some(open_slot_content(true))), Vec::new());
    let ended = OwnStatus {
        state: OwnCallStateData::Ended,
        intent: CallIntent::Audio,
        member_id: None,
        error: None,
        ended: Some(CallEndReasonData::RemovedElsewhere),
        ring: None,
    };

    let data = data(&open, Some(&ended));

    assert_eq!(data.own.state, OwnCallStateData::Ended);
    assert_eq!(
        data.own.end_reason,
        Some(CallEndReasonData::RemovedElsewhere)
    );
    assert!(data.can_join);
}

#[test]
fn the_session_tells_who_may_write_memberships() {
    let mut restricted = call(slot(Some(open_slot_content(true))), Vec::new());
    restricted.members_may_publish_state = false;
    restricted.may_publish_state = false;
    restricted.may_open_to_members = true;
    let state = Capabilities {
        delayed_leave: true,
        sticky: false,
        sfu: true,
    };

    let data = session_data(
        room_id!("!room:localhost"),
        &restricted,
        own(),
        None,
        Some(state),
        None,
    );

    assert!(!data.can_join);
    assert_eq!(
        data.membership,
        CallMembershipData {
            may_publish: false,
            members_may_publish: false,
            can_open_to_members: true,
        }
    );
    let sticky = Capabilities {
        sticky: true,
        ..state
    };
    let data = session_data(
        room_id!("!room:localhost"),
        &restricted,
        own(),
        None,
        Some(sticky),
        None,
    );
    assert!(
        data.membership.members_may_publish,
        "sticky ones are messages"
    );
    assert!(data.can_join);
}

fn ringing(state: OwnCallStateData) -> OwnStatus {
    OwnStatus {
        state,
        intent: CallIntent::Audio,
        member_id: None,
        error: None,
        ended: None,
        ring: Some(SentRing {
            event_id: owned_event_id!("$ring"),
            mentioned: vec![user_id!("@bob:localhost").to_owned()],
            expires_at: MilliSecondsSinceUnixEpoch(UInt::new_saturating(90_000)),
        }),
    }
}

fn at(ms: u64) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(ms))
}

#[test]
fn the_ring_this_device_sent_is_told_while_it_is_in_the_call() {
    let alone = call(
        slot(Some(open_slot_content(true))),
        vec![member(ME, "MINE", 1)],
    );
    let nobody = BTreeSet::new();
    let bob = BTreeSet::from([user_id!("@bob:localhost").to_owned()]);

    let of = |state, declined_by: &BTreeSet<OwnedUserId>, now| {
        ring_data(&alone, own(), Some(&ringing(state)), declined_by, now).map(|ring| ring.state)
    };

    assert_eq!(
        of(OwnCallStateData::Joining, &nobody, at(1)),
        Some(OutgoingRingStateData::Ringing)
    );
    assert_eq!(
        of(OwnCallStateData::Joined, &nobody, at(90_000)),
        Some(OutgoingRingStateData::Unanswered)
    );
    assert_eq!(
        of(OwnCallStateData::Joined, &bob, at(1)),
        Some(OutgoingRingStateData::Declined)
    );
    assert_eq!(of(OwnCallStateData::Leaving, &nobody, at(1)), None);
    assert_eq!(of(OwnCallStateData::Ended, &bob, at(1)), None);
    assert_eq!(
        ring_data(&alone, own(), None, &nobody, at(1)),
        None,
        "this device is in no call"
    );
}

#[test]
fn the_ring_goes_once_someone_else_is_in_the_call() {
    let answered = call(
        slot(Some(open_slot_content(true))),
        vec![member(ME, "MINE", 1), member("@bob:localhost", "BOB", 2)],
    );

    let ring = ring_data(
        &answered,
        own(),
        Some(&ringing(OwnCallStateData::Joined)),
        &BTreeSet::new(),
        at(1),
    );

    assert_eq!(ring, None);
}

#[test]
fn a_ringing_ring_reads_differently_when_its_lifetime_runs_out() {
    let ring = |state| OutgoingRingData {
        event_id: "$ring".to_owned(),
        state,
        expires_at_millis: 90_000,
    };

    assert_eq!(
        ring_change(Some(&ring(OutgoingRingStateData::Ringing))),
        Some(at(90_000))
    );
    assert_eq!(
        ring_change(Some(&ring(OutgoingRingStateData::Declined))),
        None
    );
    assert_eq!(
        ring_change(Some(&ring(OutgoingRingStateData::Unanswered))),
        None
    );
    assert_eq!(ring_change(None), None);
}
