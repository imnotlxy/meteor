use super::{CryptoDriver, Holder, pause, processes_tests::encrypt_a_message};
use crate::testing::scratch_dir;
use futures_util::FutureExt;
use matrix_sdk_crypto::{OlmMachine, store::CryptoStoreError};
use matrix_sdk_sqlite::SqliteCryptoStore;
use meteor_net::RefreshLock;
use ruma::{device_id, owned_device_id, owned_user_id, user_id};
use std::{path::Path, pin::pin, time::Duration};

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

#[tokio::test]
async fn guards_alive_at_one_time_share_a_machine() {
    let dir = scratch_dir("shared-guard");
    let driver = opened(&dir, Holder::MainApp).await;

    let first = guarded(&driver).await;
    let second = guarded(&driver).await;

    assert!(first.shares_lease_with(&second));
    assert_eq!(*driver.rebuilds().borrow(), 0);
}

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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
#[tokio::test(flavor = "multi_thread")]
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

#[tokio::test]
async fn the_counter_of_an_earlier_version_goes_on() {
    let dir = scratch_dir("earlier-counter");
    let sqlite = SqliteCryptoStore::open(&*dir, None).await;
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

#[tokio::test]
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

#[tokio::test]
async fn the_forwarding_of_room_keys_is_on() {
    let dir = scratch_dir("key-forwarding");
    let machine = opened(&dir, Holder::MainApp).await.machine();

    assert!(machine.are_room_key_requests_enabled());
    assert!(machine.is_room_key_forwarding_enabled());
}

#[tokio::test]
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
#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
async fn closing_lets_go_of_the_database() {
    let dir = scratch_dir("close-lets-go");
    let driver = opened(&dir, Holder::MainApp).await;
    drop(guarded(&driver).await);

    driver.close().await;

    let read = driver.inner.store.next_batch_token().await;
    assert!(read.is_err(), "{read:?}");
}

#[tokio::test]
async fn nothing_gets_a_guard_from_a_closed_driver() {
    let dir = scratch_dir("closed-no-guard");
    let driver = opened(&dir, Holder::MainApp).await;
    driver.close().await;

    assert!(matches!(
        driver.guard().await,
        Err(super::CryptoError::Closed)
    ));
}
