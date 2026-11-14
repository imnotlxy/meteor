//! When a verification has timed out. The machine only notices when it takes
//! in a sync, which can be most of a poll later, so each side looks by itself
//! and has the machine act on what it finds.

use matrix_sdk_crypto::{Sas, VerificationRequest};
use std::time::Duration;

/// The SDK says how long a request has left, but keeps the deadline of a
/// comparison to itself and only answers whether it passed, so that has to be
/// asked again and again. This decides how soon after its end a timeout shows,
/// not when it ends.
const COMPARISON_CHECK: Duration = Duration::from_secs(1);

fn next_check(comparing: bool, time_left: Duration) -> Duration {
    if comparing {
        COMPARISON_CHECK
    } else {
        time_left.max(COMPARISON_CHECK)
    }
}

/// Sleeps before it looks, so a machine that doesn't act on a timeout gets
/// looked at once per check and not in a tight loop.
async fn until_timed_out(timed_out: impl Fn() -> bool, next_check: impl Fn() -> Duration) {
    loop {
        tokio::time::sleep(next_check()).await;
        if timed_out() {
            return;
        }
    }
}

#[cfg(not(test))]
fn timed_out(request: &VerificationRequest, sas: Option<&Sas>) -> bool {
    request.timed_out() || sas.is_some_and(Sas::timed_out)
}

/// The SDK's clock can't be set and its shortest timeout takes longer than a
/// test may run, so a test can answer for it.
#[cfg(test)]
pub(super) mod stand_in {
    use super::{Sas, VerificationRequest};
    use crate::testing::scope;
    use std::sync::{Mutex, PoisonError};

    type TimedOut = Box<dyn Fn(&VerificationRequest, Option<&Sas>) -> bool + Send>;

    #[derive(Default)]
    struct StandIn(Mutex<Option<TimedOut>>);

    pub(in super::super) fn set(
        timed_out: impl Fn(&VerificationRequest, Option<&Sas>) -> bool + Send + 'static,
    ) {
        *scope::part::<StandIn>()
            .0
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Some(Box::new(timed_out));
    }

    pub(super) fn timed_out(request: &VerificationRequest, sas: Option<&Sas>) -> Option<bool> {
        let stand_in = scope::part::<StandIn>();
        let stand_in = stand_in.0.lock().unwrap_or_else(PoisonError::into_inner);
        stand_in.as_ref().map(|timed_out| timed_out(request, sas))
    }
}

#[cfg(test)]
fn timed_out(request: &VerificationRequest, sas: Option<&Sas>) -> bool {
    stand_in::timed_out(request, sas)
        .unwrap_or_else(|| request.timed_out() || sas.is_some_and(Sas::timed_out))
}

/// Returns once the machine has a timeout to act on. Dropping it is all it
/// takes to stop looking, which a flow does by ending.
pub(super) async fn of_flow(request: &VerificationRequest, sas: Option<&Sas>) {
    until_timed_out(
        || timed_out(request, sas),
        || next_check(sas.is_some(), request.time_remaining()),
    )
    .await;
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{cell::Cell, time::Duration};
    use tokio::time::{Instant, timeout};

    const MINUTE: Duration = Duration::from_secs(60);

    /// Times out `after` from now on the test's clock, and counts the looks.
    struct Machine {
        start: Instant,
        after: Duration,
        looks: Cell<u32>,
    }

    impl Machine {
        fn timing_out_after(after: Duration) -> Self {
            Self {
                start: Instant::now(),
                after,
                looks: Cell::new(0),
            }
        }

        fn timed_out(&self) -> bool {
            self.looks.set(self.looks.get() + 1);
            self.start.elapsed() >= self.after
        }

        fn time_left(&self) -> Duration {
            self.after.saturating_sub(self.start.elapsed())
        }
    }

    #[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
    async fn a_comparison_times_out_within_a_check_of_its_end() {
        let machine = Machine::timing_out_after(MINUTE);

        until_timed_out(|| machine.timed_out(), || next_check(true, 10 * MINUTE)).await;

        assert_eq!(machine.start.elapsed(), MINUTE);
    }

    #[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
    async fn a_request_is_looked_at_once_when_it_says_its_time_is_up() {
        let machine = Machine::timing_out_after(10 * MINUTE);

        until_timed_out(
            || machine.timed_out(),
            || next_check(false, machine.time_left()),
        )
        .await;

        assert_eq!(machine.start.elapsed(), 10 * MINUTE);
        assert_eq!(machine.looks.get(), 1);
    }

    #[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
    async fn a_timeout_the_machine_does_not_act_on_is_no_tight_loop() {
        let machine = Machine::timing_out_after(MINUTE);
        let looked_at_again = timeout(COMPARISON_CHECK / 2, async {
            until_timed_out(|| machine.timed_out(), || next_check(false, Duration::ZERO)).await;
        });

        assert!(looked_at_again.await.is_err());
        assert_eq!(machine.looks.get(), 0);
    }
}
