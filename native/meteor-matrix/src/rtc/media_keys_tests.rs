use super::*;
use crate::rtc::members::{CallMember, MembershipKind};
use ruma::{OwnedEventId, owned_event_id, room_id, user_id};
use serde_json::json;
use std::time::Duration;

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn key(index: u8, byte: u8) -> MediaKey {
    MediaKey {
        index,
        bytes: Zeroizing::new(vec![byte; MEDIA_KEY_LENGTH]),
    }
}

fn member(user: &str, device: Option<&str>, member_id: &str, kind: MembershipKind) -> CallMember {
    let event_id: OwnedEventId = owned_event_id!("$member");
    CallMember {
        user_id: must(OwnedUserId::try_from(user)),
        device_id: device.map(str::to_owned),
        member_id: member_id.to_owned(),
        kind,
        event_id,
        joined_at: MilliSecondsSinceUnixEpoch(1000u32.into()),
        intent: None,
        transports: Vec::new(),
        livekit_identities: vec![format!("{user}|{member_id}")],
        encrypted_event: None,
    }
}

fn sticky(user: &str, device: &str, member_id: &str) -> CallMember {
    member(user, Some(device), member_id, MembershipKind::Sticky)
}

fn own() -> OwnDevice<'static> {
    OwnDevice {
        user_id: user_id!("@me:localhost"),
        device_id: "MINE",
    }
}

fn received(user: &str, device: &str, member_id: &str, key: MediaKey) -> ReceivedKey {
    ReceivedKey {
        sender: KeySender {
            user_id: must(OwnedUserId::try_from(user)),
            device_id: device.to_owned(),
        },
        member_id: member_id.to_owned(),
        key,
        unverified: false,
    }
}

fn identities(keys: &[ParticipantKey]) -> Vec<(&str, u8)> {
    keys.iter()
        .map(|key| (key.identity.as_str(), key.key.index))
        .collect()
}

// The messages

#[test]
fn a_key_goes_out_as_both_the_msc_and_the_reference_implementation_read_it() {
    let content = key_content(room_id!("!call:localhost"), "member-1", "MINE", &key(7, 1));

    let encoded = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=";
    assert_eq!(
        content,
        json!({
            "room_id": "!call:localhost",
            "member_id": "member-1",
            "media_key": { "index": 7, "key": encoded },
            "keys": { "index": 7, "key": encoded },
            "member": { "id": "member-1", "claimed_device_id": "MINE" },
        })
    );
}

#[test]
fn a_new_key_is_random_and_as_long_as_the_msc_asks() {
    let first = must(MediaKey::generate(4));
    let second = must(MediaKey::generate(4));
    assert_eq!(first.index, 4);
    assert_eq!(first.bytes.len(), 32);
    assert_ne!(first.bytes, second.bytes);
}

#[test]
fn the_key_bytes_stay_out_of_debug_output() {
    let key = key(9, 0xab);
    let printed = format!("{key:?}");
    assert!(!printed.contains(key.base64().as_str()), "{printed}");
    assert!(!printed.contains("171"), "{printed}");
    assert!(printed.contains('9'), "{printed}");
}

#[test]
fn element_calls_key_message_is_read() {
    let content = json!({
        "room_id": "!call:localhost",
        "member_id": "uuid",
        "media_key": { "index": 255, "key": "AAEC" },
        "keys": { "index": 255, "key": "AAEC" },
        "member": { "claimed_device_id": "EC", "id": "uuid" },
    });

    let message = KeyMessage::parse(ELEMENT_ENCRYPTION_KEYS, &content);

    assert_eq!(
        message,
        Some(KeyMessage {
            room_id: "!call:localhost".to_owned(),
            member_id: "uuid".to_owned(),
            claimed_device_id: Some("EC".to_owned()),
            key: MediaKey {
                index: 255,
                bytes: Zeroizing::new(vec![0, 1, 2]),
            },
        })
    );
}

