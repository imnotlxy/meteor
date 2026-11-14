//! How the requests held back by a rate limit go out once it ends, against a
//! server that limits like Synapse does: a burst, then one request per period.

use super::limits::{LimitScope, RoomGates, plain_net_error};
use http::StatusCode;
use meteor_net::{NetError, Throttled};
use ruma::api::error::RetryAfter;
use std::{
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};
use tokio::{task::JoinSet, time::Instant};

const ROUND_TRIP: Duration = Duration::from_millis(40);
const PERIOD: Duration = Duration::from_secs(5);
const BURST: u32 = 10;

#[derive(Default)]
struct Stats {
    in_flight: usize,
    most_in_flight: usize,
    most_in_flight_once_limited: usize,
    refused: usize,
    refused_once_limited: usize,
    went_through: Vec<usize>,
    went_through_once_limited: usize,
}

/// Lets `BURST` requests through at once and one more per `PERIOD`, and says
/// how long until the next one fits, as a generic cell rate algorithm does.
struct Server {
    stats: Mutex<Stats>,
    next_free: Mutex<Option<Instant>>,
    first_refusal: Mutex<Option<Instant>>,
}

impl Server {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            stats: Mutex::default(),
            next_free: Mutex::default(),
            first_refusal: Mutex::default(),
        })
    }

    fn stats(&self) -> std::sync::MutexGuard<'_, Stats> {
        self.stats.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn admits(&self, now: Instant) -> Result<(), Duration> {
        let mut next_free = self
            .next_free
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let theoretical = next_free.map_or(now, |at| at.max(now)) + PERIOD;
        let allowed_at = theoretical - PERIOD * BURST;
        if allowed_at > now {
            return Err(allowed_at - now);
        }
        *next_free = Some(theoretical);
        Ok(())
    }

    fn was_limited_before(&self, now: Instant) -> bool {
        let first = self
            .first_refusal
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        first.is_some_and(|at| at < now)
    }

    async fn answer(&self, request: usize) -> Result<(), NetError> {
        let sent = Instant::now();
        let limited = self.was_limited_before(sent);
        {
            let mut stats = self.stats();
            stats.in_flight += 1;
            stats.most_in_flight = stats.most_in_flight.max(stats.in_flight);
            if limited {
                stats.most_in_flight_once_limited =
                    stats.most_in_flight_once_limited.max(stats.in_flight);
            }
        }
        let admitted = self.admits(sent);
        tokio::time::sleep(ROUND_TRIP).await;
        let mut stats = self.stats();
        stats.in_flight -= 1;
        match admitted {
            Ok(()) => {
                stats.went_through.push(request);
                stats.went_through_once_limited += usize::from(limited);
                Ok(())
            }
            Err(wait) => {
                stats.refused += 1;
                stats.refused_once_limited += usize::from(limited);
                let mut first = self
                    .first_refusal
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner);
                first.get_or_insert(sent);
                Err(limited_for(wait))
            }
        }
    }
}

fn limited_for(wait: Duration) -> NetError {
    NetError::Throttled(Throttled {
        status: StatusCode::TOO_MANY_REQUESTS,
        retry_after: Some(RetryAfter::Delay(wait)),
        matrix: None,
    })
}

fn sent(
    tasks: &mut JoinSet<Result<(), NetError>>,
    gates: &Arc<RoomGates>,
    server: &Arc<Server>,
    scope: LimitScope,
    request: usize,
) {
    let (gates, server) = (gates.clone(), server.clone());
    tasks.spawn(async move {
        gates
            .past_limits(scope, plain_net_error, || server.answer(request))
            .await
    });
}

