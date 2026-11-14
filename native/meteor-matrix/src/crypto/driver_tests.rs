use super::{
    CryptoDriver, Holder,
    driver::{LEASE_GIVEN_UP, LEASE_TAKEN},
    pause,
    processes_tests::encrypt_a_message,
};
use crate::testing::scratch_dir;
use futures_util::FutureExt;
use matrix_sdk_common::cross_process_lock::LEASE_DURATION_MS;
use matrix_sdk_crypto::{OlmMachine, store::CryptoStoreError};
use meteor_crypto_store::{Clock, LeaseHold, OlmStore};
use meteor_net::RefreshLock;
use ruma::{device_id, owned_device_id, owned_user_id, user_id};
use std::{
    path::Path,
    pin::pin,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

const GENERATION_KEY: &str = "generation-counter";

async fn opened(dir: &Path, holder: Holder) -> CryptoDriver {
    let driver = CryptoDriver::open(
        dir,
        owned_user_id!("@alice:localhost"),
        owned_device_id!("ALICE"),
        holder,
    )
    .await;
    match driver {
        Ok(driver) => driver,
        Err(error) => panic!("{error}"),
    }
}

async fn guarded(driver: &CryptoDriver) -> super::CryptoGuard {
    match driver.guard().await {
        Ok(guard) => guard,
        Err(error) => panic!("{error}"),
    }
}

async fn generation_in(machine: &OlmMachine) -> u64 {
    let value = machine.store().get_custom_value(GENERATION_KEY).await;
    let Ok(Some(bytes)) = value else {
        panic!("no generation: {value:?}");
    };
    let Ok(bytes) = <[u8; 8]>::try_from(bytes) else {
        panic!("not a generation");
    };
    u64::from_le_bytes(bytes)
}

async fn message_index_of(driver: &CryptoDriver) -> (u32, String) {
    let encrypted = encrypt_a_message(driver).await;
    let Some((index, session)) = encrypted.split_once(' ') else {
        panic!("{encrypted}");
    };
    let Ok(index) = index.parse() else {
        panic!("{encrypted}");
    };
    (index, session.to_owned())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn guards_alive_at_one_time_share_a_machine() {
    let dir = scratch_dir("shared-guard");
    let driver = opened(&dir, Holder::MainApp).await;

    let first = guarded(&driver).await;
    let second = guarded(&driver).await;

    assert!(first.shares_lease_with(&second));
    assert_eq!(*driver.rebuilds().borrow(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nobody_else_gets_the_store_while_a_guard_lives() {
    let dir = scratch_dir("exclusive");
    let main = opened(&dir, Holder::MainApp).await;
    let push = opened(&dir, Holder::Push).await;

    let held = guarded(&main).await;
    let mut waiting = pin!(push.guard());
    // Longer than a lease, which a live holder renews all along.
    let timed_out = tokio::time::timeout(Duration::from_millis(1200), &mut waiting).await;
    assert!(timed_out.is_err());

    drop(held);
    let taken = waiting.await;
    assert!(taken.is_ok(), "{:?}", taken.err());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_guard_after_another_process_had_the_store_has_a_new_machine() {
    let dir = scratch_dir("rebuild");
    let main = opened(&dir, Holder::MainApp).await;
    drop(guarded(&main).await);

    let push = opened(&dir, Holder::Push).await;
    drop(guarded(&push).await);
    let rebuilds = main.rebuilds();
    drop(guarded(&main).await);

    assert_eq!(*rebuilds.borrow(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nothing_changes_for_a_process_that_stayed_alone() {
    let dir = scratch_dir("no-rebuild");
    let driver = opened(&dir, Holder::MainApp).await;
    drop(guarded(&driver).await);
    drop(guarded(&driver).await);
    drop(guarded(&driver).await);

    assert_eq!(*driver.rebuilds().borrow(), 0);
}

/// The counter in the store moves before the machine does, and a caller that
/// gives up right there must not leave a machine that looks current and
/// isn't: encrypting with it would reuse a message index.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn giving_up_on_a_guard_never_keeps_an_outdated_machine() {
    let dir = scratch_dir("cancelled-rebuild");
    let main = opened(&dir, Holder::MainApp).await;
    let push = opened(&dir, Holder::Push).await;
    let (first, _) = message_index_of(&main).await;
    let (second, _) = message_index_of(&push).await;
    let rebuilds_before = *main.rebuilds().borrow();

    let paused = pause::arm("crypto.generation.moved");
    let driver = main.clone();
    let giving_up = tokio::spawn(async move { drop(driver.guard().await) });
    paused.until_arrived().await;
    giving_up.abort();
    let given_up = giving_up.await;
    paused.release();

    assert!(given_up.is_err_and(|error| error.is_cancelled()));
    let (third, _) = message_index_of(&main).await;
    assert_eq!(*main.rebuilds().borrow(), rebuilds_before + 1);
    assert!(first < second && second < third, "{first} {second} {third}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_counter_of_an_earlier_version_goes_on() {
    let dir = scratch_dir("earlier-counter");
    let sqlite = OlmStore::open_alone(&*dir).await;
    let Ok(sqlite) = sqlite else {
        panic!("opening the store failed");
    };
    let set = matrix_sdk_crypto::store::CryptoStore::set_custom_value(
        &sqlite,
        GENERATION_KEY,
        41u64.to_le_bytes().to_vec(),
    )
    .await;
    assert!(set.is_ok(), "{set:?}");
    drop(sqlite);

    let driver = opened(&dir, Holder::MainApp).await;

    assert_eq!(generation_in(&driver.machine()).await, 42);
}

#[test]
fn holders_keep_the_names_of_the_stores_out_there() {
    assert_eq!(Holder::MainApp.name(), "main");
    assert_eq!(Holder::Push.name(), "push");
    assert_eq!(Holder::NotificationAction.name(), "notification-action");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_store_of_another_device_is_turned_down_by_type() {
    let dir = scratch_dir("other-device");
    drop(opened(&dir, Holder::MainApp).await);

    let other = CryptoDriver::open(
        &dir,
        user_id!("@alice:localhost").to_owned(),
        device_id!("OTHER").to_owned(),
        Holder::MainApp,
    )
    .await;

    assert!(
        matches!(
            other,
            Err(super::CryptoError::Store(
                CryptoStoreError::MismatchedAccount { .. }
            ))
        ),
        "{:?}",
        other.err()
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_forwarding_of_room_keys_is_on() {
    let dir = scratch_dir("key-forwarding");
    let machine = opened(&dir, Holder::MainApp).await.machine();

    assert!(machine.are_room_key_requests_enabled());
    assert!(machine.is_room_key_forwarding_enabled());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_refresh_lock_keeps_others_out_without_touching_the_store_lease() {
    let dir = scratch_dir("refresh-lease");
    let main = opened(&dir, Holder::MainApp).await;
    let push = opened(&dir, Holder::Push).await;

    let lock = main.refresh_lock();
    let other = push.refresh_lock();
    let lease = lock.acquire().await;
    assert!(lease.is_ok(), "{:?}", lease.err());

    let store_lease = guarded(&push).await;
    let mut waiting = other.acquire();
    assert!((&mut waiting).now_or_never().is_none());
    let timed_out = tokio::time::timeout(Duration::from_millis(1200), &mut waiting).await;
    assert!(timed_out.is_err());

    drop(lease);
    assert!(waiting.await.is_ok());
    drop(store_lease);
}

/// The renewal task of the closed driver would otherwise end the new lease
/// of the same holder within one renewal, and this other holder take the
/// store. A renewal comes every 50ms, so this looks for longer than that.
#[tokio::test(crate = "crate::testing::scoped")]
async fn reopening_right_after_closing_keeps_the_new_lease() {
    let dir = scratch_dir("reopen-keeps-lease");
    let closed = opened(&dir, Holder::MainApp).await;
    drop(guarded(&closed).await);
    closed.close().await;
    drop(closed);

    let reopened = opened(&dir, Holder::MainApp).await;
    let _guard = guarded(&reopened).await;

    for _ in 0..20 {
        let taken = reopened
            .inner
            .store
            .try_take_leased_lock(500, super::driver::LOCK_KEY, "another-holder")
            .await;
        assert!(matches!(taken, Ok(None)), "{taken:?}");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn closing_gives_the_lease_up_at_once_to_another_holder() {
    let dir = scratch_dir("close-gives-up-lease");
    let driver = opened(&dir, Holder::MainApp).await;
    drop(guarded(&driver).await);

    driver.close().await;

    // A lease ends the millisecond after the one it was given up in.
    tokio::time::sleep(Duration::from_millis(2)).await;
    let store = &driver.inner.store;
    assert!(store.reopen().await.is_ok());
    let taken = store
        .try_take_leased_lock(500, super::driver::LOCK_KEY, "another-holder")
        .await;
    assert!(matches!(taken, Ok(Some(_))), "{taken:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn closing_lets_go_of_the_database() {
    let dir = scratch_dir("close-lets-go");
    let driver = opened(&dir, Holder::MainApp).await;
    drop(guarded(&driver).await);

    driver.close().await;

    let read = driver.inner.store.next_batch_token().await;
    assert!(read.is_err(), "{read:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nothing_gets_a_guard_from_a_closed_driver() {
    let dir = scratch_dir("closed-no-guard");
    let driver = opened(&dir, Holder::MainApp).await;
    driver.close().await;

    assert!(matches!(
        driver.guard().await,
        Err(super::CryptoError::Closed)
    ));
}

/// Longer than a lease lasts without its holder renewing it.
const PAST_A_LEASE: Duration = Duration::from_millis(1200);

async fn access_of(dir: &Path, holder: Holder) -> super::CryptoStoreAccess {
    let access = super::CryptoStoreAccess::open(
        dir,
        owned_user_id!("@alice:localhost"),
        owned_device_id!("ALICE"),
        holder,
    )
    .await;
    match access {
        Ok(access) => access,
        Err(error) => panic!("{error}"),
    }
}

async fn kept(driver: &CryptoDriver) -> super::VerificationHold {
    let guard = guarded(driver).await;
    match driver.keep_for_verification(&guard).await {
        Ok(hold) => hold,
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_kept_machine_stays_the_one_of_the_store_with_no_guard_alive() {
    let dir = scratch_dir("kept-machine");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;

    let hold = kept(&main).await;

    let waited = tokio::time::timeout(PAST_A_LEASE, push.driver()).await;
    assert!(waited.is_err());
    let free = push.free_driver().await;
    assert!(matches!(free, Ok(None)), "{:?}", free.err());
    drop(guarded(&main).await);
    assert_eq!(*main.rebuilds().borrow(), 0);
    drop(hold);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_store_goes_to_who_waits_once_the_last_hold_is_gone() {
    let dir = scratch_dir("hold-gone");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let hold = kept(&main).await;
    let another = hold.clone();
    drop(hold);
    let waited = tokio::time::timeout(PAST_A_LEASE, push.driver()).await;
    assert!(waited.is_err());

    drop(another);

    let taken = push.driver().await;
    let Ok(taken) = taken else {
        panic!("{:?}", taken.err());
    };
    drop(guarded(&taken).await);
    drop(guarded(&main).await);
    assert_eq!(*main.rebuilds().borrow(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_hold_asked_for_while_one_is_in_place_ends_with_it() {
    let dir = scratch_dir("hold-shared");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let first = kept(&main).await;
    let second = kept(&main).await;

    drop(first);
    let waited = tokio::time::timeout(PAST_A_LEASE, push.driver()).await;
    assert!(waited.is_err());
    drop(second);

    let taken = push.driver().await;
    assert!(taken.is_ok(), "{:?}", taken.err());
}

/// The process that died with a hold has no machine left to keep.
#[tokio::test(crate = "crate::testing::scoped")]
async fn opening_the_store_ends_the_hold_an_earlier_run_left_behind() {
    let dir = scratch_dir("hold-left-behind");
    let died = opened(&dir, Holder::MainApp).await;
    std::mem::forget(kept(&died).await);
    let push = access_of(&dir, Holder::Push).await;

    let started_again = opened(&dir, Holder::MainApp).await;

    let taken = push.driver().await;
    assert!(taken.is_ok(), "{:?}", taken.err());
    assert!(started_again.verification_hold().is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn closing_ends_the_hold() {
    let dir = scratch_dir("hold-closed");
    let main = opened(&dir, Holder::MainApp).await;
    let hold = kept(&main).await;
    let push = access_of(&dir, Holder::Push).await;

    main.close().await;

    let taken = push.driver().await;
    assert!(taken.is_ok(), "{:?}", taken.err());
    drop(hold);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_machine_another_process_replaced_is_not_kept() {
    let dir = scratch_dir("hold-outrun");
    let main = opened(&dir, Holder::MainApp).await;
    let guard = guarded(&main).await;
    main.lose_turn();

    let hold = main.keep_for_verification(&guard).await;

    assert!(
        matches!(hold, Err(super::CryptoError::Outrun)),
        "{:?}",
        hold.err()
    );
}

/// The clocks of the stores a test opens, which it moves by hand.
#[derive(Debug)]
pub(super) struct MovedClock {
    wall: AtomicU64,
    uptime: AtomicU64,
}

/// How often a process that never gets to run writes its hold again.
pub(super) const NEVER: Duration = Duration::from_secs(1 << 32);
/// Often enough for a test to wait for.
pub(super) const ALL_THE_TIME: Duration = Duration::from_millis(5);

impl MovedClock {
    /// For every store opened from here on, with a hold in use written
    /// again every `hold_renewal` of Tokio's clock.
    pub(super) fn set(hold_renewal: Duration) -> Arc<Self> {
        let clock = Arc::new(Self {
            wall: AtomicU64::new(1_700_000_000_000),
            uptime: AtomicU64::new(86_400_000),
        });
        super::driver::stand_in::set_clock(clock.clone());
        super::driver::stand_in::set_hold_renewal(hold_renewal);
        clock
    }

    pub(super) fn time_passes(&self, time: Duration) {
        self.day_is_set_ahead_by(time);
        self.uptime.fetch_add(millis(time), Ordering::SeqCst);
    }

    pub(super) fn day_is_set_ahead_by(&self, time: Duration) {
        self.wall.fetch_add(millis(time), Ordering::SeqCst);
    }
}

impl Clock for MovedClock {
    fn wall(&self) -> u64 {
        self.wall.load(Ordering::SeqCst)
    }

    fn uptime(&self) -> u64 {
        self.uptime.load(Ordering::SeqCst)
    }
}

fn millis(time: Duration) -> u64 {
    u64::try_from(time.as_millis()).unwrap_or(u64::MAX)
}

/// Returns once the hold was written with the clocks as they are now: the
/// first one seen may have read them before.
pub(super) async fn hold_written_again() {
    for _ in 0..2 {
        let renewed = pause::arm("crypto.hold.renewed");
        renewed.until_arrived().await;
        renewed.release();
    }
}

const ALMOST_A_LIFETIME: Duration = LeaseHold::LIFETIME.saturating_sub(Duration::from_secs(1));

async fn is_kept_out(push: &super::CryptoStoreAccess) -> bool {
    let with_another = push.lease_is_with_another().await;
    let free = push.free_driver().await;
    match (with_another, free) {
        (Ok(true), Ok(None)) => true,
        (Ok(false), Ok(Some(_))) => false,
        (with_another, free) => panic!("{with_another:?}, {:?}", free.err()),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_hold_in_use_lasts_however_long_that_is() {
    let clock = MovedClock::set(ALL_THE_TIME);
    let dir = scratch_dir("hold-in-use");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let hold = kept(&main).await;

    for _ in 0..3 {
        clock.time_passes(ALMOST_A_LIFETIME);
        hold_written_again().await;
    }

    assert!(is_kept_out(&push).await);
    drop(guarded(&main).await);
    assert_eq!(*main.rebuilds().borrow(), 0);
    drop(hold);
}

/// The renewal task of a lease gives it up some time after its last guard,
/// however late, and another process takes it then without waiting for the
/// clock to move on.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lease_given_up_is_free_at_once() {
    let clock = MovedClock::set(NEVER);
    let dir = scratch_dir("lease-given-up");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let last_guard = guarded(&main).await;
    clock.time_passes(Duration::from_secs(2));
    let given_up = pause::arm_of(LEASE_GIVEN_UP, main.lease());

    drop(last_guard);
    given_up.until_arrived().await;

    assert!(!is_kept_out(&push).await);
    given_up.release();
}

fn lease_in(dir: &Path) -> (String, u64) {
    let connection = rusqlite::Connection::open(dir.join(meteor_crypto_store::DATABASE_NAME));
    let lease = connection.and_then(|connection| {
        connection.query_row(
            "SELECT holder, generation FROM lease_locks WHERE key = ?1",
            [meteor_crypto_store::LOCK_KEY],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
    });
    lease.unwrap_or_else(|error| panic!("{error}"))
}

const PROBE: &str = "lease-probe";

/// A lease runs out at its expiration to the millisecond, and the turn of its
/// holder with it: another process takes over then, and neither a guard left
/// of that turn nor its renewal task, which finds the lease free again once
/// the other process is done, gets to write after that.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lease_run_out_ends_the_turn_of_its_holder_for_good() {
    let clock = MovedClock::set(NEVER);
    let dir = scratch_dir("lease-run-out");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let left_behind = guarded(&main).await;
    let renewal = pause::arm_of(LEASE_TAKEN, main.lease());
    renewal.until_arrived().await;
    let (_, generation) = lease_in(&dir);

    clock.time_passes(Duration::from_millis(u64::from(LEASE_DURATION_MS) - 1));
    assert!(is_kept_out(&push).await);
    clock.time_passes(Duration::from_millis(1));
    assert!(
        !push
            .lease_is_with_another()
            .await
            .is_ok_and(|with_another| with_another)
    );
    let Ok(Some(taken)) = push.free_driver().await else {
        panic!("the lease ran out and push did not get it");
    };
    assert_eq!(
        lease_in(&dir),
        (Holder::Push.name().to_owned(), generation + 1)
    );
    let push_guard = guarded(&taken).await;
    let written = push_guard
        .store()
        .set_custom_value(PROBE, b"push".to_vec())
        .await;
    assert!(written.is_ok(), "{written:?}");
    let given_up = pause::arm_of(LEASE_GIVEN_UP, taken.lease());
    drop(push_guard);
    given_up.until_arrived().await;
    given_up.release();

    let renewed = pause::arm_of(LEASE_TAKEN, main.lease());
    renewal.release();
    renewed.until_arrived().await;
    assert_eq!(
        lease_in(&dir),
        (Holder::MainApp.name().to_owned(), generation + 2)
    );
    let written = left_behind
        .store()
        .set_custom_value(PROBE, b"main".to_vec())
        .await;
    renewed.release();

    assert!(written.is_err(), "a guard of a lost turn wrote");
    let guard = main.guard().await;
    assert!(
        matches!(guard, Err(super::CryptoError::Outrun)),
        "{:?}",
        guard.err()
    );
    drop(left_behind);
    let guard = guarded(&main).await;
    let stored = guard.store().get_custom_value(PROBE).await;
    assert!(
        stored
            .as_ref()
            .is_ok_and(|stored| stored.as_deref() == Some(b"push")),
        "{stored:?}"
    );
    assert_eq!(*main.rebuilds().borrow(), 1);
}

/// A process that died, or is suspended for good, with a verification under
/// way.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_hold_of_a_process_that_stopped_running_is_in_the_way_for_its_lifetime() {
    let clock = MovedClock::set(NEVER);
    let dir = scratch_dir("hold-stopped");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let hold = kept(&main).await;

    clock.time_passes(LeaseHold::LIFETIME);
    assert!(is_kept_out(&push).await);
    clock.time_passes(Duration::from_millis(1));

    assert!(!is_kept_out(&push).await);
    drop(hold);
}

/// The lease ends by the time of day, which gets set. The hold must not.
#[tokio::test(crate = "crate::testing::scoped")]
async fn setting_the_time_of_day_ahead_leaves_a_kept_machine_in_place() {
    let clock = MovedClock::set(NEVER);
    let dir = scratch_dir("hold-day-set");
    let main = opened(&dir, Holder::MainApp).await;
    let push = access_of(&dir, Holder::Push).await;
    let hold = kept(&main).await;

    clock.day_is_set_ahead_by(Duration::from_secs(86_400));

    assert!(is_kept_out(&push).await);
    drop(guarded(&main).await);
    assert_eq!(*main.rebuilds().borrow(), 0);
    drop(hold);
}
