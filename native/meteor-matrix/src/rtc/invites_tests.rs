use super::*;
use crate::rtc::members::{CallMember, Join, MembershipKind, joined_membership};
use ruma::{UInt, event_id, owned_event_id, owned_user_id, user_id};

const ALICE: &str = "@alice:localhost";
const BOB: &str = "@bob:localhost";

fn ts(ms: u64) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(ms))
}

fn raw(value: Value) -> Raw<AnySyncTimelineEvent> {
    match serde_json::value::to_raw_value(&value) {
        Ok(raw) => Raw::from_json(raw),
        Err(error) => panic!("{error}"),
    }
}

fn ring_content(sender_ts: u64) -> Value {
    json!({
        "slot_id": "m.call#ROOM",
        "msc4354_sticky_key": "m.call#ROOM",
        "notification_type": "ring",
        "m.mentions": { "user_ids": [], "room": true },
        "m.relates_to": { "rel_type": "m.reference", "event_id": "$member" },
        "sender_ts": sender_ts,
        "lifetime": 90_000,
        "m.call.intent": "video",
    })
}

fn event(event_id: &str, sender: &str, origin: u64, content: Value) -> Raw<AnySyncTimelineEvent> {
    event_of_type(RTC_NOTIFICATION, event_id, sender, origin, content)
}

fn event_of_type(
    event_type: &str,
    event_id: &str,
    sender: &str,
    origin: u64,
    content: Value,
) -> Raw<AnySyncTimelineEvent> {
    raw(json!({
        "type": event_type, "event_id": event_id, "sender": sender,
        "origin_server_ts": origin, "content": content,
    }))
}

fn notification(event_id: &str, sender: &str, origin: u64, content: Value) -> NotificationEvent {
    match NotificationEvent::parse(&event(event_id, sender, origin, content)) {
        Some(notification) => notification,
        None => panic!("not a notification"),
    }
}

fn member(user: &str, device: &str) -> CallMember {
    CallMember {
        user_id: match UserId::parse(user) {
            Ok(user) => user,
            Err(error) => panic!("{error}"),
        },
        device_id: Some(device.to_owned()),
        member_id: format!("{user}:{device}"),
        kind: MembershipKind::Sticky,
        event_id: owned_event_id!("$member"),
        joined_at: ts(0),
        intent: None,
        transports: Vec::new(),
        livekit_identities: Vec::new(),
        encrypted_event: None,
    }
}

fn members(of: &[(&str, &str)]) -> CallMembers {
    CallMembers {
        members: of
            .iter()
            .map(|(user, device)| member(user, device))
            .collect(),
        next_expiry: None,
    }
}

struct Room {
    notifications: Vec<NotificationEvent>,
    declined: BTreeSet<OwnedEventId>,
    push_notified: BTreeSet<OwnedEventId>,
    members: CallMembers,
    joins: BTreeMap<OwnedEventId, Option<Join>>,
    callers_left: BTreeSet<OwnedEventId>,
    unreadable: BTreeSet<OwnedUserId>,
    own_activity: Vec<MilliSecondsSinceUnixEpoch>,
    ahead_of_sync: BTreeSet<OwnedEventId>,
    room_notifiers: BTreeSet<OwnedUserId>,
    direct: bool,
    first_seen: BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch>,
    answering: bool,
    answered_here: BTreeSet<OwnedEventId>,
}

impl Room {
    /// Alice, who may notify the room, rang Bob in their direct chat at
    /// 1000 and is in the call.
    fn rung() -> Self {
        Self {
            notifications: vec![notification("$ring", ALICE, 1_000, ring_content(1_000))],
            declined: BTreeSet::new(),
            push_notified: BTreeSet::new(),
            members: members(&[(ALICE, "ALICEDEVICE")]),
            joins: BTreeMap::from([(
                owned_event_id!("$member"),
                Some(member(ALICE, "ALICEDEVICE").join()),
            )]),
            callers_left: BTreeSet::new(),
            unreadable: BTreeSet::new(),
            own_activity: Vec::new(),
            ahead_of_sync: BTreeSet::new(),
            room_notifiers: BTreeSet::from([owned_user_id!("@alice:localhost")]),
            direct: true,
            first_seen: BTreeMap::new(),
            answering: false,
            answered_here: BTreeSet::new(),
        }
    }

