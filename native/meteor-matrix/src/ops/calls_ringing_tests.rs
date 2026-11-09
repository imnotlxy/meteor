use super::*;
use ruma::{owned_event_id, owned_user_id};

fn ts(ms: u64) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(ms))
}

fn notification(expires_at: u64) -> NotificationEvent {
    NotificationEvent {
        event_id: owned_event_id!("$ring"),
        sender: owned_user_id!("@bob:localhost"),
        origin_server_ts: ts(1_000),
        key: None,
        invite: Some(crate::rtc::Invite {
            kind: None,
            intent: None,
            mentions: crate::rtc::Mentions::default(),
            expires_at: ts(expires_at),
        }),
        membership: None,
    }
}

#[test]
fn a_notification_counts_as_seen_when_first_seen_until_it_expires() {
    let ringing = RingingCalls::default();
    let ring = [notification(500_000)];
    let first = BTreeMap::from([(owned_event_id!("$ring"), ts(1_000))]);

    assert_eq!(ringing.seen(&ring, ts(1_000)), first);
    assert_eq!(ringing.seen(&ring, ts(200_000)), first);
    assert!(ringing.seen(&ring, ts(500_000)).is_empty());
}
