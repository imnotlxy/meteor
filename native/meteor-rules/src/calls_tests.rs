use super::*;

fn ts(ms: u64) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(ms))
}

#[test]
fn the_lifetime_counts_from_the_senders_clock_up_to_the_slack_ahead() {
    assert_eq!(expires_at(1_000, ts(1_000), 90_000), ts(91_000));
    assert_eq!(expires_at(41_000, ts(21_000), 90_000), ts(131_000));
}

#[test]
fn the_lifetime_counts_from_the_servers_clock_when_the_sender_is_ahead_beyond_the_slack() {
    assert_eq!(expires_at(41_002, ts(21_001), 90_000), ts(111_001));
    assert_eq!(expires_at(u64::MAX, ts(21_001), 90_000), ts(111_001));
}

#[test]
fn a_sender_clock_behind_the_server_only_shortens_the_lifetime() {
    assert_eq!(expires_at(1_000, ts(21_001), 90_000), ts(91_000));
    assert_eq!(expires_at(0, ts(1_000_000), 90_000), ts(90_000));
}

#[test]
fn no_notification_rings_longer_than_two_minutes() {
    assert_eq!(expires_at(1_000, ts(1_000), 3_600_000), ts(121_000));
    assert_eq!(expires_at(1_000, ts(1_000), 120_000), ts(121_000));
}