    fn rung_for<'a>(&'a self, user: &'a UserId, now: u64) -> Rung<'a> {
        Rung {
            notifications: &self.notifications,
            declined: &self.declined,
            push_notified: &self.push_notified,
            members: &self.members,
            joins: &self.joins,
            callers_left: &self.callers_left,
            unreadable: &self.unreadable,
            own_activity: &self.own_activity,
            ahead_of_sync: &self.ahead_of_sync,
            own_user_id: user,
            room_notifiers: &self.room_notifiers,
            direct: self.direct,
            first_seen: &self.first_seen,
            answering: self.answering,
            answered_here: &self.answered_here,
            now: ts(now),
        }
    }

    fn for_bob_at(&self, now: u64) -> Option<Ringing> {
        self.rung_for(user_id!("@bob:localhost"), now).ringing()
    }
}

fn alices_ring(expires_at: u64) -> Option<Ringing> {
    Some(Ringing {
        event_id: owned_event_id!("$ring"),
        sender: owned_user_id!("@alice:localhost"),
        kind: NotificationKind::Ring,
        intent: Some(CallIntent::Video),
        expires_at: ts(expires_at),
    })
}

#[test]
fn nothing_rings_longer_than_two_minutes_after_it_arrived() {
    let mut room = Room::rung();
    room.notifications = vec![notification(
        "$ring",
        ALICE,
        1_000_000,
        ring_content(1_000_000),
    )];
    room.first_seen
        .insert(owned_event_id!("$ring"), ts(500_000));
    assert_eq!(room.for_bob_at(500_000), alices_ring(620_000));
    assert_eq!(room.for_bob_at(619_999), alices_ring(620_000));
    assert_eq!(room.for_bob_at(620_000), None);
    room.first_seen.clear();
    assert_eq!(room.for_bob_at(619_999), alices_ring(739_999));
}

#[test]
fn a_notification_of_element_call_is_read_with_its_kind_and_intent() {
    let read = notification("$ring", ALICE, 1_500, ring_content(1_000));
    assert_eq!(
        read,
        NotificationEvent {
            event_id: owned_event_id!("$ring"),
            sender: owned_user_id!("@alice:localhost"),
            origin_server_ts: ts(1_500),
            key: Some("m.call#ROOM".to_owned()),
            invite: Some(Invite {
                kind: Some(NotificationKind::Ring),
                intent: Some(CallIntent::Video),
                mentions: Mentions {
                    user_ids: BTreeSet::new(),
                    room: true,
                },
                expires_at: ts(91_000),
            }),
            membership: Some(owned_event_id!("$member")),
        }
    );
    let mut content = ring_content(1_000);
    content["notification_type"] = json!("notification");
    content["m.call.intent"] = json!("audio");
    let read = notification("$ring", ALICE, 1_000, content);
    assert_eq!(
        read.invite.map(|invite| (invite.kind, invite.intent)),
        Some((
            Some(NotificationKind::Notification),
            Some(CallIntent::Audio)
        ))
    );
}

#[test]
fn the_stable_invite_is_read_without_the_fields_of_element_call() {
    let content = json!({
        "slot_id": "m.call#room",
        "sticky_key": "m.call#room",
        "m.mentions": { "user_ids": ["@bob:localhost"] },
        "sender_ts": 1_000,
        "lifetime": 90_000,
    });
    let raw = event_of_type("m.rtc.invite", "$ring", ALICE, 1_000, content);
    let read = NotificationEvent::parse(&raw);
    assert_eq!(
        read.and_then(|read| Some((read.key?, read.invite?))),
        Some((
            "m.call#room".to_owned(),
            Invite {
                kind: None,
                intent: None,
                mentions: Mentions {
                    user_ids: BTreeSet::from([owned_user_id!("@bob:localhost")]),
                    room: false,
                },
                expires_at: ts(91_000),
            }
        ))
    );
}

#[test]
fn without_a_kind_a_notification_rings_in_a_direct_chat_and_notifies_elsewhere() {
    let mut content = ring_content(1_000);
    content["notification_type"] = json!("unknown");
    let mut room = Room::rung();
    room.notifications = vec![notification("$ring", ALICE, 1_000, content)];
    assert_eq!(
        room.for_bob_at(2_000).map(|ringing| ringing.kind),
        Some(NotificationKind::Ring)
    );
    room.direct = false;
    assert_eq!(
        room.for_bob_at(2_000).map(|ringing| ringing.kind),
        Some(NotificationKind::Notification)
    );
}