#[test]
fn the_msc_key_message_needs_no_claimed_device_and_older_fields_stand_in() {
    let msc = json!({
        "room_id": "!call:localhost",
        "member_id": "uuid",
        "media_key": { "index": 0, "key": "AAEC" },
    });
    let Some(message) = KeyMessage::parse(RTC_ENCRYPTION_KEY, &msc) else {
        panic!("not read");
    };
    assert_eq!(message.claimed_device_id, None);
    assert!(message.is_from("ANY"));

    let older = json!({
        "room_id": "!call:localhost",
        "keys": { "index": 1, "key": "AAEC" },
        "member": { "id": "uuid", "claimed_device_id": "EC" },
    });
    let Some(message) = KeyMessage::parse(ELEMENT_ENCRYPTION_KEYS, &older) else {
        panic!("not read");
    };
    assert_eq!(message.member_id, "uuid");
    assert_eq!(message.key.index, 1);
}

#[test]
fn what_is_no_key_message_is_not_read() {
    let valid = json!({
        "room_id": "!call:localhost",
        "member_id": "uuid",
        "media_key": { "index": 0, "key": "AAEC" },
        "member": { "claimed_device_id": "EC" },
    });
    assert!(KeyMessage::parse("m.room_key", &valid).is_none());
    let broken = [
        ("room_id", json!(null)),
        ("media_key", json!({ "index": 256, "key": "AAEC" })),
        ("media_key", json!({ "index": -1, "key": "AAEC" })),
        ("media_key", json!({ "index": 1.5, "key": "AAEC" })),
        ("media_key", json!({ "index": 0, "key": "" })),
        ("media_key", json!({ "index": 0, "key": "not base64!" })),
        ("media_key", json!({ "index": 0 })),
        ("member_id", json!(7)),
        ("member_id", json!(null)),
        ("member", json!({ "claimed_device_id": 7 })),
    ];
    for (field, value) in broken {
        let mut content = valid.clone();
        match value {
            Value::Null => {
                content.as_object_mut().map(|object| object.remove(field));
            }
            value => content[field] = value,
        }
        assert!(
            KeyMessage::parse(RTC_ENCRYPTION_KEY, &content).is_none(),
            "{content}"
        );
    }
}

#[test]
fn a_message_naming_another_device_than_its_sender_is_not_from_it() {
    let content = json!({
        "room_id": "!call:localhost",
        "member_id": "uuid",
        "media_key": { "index": 0, "key": "AAEC" },
        "member": { "claimed_device_id": "OTHER" },
    });
    let Some(message) = KeyMessage::parse(ELEMENT_ENCRYPTION_KEYS, &content) else {
        panic!("not read");
    };
    assert!(!message.is_from("SENDER"));
    assert!(message.is_from("OTHER"));
}

// Who a key goes to

#[test]
fn a_key_goes_to_every_other_device_that_names_itself() {
    let members = [
        sticky("@me:localhost", "MINE", "own"),
        sticky("@me:localhost", "PHONE", "phone"),
        sticky("@bob:localhost", "BOB", "bob"),
        member("@carol:localhost", None, "carol", MembershipKind::Sticky),
        member(
            "@dan:localhost",
            Some("DAN"),
            "@dan:localhost:DAN",
            MembershipKind::State,
        ),
    ];

    let to: Vec<(String, String, Option<MilliSecondsSinceUnixEpoch>)> = recipients(&members, own())
        .into_iter()
        .map(|recipient| {
            (
                recipient.user_id.to_string(),
                recipient.device_id,
                recipient.since,
            )
        })
        .collect();

    assert_eq!(
        to,
        [
            ("@bob:localhost".to_owned(), "BOB".to_owned(), None),
            (
                "@dan:localhost".to_owned(),
                "DAN".to_owned(),
                Some(MilliSecondsSinceUnixEpoch(1000u32.into()))
            ),
            ("@me:localhost".to_owned(), "PHONE".to_owned(), None),
        ]
    );
}

