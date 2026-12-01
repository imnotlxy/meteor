//! A power cut takes back commits that were not synced, which those of a
//! lease are not. What an account finds of its crypto store afterwards.

use super::{
    CryptoDriver, CryptoGuard, Holder,
    driver::{LEASE_GIVEN_UP, LEASE_TAKEN},
    pause,
    processes_tests::encrypt_a_message,
};
use crate::testing::scratch_dir;
use matrix_sdk_common::cross_process_lock::LEASE_DURATION_MS;
use matrix_sdk_crypto::store::CryptoStore;
use meteor_crypto_store::{DATABASE_NAME, LOCK_KEY, OlmStore};
use ruma::{owned_device_id, owned_user_id};
use std::{fs, path::Path};

const PROBE: &str = "power-cut-probe";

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

async fn guarded(driver: &CryptoDriver) -> CryptoGuard {
    must(driver.guard().await)
}

/// Holder and generation of the lease in the file.
fn lease_in(dir: &Path) -> (String, u64) {
    let connection = must(rusqlite::Connection::open(dir.join(DATABASE_NAME)));
    must(connection.query_row(
        "SELECT holder, generation FROM lease_locks WHERE key = ?1",
        [LOCK_KEY],
        |row| Ok((row.get(0)?, row.get(1)?)),
    ))
}

async fn probe_written(guard: &CryptoGuard, value: &[u8]) -> bool {
    let written = guard.store().set_custom_value(PROBE, value.to_vec()).await;
    written.is_ok()
}

async fn probe_in(guard: &CryptoGuard) -> Option<Vec<u8>> {
    must(guard.store().get_custom_value(PROBE).await)
}

fn log_of(dir: &Path) -> std::path::PathBuf {
    dir.join(format!("{DATABASE_NAME}-wal"))
}

/// What a power cut leaves of a store whose last commits were of leases: the
/// database, and the log up to the last commit that synced it. See the
/// crypto store's `lease_commit_tests` for every other place to cut it.
fn after_a_power_cut(dir: &Path, synced_log: u64) -> crate::testing::ScratchDir {
    let cut = scratch_dir("after-a-power-cut");
    must(fs::copy(dir.join(DATABASE_NAME), cut.join(DATABASE_NAME)));
    let mut log = must(fs::read(log_of(dir)));
    assert!(log.len() as u64 > synced_log, "nothing was written since");
    log.truncate(synced_log as usize);
    must(fs::write(log_of(&cut), log));
    cut
}

/// The file forgot that the lease went to another process and came back, and
/// with it two generations. Nobody who knew them is left, and what was
/// written under a lease is all there.
#[tokio::test(crate = "crate::testing::scoped")]
async fn after_a_power_cut_took_leases_back_the_store_opens_as_last_written() {
    let dir = scratch_dir("before-a-power-cut");
    let main = opened(&dir, Holder::MainApp).await;
    let (index_before, session) = message_index_of(&main).await;
    let keys = main.machine().identity_keys();
    // Opening moves the log into the database, which is to stay as that
    // write leaves it.
    let other = must(OlmStore::open(&*dir, "another-process").await);
    let guard = guarded(&main).await;
    assert!(probe_written(&guard, b"written").await);
    // Nothing else of this runtime ran since that commit returned.
    let synced_log = must(fs::metadata(log_of(&dir))).len();
    let (holder, generation) = lease_in(&dir);
    let cost = main.olm_store().write_cost();
    let given_up = pause::arm_of(LEASE_GIVEN_UP, main.lease());
    given_up.release();
    drop(guard);
    given_up.until_arrived().await;

    let taken = must(
        other
            .try_take_leased_lock(LEASE_DURATION_MS, LOCK_KEY, "another-process")
            .await,
    );
    assert_eq!(taken, Some(generation + 1));
    must(other.lease_hold().give_up_lease(LOCK_KEY).await);
    let renewed = pause::arm_of(LEASE_TAKEN, main.lease());
    renewed.release();
    let guard = guarded(&main).await;
    renewed.until_arrived().await;
    assert_eq!(lease_in(&dir).1, generation + 2);
    let since = main.olm_store().write_cost() - cost;
    assert_eq!((since.data_commits, since.synced_commits), (0, 0));
    assert_eq!(other.write_cost().synced_commits, 0);
    let cut = after_a_power_cut(&dir, synced_log);
    drop(guard);

    assert_eq!(lease_in(&cut), (holder, generation));
    let push = opened(&cut, Holder::Push).await;
    let guard = guarded(&push).await;
    assert_eq!(lease_in(&cut).1, generation + 1);
    assert_eq!(probe_in(&guard).await.as_deref(), Some(&b"written"[..]));
    assert_eq!(push.machine().identity_keys(), keys);
    drop(guard);
    let (index_after, session_after) = message_index_of(&push).await;
    assert_eq!(session_after, session);
    assert_eq!(index_after, index_before + 1);
    push.close().await;
    main.close().await;
}

async fn message_index_of(driver: &CryptoDriver) -> (u32, String) {
    let encrypted = encrypt_a_message(driver).await;
    let Some((index, session)) = encrypted.split_once(' ') else {
        panic!("{encrypted}");
    };
    (must(index.parse()), session.to_owned())
}