#[test]
fn a_notification_without_its_fields_or_of_another_slot_rings_nobody() {
    let revoked = notification(
        "$revoke",
        ALICE,
        1_000,
        json!({ "msc4354_sticky_key": "m.call#ROOM" }),
    );
    assert_eq!(revoked.key.as_deref(), Some("m.call#ROOM"));
    assert_eq!(revoked.invite, None);
    for field in ["sender_ts", "lifetime", "m.mentions"] {
        let mut content = ring_content(1_000);
        content[field] = json!("unknown");
        assert_eq!(notification("$ring", ALICE, 1_000, content).invite, None);
    }
    let mut content = ring_content(1_000);
    content["m.mentions"] = json!({ "user_ids": [], "room": false });
    assert_eq!(notification("$ring", ALICE, 1_000, content).invite, None);
    let mut content = ring_content(1_000);
    content["slot_id"] = json!("m.other#ROOM");
    content["msc4354_sticky_key"] = json!("m.other#ROOM");
    assert_eq!(notification("$ring", ALICE, 1_000, content).invite, None);
}

#[test]
fn other_events_are_neither_notifications_nor_declines() {
    let message = event_of_type(
        "m.room.message",
        "$message",
        ALICE,
        1_000,
        ring_content(1_000),
    );
    assert_eq!(NotificationEvent::parse(&message), None);
    assert_eq!(decline_of(&message), None);
}

#[test]
fn a_decline_references_the_notification() {
    let decline = event_of_type(
        RTC_DECLINE,
        "$decline",
        BOB,
        2_000,
        decline_content(&owned_event_id!("$ring")),
    );
    assert_eq!(
        decline_of(&decline),
        Some((owned_user_id!("@bob:localhost"), owned_event_id!("$ring")))
    );
    let stable = event_of_type(
        "m.rtc.decline",
        "$decline",
        BOB,
        2_000,
        decline_content(&owned_event_id!("$ring")),
    );
    assert!(decline_of(&stable).is_some());
    let annotation = event_of_type(
        RTC_DECLINE,
        "$decline",
        BOB,
        2_000,
        json!({ "m.relates_to": { "rel_type": "m.annotation", "event_id": "$ring" } }),
    );
    assert_eq!(decline_of(&annotation), None);
}

#[test]
fn a_decline_is_keyed_by_the_notification_as_the_msc_and_element_call_have_it() {
    assert_eq!(
        decline_content(&owned_event_id!("$ring")),
        json!({
            "m.relates_to": { "rel_type": "m.reference", "event_id": "$ring" },
            "msc4354_sticky_key": "$ring",
        })
    );
}

#[test]
fn a_notification_carries_what_element_call_sends() {
    let content = notification_content(
        NotificationKind::Ring,
        CallIntent::Audio,
        &owned_event_id!("$member"),
        &[owned_user_id!("@bob:localhost")],
        ts(1_000),
    );
    assert_eq!(
        content,
        json!({
            "slot_id": "m.call#ROOM",
            "msc4354_sticky_key": "m.call#ROOM",
            "notification_type": "ring",
            "m.mentions": { "user_ids": ["@bob:localhost"], "room": true },
            "m.relates_to": { "rel_type": "m.reference", "event_id": "$member" },
            "sender_ts": 1_000,
            "lifetime": 90_000,
            "m.call.intent": "audio",
        })
    );
    let read = notification("$ring", ALICE, 1_000, content);
    assert_eq!(
        read.invite.map(|invite| invite.expires_at),
        Some(ts(91_000))
    );
}

#[test]
fn a_live_notification_of_a_caller_in_the_call_rings_until_it_expires() {
    let room = Room::rung();
    assert_eq!(room.for_bob_at(1_000), alices_ring(91_000));
    assert_eq!(room.for_bob_at(90_999), alices_ring(91_000));
    assert_eq!(room.for_bob_at(91_000), None);
}

#[test]
fn only_a_mention_of_the_user_or_one_of_the_room_by_whoever_may_notify_it_rings() {
    let mut room = Room::rung();
    room.room_notifiers.clear();
    assert_eq!(room.for_bob_at(2_000), None);
    let mut content = ring_content(1_000);
    content["m.mentions"] = json!({ "user_ids": ["@carol:localhost"] });
    room.room_notifiers = BTreeSet::from([owned_user_id!("@alice:localhost")]);
    room.notifications = vec![notification("$ring", ALICE, 1_000, content)];
    assert_eq!(room.for_bob_at(2_000), None);
    let mut content = ring_content(1_000);
    content["m.mentions"] = json!({ "user_ids": [BOB] });
    room.room_notifiers.clear();
    room.notifications = vec![notification("$ring", ALICE, 1_000, content)];
    assert_eq!(room.for_bob_at(2_000), alices_ring(91_000));
}