// Rotation

fn to(members: &[CallMember]) -> BTreeSet<Recipient> {
    recipients(members, own())
}

fn planned(outbound: &mut Outbound, now: Instant, members: &[CallMember]) -> Option<Rollout> {
    must(outbound.plan(now, &to(members)))
}

fn rollout(outbound: &mut Outbound, now: Instant, members: &[CallMember]) -> Rollout {
    match planned(outbound, now, members) {
        Some(rollout) => rollout,
        None => panic!("nothing to hand out"),
    }
}

#[test]
fn the_first_key_has_index_0_goes_to_everyone_and_is_used_at_once() {
    let mut outbound = Outbound::default();
    let members = [sticky("@bob:localhost", "BOB", "bob")];

    let first = rollout(&mut outbound, Instant::now(), &members);

    assert_eq!(first.key.index, 0);
    assert_eq!(first.to, to(&members));
    assert_eq!(first.use_after, Some(Duration::ZERO));
}

#[test]
fn the_first_key_is_made_and_used_alone_in_the_call() {
    let mut outbound = Outbound::default();

    let first = rollout(&mut outbound, Instant::now(), &[]);

    assert!(first.to.is_empty());
    assert_eq!(first.use_after, Some(Duration::ZERO));
}

#[test]
fn nothing_changes_while_the_members_stay() {
    let mut outbound = Outbound::default();
    let members = [sticky("@bob:localhost", "BOB", "bob")];
    let now = Instant::now();
    rollout(&mut outbound, now, &members);

    assert_eq!(
        planned(&mut outbound, now + ROTATION_GRACE * 2, &members),
        None
    );
}

#[test]
fn a_newcomer_gets_the_current_key_while_it_is_young() {
    let mut outbound = Outbound::default();
    let bob = sticky("@bob:localhost", "BOB", "bob");
    let carol = sticky("@carol:localhost", "CAROL", "carol");
    let now = Instant::now();
    let first = rollout(&mut outbound, now, std::slice::from_ref(&bob));

    let joined = rollout(
        &mut outbound,
        now + ROTATION_GRACE - Duration::from_millis(1),
        &[bob, carol.clone()],
    );

    assert_eq!(joined.key, first.key);
    assert_eq!(joined.to, to(&[carol]));
    assert_eq!(joined.use_after, None);
}

#[test]
fn a_newcomer_gets_a_new_key_with_everyone_once_the_current_one_is_old() {
    let mut outbound = Outbound::default();
    let bob = sticky("@bob:localhost", "BOB", "bob");
    let carol = sticky("@carol:localhost", "CAROL", "carol");
    let now = Instant::now();
    let first = rollout(&mut outbound, now, std::slice::from_ref(&bob));
    let members = [bob, carol];

    let rotated = rollout(&mut outbound, now + ROTATION_GRACE, &members);

    assert_eq!(rotated.key.index, 1);
    assert_ne!(rotated.key.bytes, first.key.bytes);
    assert_eq!(rotated.to, to(&members));
    assert_eq!(rotated.use_after, Some(USE_KEY_DELAY));
}

#[test]
fn someone_leaving_rotates_the_key_however_young_it_is() {
    let mut outbound = Outbound::default();
    let bob = sticky("@bob:localhost", "BOB", "bob");
    let carol = sticky("@carol:localhost", "CAROL", "carol");
    let now = Instant::now();
    let first = rollout(&mut outbound, now, &[bob.clone(), carol]);

    let rotated = rollout(&mut outbound, now, std::slice::from_ref(&bob));

    assert_eq!(rotated.key.index, 1);
    assert_ne!(rotated.key.bytes, first.key.bytes);
    assert_eq!(rotated.to, to(&[bob]));
    assert_eq!(rotated.use_after, Some(USE_KEY_DELAY));
}