async fn all_answered(mut tasks: JoinSet<Result<(), NetError>>) {
    while let Some(answered) = tasks.join_next().await {
        match answered {
            Ok(Ok(())) => {}
            other => panic!("{other:?}"),
        }
    }
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn a_backlog_waits_out_a_limit_one_request_at_a_time() {
    const BACKLOG: usize = 24;
    let gates = Arc::new(RoomGates::default());
    let server = Server::new();
    let started = Instant::now();
    let mut tasks = JoinSet::new();
    for request in 0..BACKLOG {
        sent(&mut tasks, &gates, &server, LimitScope::Events, request);
    }
    all_answered(tasks).await;

    let stats = server.stats();
    let mut went_through = stats.went_through.clone();
    went_through.sort_unstable();
    assert_eq!(went_through, (0..BACKLOG).collect::<Vec<_>>());
    assert_eq!(stats.most_in_flight, BACKLOG);
    assert_eq!(
        stats.refused - stats.refused_once_limited,
        BACKLOG - BURST as usize
    );
    assert_eq!(stats.most_in_flight_once_limited, 1);
    // Nothing but a try tells when the next one fits, and only the one after
    // each that got through finds out that none does yet.
    assert!(
        stats.refused_once_limited <= stats.went_through_once_limited,
        "{} refused for {} through",
        stats.refused_once_limited,
        stats.went_through_once_limited
    );
    let fastest = PERIOD * (BACKLOG as u32 - BURST);
    let slack = ROUND_TRIP * 2 * BACKLOG as u32;
    assert!(
        started.elapsed() <= fastest + slack,
        "{:?}",
        started.elapsed()
    );
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn requests_go_together_again_once_the_backlog_is_through() {
    let gates = Arc::new(RoomGates::default());
    let server = Server::new();
    let mut tasks = JoinSet::new();
    for request in 0..BURST as usize + 2 {
        sent(&mut tasks, &gates, &server, LimitScope::Events, request);
    }
    all_answered(tasks).await;
    tokio::time::sleep(PERIOD * BURST).await;

    let (most_in_flight, refused) = {
        let stats = server.stats();
        (stats.most_in_flight_once_limited, stats.refused)
    };
    assert_eq!(most_in_flight, 1);
    let mut tasks = JoinSet::new();
    for request in 0..3 {
        sent(
            &mut tasks,
            &gates,
            &server,
            LimitScope::Events,
            100 + request,
        );
    }
    all_answered(tasks).await;
    let stats = server.stats();
    assert_eq!(stats.most_in_flight_once_limited, 3);
    assert_eq!(stats.refused, refused);
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn a_backlog_under_one_limit_holds_no_other_scope_to_one_at_a_time() {
    let gates = Arc::new(RoomGates::default());
    let events = Server::new();
    let mut held_back = JoinSet::new();
    for request in 0..BURST as usize + 3 {
        sent(&mut held_back, &gates, &events, LimitScope::Events, request);
    }
    tokio::time::sleep(ROUND_TRIP * 2).await;
    assert!(gates.limits().closed_until(LimitScope::Events).is_some());

    let redactions = Server::new();
    let mut tasks = JoinSet::new();
    for request in 0..3 {
        sent(
            &mut tasks,
            &gates,
            &redactions,
            LimitScope::Redactions,
            request,
        );
    }
    all_answered(tasks).await;
    assert_eq!(redactions.stats().most_in_flight, 3);
    assert_eq!(redactions.stats().refused, 0);
    all_answered(held_back).await;
}

/// A request given up while it has the turn, or while it waits for it,
/// leaves the rest going.
#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn requests_given_up_while_held_back_hold_up_nothing() {
    let gates = Arc::new(RoomGates::default());
    let server = Server::new();
    let mut tasks = JoinSet::new();
    for request in 0..BURST as usize + 4 {
        sent(&mut tasks, &gates, &server, LimitScope::Events, request);
    }
    while server.stats().went_through_once_limited == 0 {
        tokio::time::sleep(ROUND_TRIP / 4).await;
    }
    tasks.abort_all();
    while tasks.join_next().await.is_some() {}

    let mut tasks = JoinSet::new();
    sent(&mut tasks, &gates, &server, LimitScope::Events, 100);
    all_answered(tasks).await;
    assert!(server.stats().went_through.contains(&100));
}

/// The turn, once had, is kept through a limit that closes again, so that
/// the request which ran into it doesn't take the turn right back, however
/// the end of the limit wakes the two.
#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn the_turn_stays_with_the_one_that_had_it_when_the_limit_closed_again() {
    for refused_waits_first in [true, false] {
        let order = turn_order(refused_waits_first).await;
        assert_eq!(order, ["waiting", "refused"], "{refused_waits_first}");
    }
}

async fn turn_order(refused_waits_first: bool) -> Vec<&'static str> {
    let gates = Arc::new(RoomGates::default());
    let order = Arc::new(Mutex::new(Vec::new()));
    let limits = gates.limits();
    limits.close_for(LimitScope::Events, PERIOD);
    tokio::time::sleep(PERIOD).await;
    let refused_turn = limits.until_open(LimitScope::Events).await;
    let mut tasks = JoinSet::new();
    let next_turn = |tasks: &mut JoinSet<()>, name: &'static str| {
        let (gates, order) = (gates.clone(), order.clone());
        tasks.spawn(async move {
            let _turn = gates.limits().until_open(LimitScope::Events).await;
            order
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .push(name);
        });
    };
    next_turn(&mut tasks, "waiting");
    tokio::task::yield_now().await;

    limits.close_for(LimitScope::Events, PERIOD);
    if refused_waits_first {
        next_turn(&mut tasks, "refused");
        drop(refused_turn);
    } else {
        drop(refused_turn);
        tokio::task::yield_now().await;
        next_turn(&mut tasks, "refused");
    }
    while let Some(finished) = tasks.join_next().await {
        assert!(finished.is_ok(), "{finished:?}");
    }
    let order = order.lock().unwrap_or_else(PoisonError::into_inner);
    order.clone()
}