#[test]
fn a_notification_not_meant_to_ring_the_user_tells_of_the_call_when_the_push_rules_notify() {
    let mut room = Room::rung();
    room.room_notifiers.clear();
    room.push_notified.insert(owned_event_id!("$ring"));
    let told = alices_ring(91_000).map(|ringing| Ringing {
        kind: NotificationKind::Notification,
        ..ringing
    });
    assert_eq!(room.for_bob_at(2_000), told);
    room.declined.insert(owned_event_id!("$ring"));
    assert_eq!(room.for_bob_at(2_000), None);
    room.declined.clear();
    room.room_notifiers = BTreeSet::from([owned_user_id!("@alice:localhost")]);
    assert_eq!(room.for_bob_at(2_000), alices_ring(91_000));
}

#[test]
fn own_notifications_never_ring() {
    let mut room = Room::rung();
    room.members = members(&[]);
    room.unreadable = BTreeSet::from([owned_user_id!("@alice:localhost")]);
    assert!(
        room.rung_for(user_id!("@bob:localhost"), 2_000)
            .rings(&owned_event_id!("$ring"))
    );
    let ringing = room.rung_for(user_id!("@alice:localhost"), 2_000).ringing();
    assert_eq!(ringing, None);
}

#[test]
fn a_caller_whose_membership_is_not_decrypted_yet_may_be_in_the_call() {
    let mut room = Room::rung();
    room.members = members(&[]);
    assert_eq!(room.for_bob_at(2_000), None);
    room.unreadable = BTreeSet::from([owned_user_id!("@alice:localhost")]);
    assert_eq!(room.for_bob_at(2_000), alices_ring(91_000));
}

#[test]
fn a_notification_the_user_joined_or_left_the_call_after_does_not_ring_again() {
    let mut room = Room::rung();
    room.own_activity = vec![ts(999)];
    assert_eq!(room.for_bob_at(2_000), alices_ring(91_000));
    room.own_activity.push(ts(1_000));
    assert_eq!(room.for_bob_at(2_000), None);
}

#[test]
fn a_declined_notification_stops_ringing() {
    let mut room = Room::rung();
    room.declined.insert(owned_event_id!("$ring"));
    assert_eq!(room.for_bob_at(2_000), None);
}

#[test]
fn a_notification_answered_here_stays_answered_without_a_membership_to_tell() {
    let mut room = Room::rung();
    room.answered_here.insert(owned_event_id!("$ring"));
    let bob = user_id!("@bob:localhost");
    assert_eq!(room.for_bob_at(2_000), None);
    assert_eq!(
        room.rung_for(bob, 2_000).silenced(event_id!("$ring")),
        Some(Silence::Answered)
    );
}

#[test]
fn ringing_stops_once_the_caller_left_or_the_call_ended() {
    let mut room = Room::rung();
    room.members = members(&[(BOB, "OTHER"), ("@carol:localhost", "CAROL")]);
    room.members.members.retain(|member| member.user_id != BOB);
    assert_eq!(room.for_bob_at(2_000), None);
    room.members = members(&[]);
    assert_eq!(room.for_bob_at(2_000), None);
}

#[test]
fn ringing_stops_once_another_device_of_the_user_is_in_the_call() {
    let mut room = Room::rung();
    room.members = members(&[(ALICE, "ALICEDEVICE"), (BOB, "BOBSPHONE")]);
    assert_eq!(room.for_bob_at(2_000), None);
}

#[test]
fn ringing_stops_once_this_device_answers() {
    let mut room = Room::rung();
    room.answering = true;
    assert_eq!(room.for_bob_at(2_000), None);
}

#[test]
fn a_later_notification_of_the_same_key_takes_the_earlier_back() {
    let mut room = Room::rung();
    room.notifications.push(notification(
        "$revoke",
        ALICE,
        2_000,
        json!({ "msc4354_sticky_key": "m.call#ROOM" }),
    ));
    assert_eq!(room.for_bob_at(3_000), None);
}

#[test]
fn a_notification_of_another_sender_or_key_takes_nothing_back() {
    let mut room = Room::rung();
    room.notifications.push(notification(
        "$other-sender",
        "@carol:localhost",
        2_000,
        json!({ "msc4354_sticky_key": "m.call#ROOM" }),
    ));
    room.notifications.push(notification(
        "$other-key",
        ALICE,
        2_000,
        json!({ "msc4354_sticky_key": "elsewhere" }),
    ));
    assert_eq!(
        room.for_bob_at(3_000).map(|ringing| ringing.event_id),
        Some(owned_event_id!("$ring"))
    );
}

#[test]
fn the_newest_of_several_ringing_notifications_rings() {
    let mut room = Room::rung();
    room.members = members(&[(ALICE, "ALICEDEVICE"), ("@carol:localhost", "CAROL")]);
    let mut carols = ring_content(5_000);
    carols["msc4354_sticky_key"] = json!("m.call#ROOM");
    room.notifications
        .push(notification("$carol", "@carol:localhost", 5_000, carols));
    room.room_notifiers
        .insert(owned_user_id!("@carol:localhost"));
    assert_eq!(
        room.for_bob_at(6_000).map(|ringing| ringing.event_id),
        Some(owned_event_id!("$carol"))
    );
}

