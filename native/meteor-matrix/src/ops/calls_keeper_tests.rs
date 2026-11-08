use super::*;

#[test]
fn the_leave_waits_as_recommended_unless_the_server_takes_less() {
    let unlimited = DelayedEventSupport::Supported { max_delay: None };
    let short = DelayedEventSupport::Supported {
        max_delay: Some(Duration::from_secs(5)),
    };
    let long = DelayedEventSupport::Supported {
        max_delay: Some(Duration::from_secs(3600)),
    };

    assert_eq!(leave_delay(unlimited), Some(LEAVE_DELAY));
    assert_eq!(leave_delay(short), Some(Duration::from_secs(5)));
    assert_eq!(leave_delay(long), Some(LEAVE_DELAY));
    assert_eq!(leave_delay(DelayedEventSupport::Unsupported), None);
}

#[test]
fn a_lost_membership_is_retried_as_often_as_the_leave_is_restarted() {
    let short = DelayedEventSupport::Supported {
        max_delay: Some(Duration::from_secs(4)),
    };

    assert_eq!(retry_interval(short), Duration::from_secs(2));
    assert_eq!(
        retry_interval(DelayedEventSupport::Unsupported),
        LEAVE_DELAY / 2
    );
}

#[test]
fn the_leave_handed_to_the_sfu_waits_an_hour_unless_the_server_takes_less() {
    let unlimited = DelayedEventSupport::Supported { max_delay: None };
    let short = DelayedEventSupport::Supported {
        max_delay: Some(Duration::from_secs(600)),
    };
    let long = DelayedEventSupport::Supported {
        max_delay: Some(Duration::from_secs(7 * 24 * 3600)),
    };

    assert_eq!(delegated_delay(unlimited), Some(Duration::from_secs(3600)));
    assert_eq!(delegated_delay(short), Some(Duration::from_secs(600)));
    assert_eq!(delegated_delay(long), Some(Duration::from_secs(3600)));
    assert_eq!(delegated_delay(DelayedEventSupport::Unsupported), None);
}
