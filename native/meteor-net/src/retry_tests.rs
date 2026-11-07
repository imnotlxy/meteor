//! When a failed request goes out again.

use super::{EarlyEnd, Retry, RetryState};
use crate::error::{NetError, RefreshError, Throttled};
use http::StatusCode;
use ruma::api::error::{
    Error as ApiError, ErrorBody, ErrorKind, LimitExceededErrorData, RetryAfter, StandardErrorBody,
};
use std::time::{Duration, SystemTime};

fn api_error(status: StatusCode, kind: ErrorKind) -> NetError {
    NetError::Api(ApiError::new(
        status,
        ErrorBody::Standard(StandardErrorBody::new(kind, "message".to_owned())),
    ))
}

fn server_error() -> NetError {
    api_error(StatusCode::BAD_GATEWAY, ErrorKind::Unknown)
}

fn rate_limit(retry_after: Option<RetryAfter>) -> NetError {
    let mut data = LimitExceededErrorData::new();
    data.retry_after = retry_after;
    api_error(
        StatusCode::TOO_MANY_REQUESTS,
        ErrorKind::LimitExceeded(data),
    )
}

async fn dropped_connection() -> NetError {
    let Err(error) = reqwest::Client::new()
        .get("http://127.0.0.1:1/")
        .send()
        .await
    else {
        panic!("nothing should listen on port 1");
    };
    error.into()
}

#[test]
fn server_errors_back_off_doubling_up_to_a_minute() {
    let mut retries = RetryState::new(Retry::UntilCancelled);
    let delays: Vec<_> = (0..9)
        .map(|_| retries.delay_after(&server_error()))
        .collect();
    let seconds = [0.5, 1.0, 2.0, 4.0, 8.0, 16.0, 32.0, 60.0, 60.0];
    assert_eq!(delays, seconds.map(|s| Some(Duration::from_secs_f64(s))));
}

/// Nothing about a server that stays down says that it won't come back, so
/// nothing but the owner of the request ends the waiting.
#[test]
fn no_number_of_failures_or_sum_of_waiting_ends_a_request() {
    let mut retries = RetryState::new(Retry::UntilCancelled);
    for _ in 0..10_000 {
        assert_eq!(
            retries
                .delay_after(&server_error())
                .map(|delay| delay <= Duration::from_secs(60)),
            Some(true)
        );
    }
}

#[test]
fn a_rate_limit_is_waited_out_for_as_long_as_it_asks() {
    let mut retries = RetryState::new(Retry::UntilCancelled);
    let asked = Duration::from_secs(7);
    assert_eq!(
        retries.delay_after(&rate_limit(Some(RetryAfter::Delay(asked)))),
        Some(asked)
    );
    assert_eq!(
        retries.delay_after(&rate_limit(None)),
        Some(Duration::from_secs(1))
    );
}

#[test]
fn a_rate_limit_naming_a_time_is_waited_out_until_then() {
    let mut retries = RetryState::new(Retry::UntilCancelled);
    let at = SystemTime::now() + Duration::from_secs(100);
    let delay = retries.delay_after(&rate_limit(Some(RetryAfter::DateTime(at))));
    assert!(
        delay.is_some_and(
            |delay| delay > Duration::from_secs(90) && delay <= Duration::from_secs(100)
        ),
        "{delay:?}"
    );
}

#[test]
fn a_rate_limit_is_waited_out_however_long_it_asks_for() {
    let mut retries = RetryState::new(Retry::UntilCancelled);
    let asked = Duration::from_secs(24 * 60 * 60);
    assert_eq!(
        retries.delay_after(&rate_limit(Some(RetryAfter::Delay(asked)))),
        Some(asked)
    );
}

#[test]
fn a_failed_refresh_is_waited_out_like_the_failure_behind_it() {
    let failed = |failure| NetError::Refresh(RefreshError::Failed(Box::new(failure)));
    let asked = Duration::from_secs(7);
    let mut retries = RetryState::new(Retry::UntilCancelled);

    assert_eq!(
        retries.delay_after(&failed(rate_limit(Some(RetryAfter::Delay(asked))))),
        Some(asked)
    );
    assert_eq!(retries.delay_after(&failed(NetError::NotSignedIn)), None);
}

#[test]
fn what_a_second_try_cannot_change_is_not_tried_again() {
    for error in [
        api_error(StatusCode::FORBIDDEN, ErrorKind::Forbidden),
        api_error(StatusCode::NOT_FOUND, ErrorKind::Unrecognized),
        api_error(StatusCode::INTERNAL_SERVER_ERROR, ErrorKind::Unrecognized),
        api_error(
            StatusCode::from_u16(520).unwrap_or(StatusCode::IM_A_TEAPOT),
            ErrorKind::Unknown,
        ),
        NetError::NotSignedIn,
    ] {
        let mut retries = RetryState::new(Retry::UntilCancelled);
        assert_eq!(retries.delay_after(&error), None, "{error}");
    }
}

#[tokio::test]
async fn a_dropped_connection_goes_to_the_caller() {
    let error = dropped_connection().await;

    assert_eq!(
        RetryState::new(Retry::UntilCancelled).delay_after(&error),
        None
    );
}