fn sent_ring(mentioned: &[&str]) -> SentRing {
    SentRing::of(
        owned_event_id!("$ring"),
        mentioned
            .iter()
            .map(|user| match UserId::parse(*user) {
                Ok(user) => user,
                Err(error) => panic!("{error}"),
            })
            .collect(),
        ts(10_000),
        NOTIFICATION_LIFETIME,
    )
}

fn users(of: &[&str]) -> BTreeSet<OwnedUserId> {
    sent_ring(of).mentioned.into_iter().collect()
}

#[test]
fn a_sent_ring_rings_for_its_lifetime_then_goes_unanswered() {
    let ring = sent_ring(&[BOB]);

    assert_eq!(ring.expires_at, ts(100_000));
    assert_eq!(
        ring.state(&users(&[]), false, ts(99_999)),
        Some(SentRingState::Ringing)
    );
    assert_eq!(
        ring.state(&users(&[]), false, ts(100_000)),
        Some(SentRingState::Unanswered)
    );
}

#[test]
fn a_sent_ring_never_lasts_longer_than_two_minutes() {
    let ring = SentRing::of(
        owned_event_id!("$ring"),
        Vec::new(),
        ts(10_000),
        Duration::from_secs(3_600),
    );

    assert_eq!(ring.expires_at, ts(130_000));
}

#[test]
fn a_sent_ring_is_declined_once_everyone_it_rang_declined() {
    let ring = sent_ring(&[BOB, "@carol:localhost"]);

    assert_eq!(
        ring.state(&users(&[BOB]), false, ts(20_000)),
        Some(SentRingState::Ringing)
    );
    assert_eq!(
        ring.state(&users(&[BOB, ALICE]), false, ts(20_000)),
        Some(SentRingState::Ringing),
        "a decline of someone it did not ring counts for nothing"
    );
    assert_eq!(
        ring.state(&users(&[BOB, "@carol:localhost"]), false, ts(200_000)),
        Some(SentRingState::Declined)
    );
}

#[test]
fn a_ring_of_the_whole_room_is_not_declined() {
    let ring = sent_ring(&[]);

    assert_eq!(
        ring.state(&users(&[BOB]), false, ts(20_000)),
        Some(SentRingState::Ringing)
    );
}

#[test]
fn a_sent_ring_ends_once_someone_else_is_in_the_call() {
    let ring = sent_ring(&[BOB]);

    assert_eq!(ring.state(&users(&[]), true, ts(20_000)), None);
    assert_eq!(ring.state(&users(&[BOB]), true, ts(200_000)), None);
}

#[test]
fn a_ring_that_stops_tells_why() {
    let bob = user_id!("@bob:localhost");
    let ring = owned_event_id!("$ring");
    let silenced = |room: &Room, now: u64| room.rung_for(bob, now).silenced(&ring);

    let room = Room::rung();
    assert_eq!(silenced(&room, 2_000), None);
    assert_eq!(silenced(&room, 91_000), Some(Silence::RangOut));
    assert_eq!(
        room.rung_for(bob, 2_000)
            .silenced(&owned_event_id!("$other")),
        None
    );

    let mut declined = Room::rung();
    declined.declined.insert(ring.clone());
    assert_eq!(silenced(&declined, 2_000), Some(Silence::Declined));

    let mut answered = Room::rung();
    answered.own_activity.push(ts(1_500));
    assert_eq!(silenced(&answered, 2_000), Some(Silence::Answered));
    let mut joined = Room::rung();
    joined.members = members(&[(ALICE, "ALICEDEVICE"), (BOB, "BOBDEVICE")]);
    assert_eq!(silenced(&joined, 2_000), Some(Silence::Answered));

    let mut hung_up = Room::rung();
    hung_up.members = members(&[]);
    assert_eq!(silenced(&hung_up, 2_000), Some(Silence::CallerLeft));
    let mut rang_again = Room::rung();
    rang_again
        .notifications
        .push(notification("$again", ALICE, 1_500, ring_content(1_500)));
    assert_eq!(silenced(&rang_again, 2_000), Some(Silence::CallerLeft));
}