#[test]
fn the_last_one_leaving_rotates_the_key_too() {
    let mut outbound = Outbound::default();
    let now = Instant::now();
    rollout(
        &mut outbound,
        now,
        &[sticky("@bob:localhost", "BOB", "bob")],
    );

    let rotated = rollout(&mut outbound, now, &[]);

    assert_eq!(rotated.key.index, 1);
    assert!(rotated.to.is_empty());
}

#[test]
fn a_device_that_joined_again_gets_the_key_again() {
    let mut outbound = Outbound::default();
    let now = Instant::now();
    let mut dan = member(
        "@dan:localhost",
        Some("DAN"),
        "@dan:localhost:DAN",
        MembershipKind::State,
    );
    let first = rollout(&mut outbound, now, std::slice::from_ref(&dan));

    dan.joined_at = MilliSecondsSinceUnixEpoch(2000u32.into());
    let again = rollout(&mut outbound, now, std::slice::from_ref(&dan));

    assert_eq!(again.key, first.key);
    assert_eq!(again.to, to(&[dan]));
}

#[test]
fn whoever_a_key_was_handed_to_counts_as_knowing_it_however_sending_went() {
    let mut outbound = Outbound::default();
    let bob = sticky("@bob:localhost", "BOB", "bob");
    let carol = sticky("@carol:localhost", "CAROL", "carol");
    let dan = sticky("@dan:localhost", "DAN", "dan");
    let now = Instant::now();
    rollout(&mut outbound, now, std::slice::from_ref(&bob));
    // Dan gets the young key, and nothing is known of whether it reached him.
    rollout(&mut outbound, now, &[bob.clone(), dan]);

    let after_dan_left = rollout(&mut outbound, now, &[bob, carol]);

    assert_eq!(after_dan_left.key.index, 1);
    assert_eq!(after_dan_left.use_after, Some(USE_KEY_DELAY));
}

#[test]
fn the_index_goes_round_from_255_to_0() {
    let mut outbound = Outbound::default();
    let bob = sticky("@bob:localhost", "BOB", "bob");
    let now = Instant::now();
    let mut keys = vec![rollout(&mut outbound, now, &[]).key];
    for _ in 0..256 {
        // Bob comes and goes, each time for a new key.
        let members = match keys.len() % 2 {
            1 => vec![bob.clone()],
            _ => Vec::new(),
        };
        let at = now + ROTATION_GRACE * u32::try_from(keys.len()).unwrap_or(u32::MAX);
        keys.push(rollout(&mut outbound, at, &members).key);
    }

    let indices: Vec<u8> = keys.iter().map(|key| key.index).collect();
    assert_eq!(indices[255], 255);
    assert_eq!(indices[256], 0);
    assert_ne!(keys[256].bytes, keys[0].bytes);
    assert!(
        indices
            .iter()
            .enumerate()
            .all(|(n, index)| usize::from(*index) == n % 256)
    );
}

// Keys of the others

#[test]
fn a_key_from_a_members_device_is_that_members() {
    let mut inbound = Inbound::default();
    let members = [sticky("@bob:localhost", "BOB", "bob")];

    let told = inbound.receive(
        received("@bob:localhost", "BOB", "bob", key(3, 1)),
        &members,
    );

    assert_eq!(identities(&told), [("@bob:localhost|bob", 3)]);
    assert_eq!(told[0].key, key(3, 1));
}

#[test]
fn a_key_message_that_names_no_member_is_not_read() {
    for event_type in MEDIA_KEY_EVENT_TYPES {
        let content = json!({
            "room_id": "!call:localhost",
            "media_key": { "index": 0, "key": "AAEC" },
            "keys": { "index": 0, "key": "AAEC" },
            "member": { "claimed_device_id": "BOB" },
        });
        assert_eq!(
            KeyMessage::parse(event_type, &content),
            None,
            "{event_type}"
        );
    }
}