#[test]
fn one_attempt_is_all_a_request_gets_by_default() {
    let mut retries = RetryState::new(Retry::default());
    assert_eq!(retries.delay_after(&server_error()), None);
    assert_eq!(retries.delay_after(&rate_limit(None)), None);
}

fn throttled(status: StatusCode, retry_after: Option<RetryAfter>) -> NetError {
    NetError::Throttled(Throttled {
        status,
        retry_after,
        matrix: None,
    })
}

#[test]
fn only_a_rate_limit_waits_when_a_repeat_could_do_harm() {
    let mut retries = RetryState::new(Retry::RateLimits);
    let asked = Duration::from_secs(7);
    let waited = Some(RetryAfter::Delay(asked));

    assert_eq!(retries.delay_after(&rate_limit(waited)), Some(asked));
    assert_eq!(
        retries.delay_after(&throttled(StatusCode::TOO_MANY_REQUESTS, waited)),
        Some(asked)
    );
    assert_eq!(retries.delay_after(&server_error()), None);
    assert_eq!(
        retries.delay_after(&throttled(StatusCode::SERVICE_UNAVAILABLE, waited)),
        None
    );
}

#[test]
fn a_rate_limit_that_names_no_time_backs_off_without_end() {
    let mut retries = RetryState::new(Retry::RateLimits);
    for _ in 0..1000 {
        assert!(retries.delay_after(&rate_limit(None)).is_some());
    }
}

#[test]
fn a_rate_limit_behind_a_failed_refresh_counts_as_one() {
    let mut retries = RetryState::new(Retry::RateLimits);
    let refresh = |failure| NetError::Refresh(RefreshError::Failed(Box::new(failure)));
    assert!(retries.delay_after(&refresh(rate_limit(None))).is_some());
    assert_eq!(retries.delay_after(&refresh(server_error())), None);
}

#[tokio::test]
async fn a_wanted_query_goes_on_through_everything_that_passes() {
    let connection = dropped_connection().await;
    let mut retries = RetryState::new(Retry::WhileWanted);
    let refresh = |failure| NetError::Refresh(RefreshError::Failed(Box::new(failure)));
    for _ in 0..1000 {
        assert!(retries.delay_after(&server_error()).is_some());
        assert!(retries.delay_after(&rate_limit(None)).is_some());
        assert!(retries.delay_after(&connection).is_some());
        assert!(retries.delay_after(&refresh(connection.clone())).is_some());
    }
}

#[test]
fn a_wanted_query_takes_the_time_the_server_asks_for() {
    let mut retries = RetryState::new(Retry::WhileWanted);
    let asked = Duration::from_secs(7);

    assert_eq!(
        retries.delay_after(&rate_limit(Some(RetryAfter::Delay(asked)))),
        Some(asked)
    );
}

#[test]
fn a_wanted_query_stops_at_what_won_t_pass() {
    let mut retries = RetryState::new(Retry::WhileWanted);

    assert_eq!(
        retries.delay_after(&api_error(StatusCode::FORBIDDEN, ErrorKind::Forbidden)),
        None
    );
    assert_eq!(retries.delay_after(&NetError::NotSignedIn), None);
}

#[tokio::test]
async fn a_query_that_may_end_is_told_of_a_lost_connection() {
    let connection = dropped_connection().await;
    let mut retries = RetryState::new(Retry::UntilCancelled);

    assert_eq!(retries.delay_after(&connection), None);
}

#[test]
fn nothing_shortens_what_the_server_asked_for() {
    let mut retries = RetryState::new(Retry::WhileWanted);
    let asked = rate_limit(Some(RetryAfter::Delay(Duration::from_secs(7))));

    let ends_early = retries.wait_after(&asked).map(|wait| wait.ends_early);

    assert_eq!(ends_early, Some(EarlyEnd::Nothing));
}

#[test]
fn nothing_shortens_a_rate_limit_that_named_no_time() {
    let mut retries = RetryState::new(Retry::WhileWanted);

    let ends_early = retries
        .wait_after(&rate_limit(None))
        .map(|wait| wait.ends_early);

    assert_eq!(ends_early, Some(EarlyEnd::Nothing));
}

#[test]
fn an_answer_for_others_stops_waking_a_request_the_server_keeps_failing() {
    let mut retries = RetryState::new(Retry::WhileWanted);
    let ends_early = |retries: &mut RetryState| {
        retries
            .wait_after(&server_error())
            .map(|wait| wait.ends_early)
    };

    assert_eq!(
        ends_early(&mut retries),
        Some(EarlyEnd::WhenAskedOrRecovered)
    );
    retries.woken_by_recovery();
    assert_eq!(ends_early(&mut retries), Some(EarlyEnd::WhenAsked));
    assert_eq!(ends_early(&mut retries), Some(EarlyEnd::WhenAsked));
}

#[tokio::test]
async fn a_connection_lost_again_after_a_recovery_can_recover_again() {
    let connection = dropped_connection().await;
    let mut retries = RetryState::new(Retry::WhileWanted);

    retries.wait_after(&connection);
    retries.woken_by_recovery();
    let ends_early = retries.wait_after(&connection).map(|wait| wait.ends_early);

    assert_eq!(ends_early, Some(EarlyEnd::WhenAskedOrRecovered));
}