/// A push told of the ring while sync is behind: the members are as they
/// were before the call, which is no sign of a caller that hung up.
#[test]
fn a_ring_ahead_of_sync_is_ended_only_by_what_is_known() {
    let bob = user_id!("@bob:localhost");
    let ring = owned_event_id!("$ring");
    let silenced = |room: &Room| room.rung_for(bob, 2_000).silenced(&ring);
    let mut ahead = Room::rung();
    ahead.members = members(&[]);
    ahead.ahead_of_sync.insert(ring.clone());

    assert_eq!(silenced(&ahead), None);
    assert_eq!(ahead.for_bob_at(2_000), None);

    ahead.answered_here.insert(ring.clone());
    assert_eq!(silenced(&ahead), Some(Silence::Answered));
    ahead.declined.insert(ring.clone());
    assert_eq!(silenced(&ahead), Some(Silence::Declined));

    let mut caught_up = Room::rung();
    caught_up.ahead_of_sync.insert(ring.clone());
    assert_eq!(caught_up.for_bob_at(2_000), alices_ring(91_000));
    let mut rang_again = Room::rung();
    rang_again.members = members(&[]);
    rang_again.ahead_of_sync.insert(ring.clone());
    rang_again
        .notifications
        .push(notification("$again", ALICE, 1_500, ring_content(1_500)));
    assert_eq!(silenced(&rang_again), Some(Silence::CallerLeft));
}

/// Alice's membership `event_id` of the join `member_id`, as Element Call
/// makes them: a sticky one with an ID of each join.
fn alices_membership(event_id: &str, member_id: &str) -> CallMember {
    CallMember {
        event_id: match EventId::parse(event_id) {
            Ok(event_id) => event_id,
            Err(error) => panic!("{error}"),
        },
        member_id: member_id.to_owned(),
        ..member(ALICE, "ALICEDEVICE")
    }
}

fn alice_in_call_as(membership: CallMember) -> CallMembers {
    CallMembers {
        members: vec![membership],
        next_expiry: None,
    }
}

fn ring_for(membership: &str, sender_ts: u64) -> Value {
    let mut content = ring_content(sender_ts);
    content["m.relates_to"]["event_id"] = json!(membership);
    content
}

fn without_key(mut content: Value) -> Value {
    if let Some(content) = content.as_object_mut() {
        content.remove("msc4354_sticky_key");
    }
    content
}

fn ringing_event(room: &Room, now: u64) -> Option<OwnedEventId> {
    room.for_bob_at(now).map(|ringing| ringing.event_id)
}

#[test]
fn a_ring_does_not_ring_again_once_its_caller_joins_anew() {
    let mut room = Room::rung();
    room.members = members(&[]);
    assert_eq!(ringing_event(&room, 2_000), None);

    room.members = alice_in_call_as(alices_membership("$member-again", "second-join"));

    assert_eq!(ringing_event(&room, 3_000), None);
    assert_eq!(
        room.rung_for(user_id!("@bob:localhost"), 3_000)
            .silenced(event_id!("$ring")),
        Some(Silence::CallerLeft)
    );
    room.notifications.push(notification(
        "$ring-again",
        ALICE,
        3_000,
        ring_for("$member-again", 3_000),
    ));
    assert_eq!(
        ringing_event(&room, 4_000),
        Some(owned_event_id!("$ring-again"))
    );
}

#[test]
fn declining_a_ring_after_calling_anew_leaves_nothing_ringing_without_sticky_keys() {
    let mut room = Room::rung();
    room.notifications = vec![notification(
        "$ring",
        ALICE,
        1_000,
        without_key(ring_content(1_000)),
    )];
    room.members = alice_in_call_as(alices_membership("$member-again", "second-join"));
    room.notifications.push(notification(
        "$ring-again",
        ALICE,
        3_000,
        without_key(ring_for("$member-again", 3_000)),
    ));
    assert_eq!(
        ringing_event(&room, 4_000),
        Some(owned_event_id!("$ring-again"))
    );

    room.declined.insert(owned_event_id!("$ring-again"));

    assert_eq!(ringing_event(&room, 5_000), None);
}

#[test]
fn a_later_ring_of_the_same_caller_takes_the_place_of_one_without_a_key() {
    let mut room = Room::rung();
    room.notifications = vec![
        notification("$ring", ALICE, 1_000, without_key(ring_content(1_000))),
        notification("$again", ALICE, 2_000, without_key(ring_content(2_000))),
    ];
    room.declined.insert(owned_event_id!("$again"));

    assert_eq!(ringing_event(&room, 3_000), None);
}

#[test]
fn a_ring_goes_on_while_its_callers_join_is_renewed() {
    let mut room = Room::rung();
    let renewed = alices_membership("$member-renewed", "first-join");
    room.joins.insert(
        owned_event_id!("$member"),
        Some(alices_membership("$member", "first-join").join()),
    );
    room.members = alice_in_call_as(renewed);

    assert_eq!(ringing_event(&room, 2_000), Some(owned_event_id!("$ring")));

    room.members = alice_in_call_as(alices_membership("$member-again", "second-join"));
    assert_eq!(ringing_event(&room, 2_000), None);
}