#[test]
fn a_key_for_an_earlier_membership_of_a_device_never_counts_for_its_current_one() {
    let mut inbound = Inbound::default();
    let current = [sticky("@bob:localhost", "BOB", "second")];
    let told = inbound.receive(
        received("@bob:localhost", "BOB", "second", key(0, 2)),
        &current,
    );

    let stale = inbound.receive(
        received("@bob:localhost", "BOB", "first", key(0, 1)),
        &current,
    );

    assert_eq!(identities(&told), [("@bob:localhost|second", 0)]);
    assert!(stale.is_empty());
    assert!(inbound.members_changed(&current).is_empty());
    assert_eq!(
        inbound.known().map(|known| known.key).collect::<Vec<_>>(),
        [key(0, 2)]
    );
}

#[test]
fn every_identity_of_the_member_gets_the_key() {
    let mut inbound = Inbound::default();
    let mut bob = sticky("@bob:localhost", "BOB", "bob");
    bob.livekit_identities = vec!["hashed".to_owned(), "@bob:localhost:BOB".to_owned()];

    let told = inbound.receive(received("@bob:localhost", "BOB", "bob", key(0, 1)), &[bob]);

    assert_eq!(
        identities(&told),
        [("hashed", 0), ("@bob:localhost:BOB", 0)]
    );
}

#[test]
fn the_same_key_twice_is_told_once_and_a_new_one_under_the_index_again() {
    let mut inbound = Inbound::default();
    let members = [sticky("@bob:localhost", "BOB", "bob")];
    inbound.receive(
        received("@bob:localhost", "BOB", "bob", key(3, 1)),
        &members,
    );

    let again = inbound.receive(
        received("@bob:localhost", "BOB", "bob", key(3, 1)),
        &members,
    );
    let replaced = inbound.receive(
        received("@bob:localhost", "BOB", "bob", key(3, 2)),
        &members,
    );

    assert!(again.is_empty());
    assert_eq!(identities(&replaced), [("@bob:localhost|bob", 3)]);
    assert_eq!(
        inbound.known().map(|known| known.key).collect::<Vec<_>>(),
        [key(3, 2)]
    );
}

#[test]
fn a_key_from_someone_else_than_the_member_never_counts_for_it() {
    let mut inbound = Inbound::default();
    let members = [sticky("@bob:localhost", "BOB", "bob")];

    let forged = inbound.receive(
        received("@mallory:localhost", "BOB", "bob", key(0, 9)),
        &members,
    );
    let later = inbound.members_changed(&members);

    assert!(forged.is_empty());
    assert!(later.is_empty());
    assert_eq!(inbound.known().count(), 0);
}

#[test]
fn a_key_from_another_device_of_the_member_never_counts_for_it() {
    let mut inbound = Inbound::default();
    let members = [sticky("@bob:localhost", "BOB", "bob")];

    let told = inbound.receive(
        received("@bob:localhost", "PHONE", "bob", key(0, 9)),
        &members,
    );

    assert!(told.is_empty());
    assert!(inbound.members_changed(&members).is_empty());
}

#[test]
fn a_key_that_comes_before_its_membership_waits_for_it() {
    let mut inbound = Inbound::default();
    let early = inbound.receive(received("@bob:localhost", "BOB", "bob", key(0, 1)), &[]);
    inbound.receive(received("@bob:localhost", "BOB", "bob", key(1, 2)), &[]);

    let elsewhere = inbound.members_changed(&[sticky("@carol:localhost", "CAROL", "carol")]);
    let joined = inbound.members_changed(&[sticky("@bob:localhost", "BOB", "bob")]);
    let after = inbound.members_changed(&[sticky("@bob:localhost", "BOB", "bob")]);

    assert!(early.is_empty());
    assert!(elsewhere.is_empty());
    assert_eq!(
        identities(&joined),
        [("@bob:localhost|bob", 0), ("@bob:localhost|bob", 1)]
    );
    assert!(after.is_empty());
}

