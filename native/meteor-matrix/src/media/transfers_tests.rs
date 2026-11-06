use super::{Outcome, PROGRESS_INTERVAL, Step, Throttle, TransferError, TransferMachine};
use meteor_dto::{TransferFailure, TransferPhase};
use tokio::time::{Duration, Instant};

fn progress(phase: TransferPhase, transferred: u64) -> Step {
    Step::Progress {
        phase,
        transferred,
        total: Some(100),
    }
}

fn failure() -> Step {
    Step::Fail {
        error: TransferError::new(TransferFailure::Network, "offline"),
        retries_automatically: false,
    }
}

#[test]
fn a_cancel_after_completion_is_ignored() {
    let mut machine = TransferMachine::new(TransferPhase::Preparing, Some(100));
    assert_eq!(machine.apply(None, Step::Complete), Outcome::Changed);
    assert_eq!(machine.apply(None, Step::Cancel), Outcome::Ignored);
    assert_eq!(machine.phase(), TransferPhase::Completed);
}

#[test]
fn a_completion_after_cancelling_is_ignored() {
    let mut machine = TransferMachine::new(TransferPhase::Preparing, Some(100));
    machine.apply(None, progress(TransferPhase::Downloading, 40));
    assert_eq!(machine.apply(None, Step::Cancel), Outcome::Changed);
    assert_eq!(machine.apply(None, Step::Complete), Outcome::Ignored);
    assert_eq!(
        machine.apply(None, progress(TransferPhase::Saving, 100)),
        Outcome::Ignored
    );
    assert_eq!(machine.phase(), TransferPhase::Cancelled);
}

#[test]
fn progress_within_a_phase_is_not_a_phase_change() {
    let mut machine = TransferMachine::new(TransferPhase::Preparing, None);
    assert_eq!(
        machine.apply(None, progress(TransferPhase::Uploading, 10)),
        Outcome::Changed
    );
    assert_eq!(
        machine.apply(None, progress(TransferPhase::Uploading, 20)),
        Outcome::Progressed
    );
    assert_eq!(
        machine.apply(None, progress(TransferPhase::Uploading, 20)),
        Outcome::Ignored
    );
}

#[test]
fn completion_fills_in_the_last_bytes() {
    let mut machine = TransferMachine::new(TransferPhase::Preparing, None);
    machine.apply(None, progress(TransferPhase::Saving, 90));
    machine.apply(None, Step::Complete);
    assert_eq!(machine.transferred, 100);
}

#[test]
fn a_failed_upload_recovers_when_the_send_queue_resumes_it() {
    let mut machine = TransferMachine::new(TransferPhase::Encrypting, Some(100));
    machine.apply(None, failure());
    assert_eq!(machine.phase(), TransferPhase::Failed);
    assert_eq!(
        machine.apply(None, progress(TransferPhase::Uploading, 5)),
        Outcome::Changed
    );
    assert_eq!(machine.error, None);
    machine.apply(None, Step::Complete);
    assert_eq!(machine.phase(), TransferPhase::Completed);
}

#[test]
fn steps_of_an_earlier_attempt_are_ignored() {
    let mut machine = TransferMachine::new(TransferPhase::Preparing, None);
    let first = machine.attempt();
    machine.apply(Some(first), Step::Cancel);
    let second = machine.restart(TransferPhase::Preparing, None);
    assert_eq!(second, Some(first + 1));
    assert_eq!(machine.apply(Some(first), Step::Complete), Outcome::Ignored);
    assert_eq!(machine.apply(Some(first), failure()), Outcome::Ignored);
    assert_eq!(machine.phase(), TransferPhase::Preparing);
    assert_eq!(
        machine.apply(second, progress(TransferPhase::Downloading, 1)),
        Outcome::Changed
    );
}

#[test]
fn only_failed_or_cancelled_transfers_restart() {
    let mut machine = TransferMachine::new(TransferPhase::Preparing, None);
    assert_eq!(machine.restart(TransferPhase::Preparing, None), None);
    machine.apply(None, Step::Complete);
    assert_eq!(machine.restart(TransferPhase::Preparing, None), None);

    let mut failed = TransferMachine::new(TransferPhase::Preparing, None);
    failed.apply(None, progress(TransferPhase::Downloading, 50));
    failed.apply(None, failure());
    assert_eq!(failed.restart(TransferPhase::Preparing, None), Some(1));
    assert_eq!(failed.transferred, 0);
    assert_eq!(failed.error, None);
}

#[test]
fn progress_cannot_finish_a_transfer() {
    let mut machine = TransferMachine::new(TransferPhase::Preparing, None);
    assert_eq!(
        machine.apply(None, progress(TransferPhase::Completed, 100)),
        Outcome::Ignored
    );
    assert_eq!(machine.phase(), TransferPhase::Preparing);
}

#[test]
fn the_throttle_holds_back_progress_for_a_tenth_of_a_second() {
    let start = Instant::now();
    let mut throttle = Throttle::default();
    assert!(throttle.on_progress(start));
    assert_eq!(throttle.due_at(), None);
    assert!(!throttle.on_progress(start + Duration::from_millis(30)));
    assert!(!throttle.on_progress(start + Duration::from_millis(60)));
    assert_eq!(throttle.due_at(), Some(start + PROGRESS_INTERVAL));
    throttle.sent(start + PROGRESS_INTERVAL);
    assert_eq!(throttle.due_at(), None);
    assert!(throttle.on_progress(start + PROGRESS_INTERVAL * 2));
}

#[test]
fn a_thousand_reports_a_second_become_at_most_ten_events() {
    let start = Instant::now();
    let mut throttle = Throttle::default();
    let mut sent = 0;
    for millisecond in 0..1000 {
        let now = start + Duration::from_millis(millisecond);
        if throttle.due_at().is_some_and(|due_at| due_at <= now) {
            throttle.sent(now);
            sent += 1;
        }
        if throttle.on_progress(now) {
            sent += 1;
        }
    }
    assert!(sent <= 10, "{sent} events");
    assert!(sent >= 9, "{sent} events");
}