#[test]
fn a_ring_rings_while_the_membership_it_rang_for_is_not_known() {
    let mut room = Room::rung();
    room.joins.clear();
    let bob = user_id!("@bob:localhost");
    assert_eq!(ringing_event(&room, 2_000), Some(owned_event_id!("$ring")));
    assert!(room.rung_for(bob, 2_000).unresolved().is_empty());

    room.members = alice_in_call_as(alices_membership("$member-again", "first-join"));

    assert_eq!(ringing_event(&room, 2_000), Some(owned_event_id!("$ring")));
    assert_eq!(
        room.rung_for(bob, 2_000).unresolved(),
        BTreeSet::from([owned_event_id!("$member")])
    );
    room.joins.insert(
        owned_event_id!("$member"),
        Some(alices_membership("$member", "first-join").join()),
    );
    assert_eq!(ringing_event(&room, 2_000), Some(owned_event_id!("$ring")));
    assert!(room.rung_for(bob, 2_000).unresolved().is_empty());
}

#[test]
fn a_ring_whose_membership_is_gone_rings_no_more() {
    let mut room = Room::rung();
    room.members = alice_in_call_as(alices_membership("$member-again", "first-join"));
    room.joins = BTreeMap::from([(owned_event_id!("$member"), None)]);

    assert_eq!(ringing_event(&room, 2_000), None);
    let rung = room.rung_for(user_id!("@bob:localhost"), 2_000);
    assert_eq!(rung.silenced(event_id!("$ring")), Some(Silence::CallerLeft));
    assert!(rung.unresolved().is_empty());
}

#[test]
fn a_ring_whose_caller_left_since_does_not_wait_for_the_membership_it_rang_for() {
    let mut room = Room::rung();
    room.joins.clear();
    room.members = alice_in_call_as(alices_membership("$member-again", "second-join"));
    room.callers_left.insert(owned_event_id!("$ring"));

    assert_eq!(ringing_event(&room, 2_000), None);
    assert!(
        room.rung_for(user_id!("@bob:localhost"), 2_000)
            .unresolved()
            .is_empty()
    );
}

#[test]
fn a_ring_whose_caller_left_does_not_ring_again_for_a_join_not_decrypted_yet() {
    let mut room = Room::rung();
    room.members = members(&[]);
    room.callers_left.insert(owned_event_id!("$ring"));
    room.unreadable = BTreeSet::from([owned_user_id!("@alice:localhost")]);

    assert_eq!(ringing_event(&room, 2_000), None);
    let rung = room.rung_for(user_id!("@bob:localhost"), 2_000);
    assert_eq!(rung.silenced(event_id!("$ring")), Some(Silence::CallerLeft));
    assert!(rung.unresolved().is_empty());
}

#[test]
fn a_ring_without_a_membership_rings_while_its_caller_is_in_the_call() {
    let mut room = Room::rung();
    let mut content = ring_content(1_000);
    if let Some(content) = content.as_object_mut() {
        content.remove("m.relates_to");
    }
    room.notifications = vec![notification("$ring", ALICE, 1_000, content)];
    room.members = alice_in_call_as(alices_membership("$member-again", "second-join"));

    assert_eq!(ringing_event(&room, 2_000), Some(owned_event_id!("$ring")));
}

fn state_membership_event(
    event_id: &str,
    created_ts: u64,
    origin: u64,
) -> Raw<AnySyncTimelineEvent> {
    raw(json!({
        "type": "org.matrix.msc3401.call.member",
        "event_id": event_id,
        "sender": ALICE,
        "state_key": "_@alice:localhost_ALICEDEVICE_m.call",
        "origin_server_ts": origin,
        "content": {
            "application": "m.call", "call_id": "", "scope": "m.room",
            "device_id": "ALICEDEVICE", "expires": 14_400_000, "created_ts": created_ts,
            "foci_preferred": [],
        },
    }))
}

#[test]
fn a_state_membership_renewed_keeps_its_join_and_one_joined_anew_does_not() {
    let join = |event| joined_membership(&event).map(|(_, join)| join);
    let first = join(state_membership_event("$first", 1_000, 1_000));
    let renewed = join(state_membership_event("$renewed", 1_000, 50_000));
    let anew = join(state_membership_event("$anew", 60_000, 60_000));

    assert!(first.is_some());
    assert_eq!(first, renewed);
    assert_ne!(first, anew);
}