#[test]
fn whether_a_key_came_from_an_unverified_device_stays_with_it() {
    let mut inbound = Inbound::default();
    let bob = sticky("@bob:localhost", "BOB", "bob");
    let unverified = |received: ReceivedKey| ReceivedKey {
        unverified: true,
        ..received
    };
    let flags = |keys: &[ParticipantKey]| -> Vec<(u8, bool)> {
        keys.iter()
            .map(|key| (key.key.index, key.unverified))
            .collect()
    };

    let waited = inbound.receive(
        unverified(received("@bob:localhost", "BOB", "bob", key(0, 1))),
        &[],
    );
    let joined = inbound.members_changed(std::slice::from_ref(&bob));
    let direct = inbound.receive(
        unverified(received("@bob:localhost", "BOB", "bob", key(1, 2))),
        std::slice::from_ref(&bob),
    );
    let verified = inbound.receive(
        received("@bob:localhost", "BOB", "bob", key(2, 3)),
        std::slice::from_ref(&bob),
    );

    assert!(waited.is_empty());
    assert_eq!(flags(&joined), [(0, true)]);
    assert_eq!(flags(&direct), [(1, true)]);
    assert_eq!(flags(&verified), [(2, false)]);
    let known: Vec<ParticipantKey> = inbound.known().collect();
    assert_eq!(flags(&known), [(0, true), (1, true), (2, false)]);
}

#[test]
fn a_key_for_a_newer_membership_of_a_device_waits_for_it() {
    let mut inbound = Inbound::default();
    let old = [sticky("@bob:localhost", "BOB", "old")];

    let early = inbound.receive(received("@bob:localhost", "BOB", "new", key(0, 1)), &old);
    let joined = inbound.members_changed(&[sticky("@bob:localhost", "BOB", "new")]);

    assert!(early.is_empty());
    assert_eq!(identities(&joined), [("@bob:localhost|new", 0)]);
}

#[test]
fn only_the_keys_of_the_last_member_a_device_named_wait() {
    let mut inbound = Inbound::default();
    inbound.receive(received("@bob:localhost", "BOB", "first", key(0, 1)), &[]);
    inbound.receive(received("@bob:localhost", "BOB", "second", key(0, 2)), &[]);

    let first = inbound.members_changed(&[sticky("@bob:localhost", "BOB", "first")]);
    let second = inbound.members_changed(&[sticky("@bob:localhost", "BOB", "second")]);

    assert!(first.is_empty());
    assert_eq!(identities(&second), [("@bob:localhost|second", 0)]);
}

// Which device a membership is held to

fn megolm(sender: &str, device: Option<&str>) -> MembershipSeal {
    MembershipSeal::Megolm {
        sender: must(OwnedUserId::try_from(sender)),
        device: device.map(str::to_owned),
    }
}

#[test]
fn an_encrypted_membership_counts_for_the_device_that_sent_it() {
    let bob = sticky("@bob:localhost", "BOB", "bob");
    let unnamed = member("@bob:localhost", None, "bob", MembershipKind::Sticky);

    let held = sealed_member(bob.clone(), megolm("@bob:localhost", Some("BOB")));
    let named_by_session = sealed_member(unnamed, megolm("@bob:localhost", Some("BOB")));

    assert_eq!(held, Some(bob.clone()));
    assert_eq!(named_by_session, Some(bob));
}

#[test]
fn an_encrypted_membership_naming_another_device_than_its_sender_counts_for_none() {
    let claims_phone = sticky("@bob:localhost", "PHONE", "bob");

    assert_eq!(
        sealed_member(claims_phone.clone(), megolm("@bob:localhost", Some("BOB"))),
        None
    );
    assert_eq!(
        sealed_member(claims_phone.clone(), megolm("@bob:localhost", None)),
        None
    );
    assert_eq!(
        sealed_member(claims_phone, megolm("@mallory:localhost", Some("PHONE"))),
        None
    );
}

#[test]
fn a_membership_in_the_clear_is_left_to_the_device_checks() {
    let dan = member(
        "@dan:localhost",
        Some("DAN"),
        "@dan:localhost:DAN",
        MembershipKind::State,
    );

    assert_eq!(sealed_member(dan.clone(), MembershipSeal::Plain), Some(dan));
}

