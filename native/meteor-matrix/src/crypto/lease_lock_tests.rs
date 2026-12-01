//! The lease as this process takes, renews and gives it up, and what a
//! holder that is slow, or was cut off from its commits, finds afterwards.

use super::{
    CryptoDriver, CryptoError, CryptoGuard, CryptoStoreAccess, Holder,
    driver::{
        LEASE_DECISION_AWAITED, LEASE_GIVEN_UP, LEASE_LEFT_TAKEN, LEASE_RENEWING, LEASE_TAKEN,
        LEASE_UNUSED,
    },
    driver_tests::{MovedClock, NEVER},
    lease_lock::LEASE_MS,
    pause,
};
use crate::testing::scratch_dir;
use meteor_crypto_store::{DATABASE_NAME, LOCK_KEY};
use ruma::{owned_device_id, owned_user_id};
use std::{path::Path, pin::pin, time::Duration};

const PROBE: &str = "lease-lock-probe";

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

async fn opened(dir: &Path, holder: Holder) -> CryptoDriver {
    let (user, device) = (
        owned_user_id!("@alice:localhost"),
        owned_device_id!("ALICE"),
    );
    must(CryptoDriver::open(dir, user, device, holder).await)
}

async fn access_of(dir: &Path, holder: Holder) -> CryptoStoreAccess {
    let (user, device) = (
        owned_user_id!("@alice:localhost"),
        owned_device_id!("ALICE"),
    );
    must(CryptoStoreAccess::open(dir, user, device, holder).await)
}

async fn guarded(driver: &CryptoDriver) -> CryptoGuard {
    must(driver.guard().await)
}

/// Whether the lease is with another process than `access`, by both ways
/// there are to tell.
async fn is_kept_out(access: &CryptoStoreAccess) -> bool {
    let with_another = must(access.lease_is_with_another().await);
    let free = must(access.free_driver().await);
    assert_eq!(with_another, free.is_none());
    with_another
}

/// Holder, generation and expiration of the lease in the file.
fn lease_in(dir: &Path) -> (String, u64, u64) {
    let connection = must(rusqlite::Connection::open(dir.join(DATABASE_NAME)));
    must(connection.query_row(
        "SELECT holder, generation, expiration FROM lease_locks WHERE key = ?1",
        [LOCK_KEY],
        |row| {
            let expiration: f64 = row.get(2)?;
            Ok((row.get(0)?, row.get(1)?, expiration as u64))
        },
    ))
}

async fn probe_written(guard: &CryptoGuard, value: &[u8]) -> bool {
    let written = guard.store().set_custom_value(PROBE, value.to_vec()).await;
    written.is_ok()
}

async fn probe_in(guard: &CryptoGuard) -> Option<Vec<u8>> {
    must(guard.store().get_custom_value(PROBE).await)
}

/// A notification may be waiting for the lease, so the task that renews it
/// does not sit out the time to its next renewal first, and renew it then,
/// as the SDK's did.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_lease_is_given_up_when_its_last_guard_ends_and_not_at_the_next_renewal() {
    let _clock = MovedClock::set(NEVER);
    let dir = scratch_dir("lease-given-up-first");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let last_guard = guarded(&main).await;
    let renewal = pause::arm_of(LEASE_TAKEN, main.lease());
    renewal.until_arrived().await;
    let next_renewal = pause::arm_of(LEASE_TAKEN, main.lease());
    let given_up = pause::arm_of(LEASE_GIVEN_UP, main.lease());

    // The task only gets to run again once the guard is gone, and waits for
    // its next renewal from then on.
    renewal.release();
    drop(last_guard);
    tokio::select! {
        biased;
        () = given_up.until_arrived() => {}
        () = next_renewal.until_arrived() => panic!("the lease was renewed with no guard left"),
    }

    assert!(!next_renewal.has_arrived());
    assert!(!is_kept_out(&push).await);
    given_up.release();
}

/// The task of a taking that ended finds the lease taken again before it got
/// to give it up, and must leave it to the one that has it now.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lease_taken_again_is_not_given_up_for_the_taking_before() {
    let _clock = MovedClock::set(NEVER);
    let dir = scratch_dir("lease-taken-again");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let first = guarded(&main).await;
    let unused = pause::arm_of(LEASE_UNUSED, main.lease());
    drop(first);
    unused.until_arrived().await;

    let second = guarded(&main).await;
    let given_up = pause::arm_of(LEASE_GIVEN_UP, main.lease());
    let left_taken = pause::arm_of(LEASE_LEFT_TAKEN, main.lease());
    unused.release();
    tokio::select! {
        biased;
        () = left_taken.until_arrived() => {}
        () = given_up.until_arrived() => panic!("the lease of the second guard was given up"),
    }
    left_taken.release();

    assert!(!given_up.has_arrived());
    assert!(is_kept_out(&push).await);
    assert!(probe_written(&second, b"second").await);
    assert_eq!(*main.rebuilds().borrow(), 0);
    given_up.release();
}