#[test]
fn a_sticky_membership_is_of_the_join_its_member_id_names() {
    let sticky = |event_id: &str, member_id: &str, origin: u64| {
        raw(json!({
            "type": "org.matrix.msc4143.rtc.member",
            "event_id": event_id,
            "sender": ALICE,
            "origin_server_ts": origin,
            "content": {
                "slot_id": "m.call#ROOM",
                "msc4354_sticky_key": member_id,
                "application": { "type": "m.call" },
                "member": { "id": member_id, "user_id": ALICE, "device_id": "ALICEDEVICE" },
                "transports": { "published": [] },
            },
        }))
    };
    let join = |event| joined_membership(&event).map(|(_, join)| join);
    let first = join(sticky("$first", "first-join", 1_000));

    assert!(first.is_some());
    assert_eq!(first, join(sticky("$renewed", "first-join", 50_000)));
    assert_ne!(first, join(sticky("$anew", "second-join", 60_000)));
    assert_eq!(
        join(event("$ring", ALICE, 1_000, ring_content(1_000))),
        None::<Join>
    );
}

/// Alice's state membership of her device, as of the join at `created`.
fn alices_state_membership(event_id: &str, created: u64) -> CallMember {
    CallMember {
        kind: MembershipKind::State,
        member_id: format!("{ALICE}:ALICEDEVICE"),
        joined_at: ts(created),
        ..alices_membership(event_id, "")
    }
}

#[test]
fn a_ring_of_a_state_membership_does_not_ring_again_once_its_caller_joins_anew() {
    let mut room = Room::rung();
    room.joins = BTreeMap::from([(
        owned_event_id!("$member"),
        Some(alices_state_membership("$member", 500).join()),
    )]);
    room.members = alice_in_call_as(alices_state_membership("$member-again", 2_000));

    assert_eq!(ringing_event(&room, 3_000), None);
    assert_eq!(
        room.rung_for(user_id!("@bob:localhost"), 3_000)
            .silenced(event_id!("$ring")),
        Some(Silence::CallerLeft)
    );
}

#[test]
fn a_ring_sent_after_joining_anew_rings_whatever_earlier_membership_of_the_device_it_references() {
    let mut room = Room::rung();
    room.joins = BTreeMap::from([(
        owned_event_id!("$member"),
        Some(alices_state_membership("$member", 500).join()),
    )]);
    room.members = alice_in_call_as(alices_state_membership("$member-again", 2_000));
    room.notifications = vec![notification("$ring", ALICE, 2_100, ring_content(2_100))];

    assert_eq!(ringing_event(&room, 3_000), Some(owned_event_id!("$ring")));
}

#[test]
fn a_ring_referencing_the_membership_of_another_device_does_not_ring_for_this_one() {
    let mut room = Room::rung();
    let other_device = CallMember {
        member_id: format!("{ALICE}:OTHERDEVICE"),
        ..alices_state_membership("$member", 500)
    };
    room.joins = BTreeMap::from([(owned_event_id!("$member"), Some(other_device.join()))]);
    room.members = alice_in_call_as(alices_state_membership("$member-again", 2_000));
    room.notifications = vec![notification("$ring", ALICE, 2_100, ring_content(2_100))];

    assert_eq!(ringing_event(&room, 3_000), None);
}

#[test]
fn a_ring_its_caller_left_since_does_not_ring_for_a_join_whose_clock_runs_behind() {
    let mut room = Room::rung();
    room.joins = BTreeMap::from([(
        owned_event_id!("$member"),
        Some(alices_state_membership("$member", 500).join()),
    )]);
    room.members = alice_in_call_as(alices_state_membership("$member-again", 900));
    room.callers_left.insert(owned_event_id!("$ring"));

    assert_eq!(ringing_event(&room, 3_000), None);
    assert_eq!(
        room.rung_for(user_id!("@bob:localhost"), 3_000)
            .silenced(event_id!("$ring")),
        Some(Silence::CallerLeft)
    );
}

#[test]
fn a_ring_referencing_a_membership_of_another_user_does_not_ring_for_the_same_membership_id() {
    let mut room = Room::rung();
    let of_carol = CallMember {
        user_id: owned_user_id!("@carol:localhost"),
        ..alices_state_membership("$member", 500)
    };
    room.joins = BTreeMap::from([(owned_event_id!("$member"), Some(of_carol.join()))]);
    room.members = alice_in_call_as(alices_state_membership("$member-again", 2_000));
    room.notifications = vec![notification("$ring", ALICE, 2_100, ring_content(2_100))];

    assert_eq!(ringing_event(&room, 3_000), None);
}