#[test]
fn a_sticky_membership_in_the_clear_counts_for_nothing_in_an_encrypted_room() {
    let state = member(
        "@dan:localhost",
        Some("DAN"),
        "@dan:localhost:DAN",
        MembershipKind::State,
    );
    let sticky = sticky("@dan:localhost", "DAN", "dan");
    let seal = MembershipSeal::in_the_clear;

    assert_eq!(seal(&state, true), MembershipSeal::Plain);
    assert_eq!(seal(&state, false), MembershipSeal::Plain);
    assert_eq!(seal(&sticky, false), MembershipSeal::Plain);
    assert_eq!(seal(&sticky, true), MembershipSeal::Unsealed);
    assert_eq!(sealed_member(sticky, MembershipSeal::Unsealed), None);
}

// Delivery

fn parcel(member_id: &str, key: MediaKey) -> Parcel {
    Parcel {
        member_id: member_id.to_owned(),
        key,
    }
}

fn shipments(deliveries: &mut Deliveries) -> Vec<(u8, &'static str, Vec<String>)> {
    let mut sent = Vec::new();
    while let Some(shipment) = deliveries.next() {
        deliveries.done(&shipment);
        let to = shipment
            .to
            .iter()
            .map(|recipient| recipient.device_id.clone())
            .collect();
        sent.push((shipment.parcel.key.index, shipment.event_type, to));
    }
    sent
}

#[test]
fn each_key_goes_out_as_each_kind_of_message_to_all_it_is_owed_to() {
    let mut deliveries = Deliveries::default();
    let bob = sticky("@bob:localhost", "BOB", "bob");
    let carol = sticky("@carol:localhost", "CAROL", "carol");
    deliveries.add(&parcel("own", key(0, 1)), &to(&[bob.clone(), carol]));
    deliveries.add(&parcel("own", key(1, 2)), &to(&[bob]));

    assert_eq!(
        shipments(&mut deliveries),
        [
            (
                0,
                RTC_ENCRYPTION_KEY,
                vec!["BOB".to_owned(), "CAROL".to_owned()]
            ),
            (
                0,
                ELEMENT_ENCRYPTION_KEYS,
                vec!["BOB".to_owned(), "CAROL".to_owned()]
            ),
            (1, RTC_ENCRYPTION_KEY, vec!["BOB".to_owned()]),
            (1, ELEMENT_ENCRYPTION_KEYS, vec!["BOB".to_owned()]),
        ]
    );
}

#[test]
fn what_is_owed_to_those_who_left_or_of_an_earlier_key_under_the_index_is_dropped() {
    let mut deliveries = Deliveries::default();
    let bob = sticky("@bob:localhost", "BOB", "bob");
    let carol = sticky("@carol:localhost", "CAROL", "carol");
    deliveries.add(&parcel("own", key(0, 1)), &to(&[bob.clone(), carol]));
    deliveries.retain_recipients(&to(std::slice::from_ref(&bob)));
    deliveries.add(&parcel("own", key(0, 2)), &to(&[bob]));

    let sent = shipments(&mut deliveries);

    assert_eq!(
        sent,
        [
            (0, RTC_ENCRYPTION_KEY, vec!["BOB".to_owned()]),
            (0, ELEMENT_ENCRYPTION_KEYS, vec!["BOB".to_owned()]),
        ]
    );
}

#[test]
fn a_message_not_done_goes_again() {
    let mut deliveries = Deliveries::default();
    deliveries.add(
        &parcel("own", key(0, 1)),
        &to(&[sticky("@bob:localhost", "BOB", "bob")]),
    );

    let first = deliveries.next();
    let again = deliveries.next();

    assert!(first.is_some());
    assert_eq!(first, again);
    deliveries.clear();
    assert_eq!(deliveries.next(), None);
}