/// A holder that was slow, or suspended, for longer than a lease lasts lost
/// nothing if nobody wanted the store meanwhile.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_late_renewal_of_a_lease_nobody_took_keeps_the_turn() {
    let clock = MovedClock::set(NEVER);
    let dir = scratch_dir("lease-renewed-late");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let guard = guarded(&main).await;
    let renewal = pause::arm_of(LEASE_TAKEN, main.lease());
    renewal.until_arrived().await;
    let (_, generation, _) = lease_in(&dir);

    clock.time_passes(Duration::from_secs(60));
    let late_renewal = pause::arm_of(LEASE_TAKEN, main.lease());
    renewal.release();
    late_renewal.until_arrived().await;

    assert_eq!(
        lease_in(&dir),
        (
            Holder::MainApp.name().to_owned(),
            generation,
            clock_wall(&clock) + u64::from(LEASE_MS)
        )
    );
    assert!(!main.lost_turn());
    assert!(is_kept_out(&push).await);
    assert!(probe_written(&guard, b"main").await);
    assert_eq!(*main.rebuilds().borrow(), 0);
    late_renewal.release();
}

fn clock_wall(clock: &MovedClock) -> u64 {
    meteor_crypto_store::Clock::wall(clock)
}

/// The renewal of a slow holder comes while the process that took over is
/// still at work. There is one writer all along: the slow one is turned away
/// from then on, and what the other one writes is what the store holds.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_late_renewal_that_finds_another_holder_at_work_ends_the_turn() {
    let clock = MovedClock::set(NEVER);
    let dir = scratch_dir("lease-renewal-refused");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let left_behind = guarded(&main).await;
    assert!(probe_written(&left_behind, b"main").await);
    let renewal = pause::arm_of(LEASE_TAKEN, main.lease());
    renewal.until_arrived().await;
    let (_, generation, _) = lease_in(&dir);

    clock.time_passes(Duration::from_millis(u64::from(LEASE_MS)));
    let Some(taken) = must(push.free_driver().await) else {
        panic!("the lease ran out and push did not get it");
    };
    let push_guard = guarded(&taken).await;
    let taken_over = lease_in(&dir);
    assert_eq!(
        (taken_over.0.as_str(), taken_over.1),
        (Holder::Push.name(), generation + 1)
    );
    let refused = pause::arm_of(LEASE_TAKEN, main.lease());
    renewal.release();
    refused.until_arrived().await;
    refused.release();

    assert_eq!(lease_in(&dir), taken_over);
    assert!(main.lost_turn());
    assert!(!probe_written(&left_behind, b"late").await);
    assert!(matches!(main.guard().await, Err(CryptoError::Outrun)));
    assert!(probe_written(&push_guard, b"push").await);
    let given_up = pause::arm_of(LEASE_GIVEN_UP, taken.lease());
    drop(push_guard);
    given_up.until_arrived().await;
    given_up.release();
    drop(left_behind);
    let guard = guarded(&main).await;
    assert_eq!(probe_in(&guard).await.as_deref(), Some(&b"push"[..]));
    assert_eq!(*main.rebuilds().borrow(), 1);
}

/// The task found a guard left and is about to renew when that guard ends.
/// Were the lease taken again, used and given up before that renewal is
/// written, the renewal would take it once more with nobody left to give it
/// up, and a notification would wait for it to run out.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lease_is_not_taken_again_before_a_renewal_under_way_is_written() {
    let _clock = MovedClock::set(NEVER);
    let dir = scratch_dir("lease-renewal-under-way");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let first = guarded(&main).await;
    let renewing = pause::arm_of(LEASE_RENEWING, main.lease());
    renewing.until_arrived().await;
    let (_, generation, _) = lease_in(&dir);

    drop(first);
    let awaited = pause::arm_of(LEASE_DECISION_AWAITED, main.lease());
    let mut taking_again = pin!(main.guard());
    tokio::select! {
        biased;
        taken = &mut taking_again => panic!("taken ahead of the renewal: {:?}", taken.err()),
        () = awaited.until_arrived() => {}
    }
    let given_up = pause::arm_of(LEASE_GIVEN_UP, main.lease());
    awaited.release();
    renewing.release();
    let second = must(taking_again.await);
    assert!(is_kept_out(&push).await);
    assert!(probe_written(&second, b"second").await);

    drop(second);
    given_up.until_arrived().await;
    given_up.release();
    assert_eq!(lease_in(&dir).1, generation);
    assert!(!is_kept_out(&push).await);
    assert_eq!(*main.rebuilds().borrow(), 0);
}

/// A renewal that could not be written says nothing of who has the lease.
/// The guards under it go on, so the task does too, and writes the next one.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_renewal_that_failed_is_followed_by_the_next_one() {
    let clock = MovedClock::set(NEVER);
    let dir = scratch_dir("lease-renewal-failed");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let guard = guarded(&main).await;
    let (_, generation, taken_until) = lease_in(&dir);

    clock.time_passes(Duration::from_millis(100));
    pause::fail_next_of(LEASE_RENEWING, main.lease());
    let failed = pause::arm_of(LEASE_RENEWING, main.lease());
    failed.until_arrived().await;
    let renewed = pause::arm_of(LEASE_TAKEN, main.lease());
    failed.release();
    renewed.until_arrived().await;

    let renewed_until = clock_wall(&clock) + u64::from(LEASE_MS);
    assert!(renewed_until > taken_until);
    assert_eq!(
        lease_in(&dir),
        (Holder::MainApp.name().to_owned(), generation, renewed_until)
    );
    assert!(!main.lost_turn());
    assert!(is_kept_out(&push).await);
    assert!(probe_written(&guard, b"main").await);
    renewed.release();
}
