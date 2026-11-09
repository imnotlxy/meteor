use super::*;
use ruma::{owned_event_id, room_id, uint};

fn ts(millis: u32) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(uint!(0) + ruma::UInt::from(millis))
}

fn references(until: u32) -> BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch> {
    BTreeMap::from([(owned_event_id!("$membership"), ts(until))])
}

fn unresolved() -> BTreeSet<OwnedEventId> {
    BTreeSet::from([owned_event_id!("$membership")])
}

#[test]
fn a_membership_found_gone_stays_known_while_a_later_notification_rang_for_it() {
    let lookups = MembershipLookups::default();
    let room = room_id!("!room:localhost");
    let asking = lookups.plan(room, &references(100), &unresolved(), ts(0));
    assert_eq!(asking.len(), 1);
    lookups.settle(&asking[0], Outcome::Gone);

    assert!(
        lookups
            .plan(room, &references(200), &BTreeSet::new(), ts(50))
            .is_empty()
    );

    assert_eq!(
        lookups.gone(ts(150)).into_keys().collect::<Vec<_>>(),
        [owned_event_id!("$membership")]
    );
    assert!(
        lookups
            .plan(room, &references(200), &unresolved(), ts(150))
            .is_empty()
    );
    assert!(lookups.gone(ts(200)).is_empty());
}

#[test]
fn a_lookup_no_notification_needs_is_called_off_and_its_answer_ignored() {
    let lookups = MembershipLookups::default();
    let room = room_id!("!room:localhost");
    let first = lookups.plan(room, &references(100), &unresolved(), ts(0));

    assert!(
        lookups
            .plan(room, &BTreeMap::new(), &BTreeSet::new(), ts(10))
            .is_empty()
    );
    let again = lookups.plan(room, &references(100), &unresolved(), ts(20));
    lookups.settle(&first[0], Outcome::Gone);

    assert!(first[0].cancel.is_cancelled());
    assert_eq!(again.len(), 1);
    assert!(!again[0].cancel.is_cancelled());
    assert!(lookups.gone(ts(30)).is_empty());
    lookups.settle(&again[0], Outcome::Gone);
    assert_eq!(lookups.gone(ts(30)).len(), 1);
}

#[test]
fn a_lookup_is_called_off_once_every_notification_rang_for_it_expired() {
    let lookups = MembershipLookups::default();
    let room = room_id!("!room:localhost");
    let asking = lookups.plan(room, &references(100), &unresolved(), ts(0));

    lookups.gone(ts(100));

    assert!(asking[0].cancel.is_cancelled());
}
