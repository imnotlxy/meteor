//! What the work of an account costs its crypto store in commits, and in
//! commits that sync the log, which is what a phone's storage is slow at.
//!
//! The counts are printed, to be read with `--no-capture`. What is asserted
//! is what must hold however the SDK changes what it saves: a lease never
//! syncs the log, and everything else does.

use super::{
    HoldBack, Round,
    driver::{LEASE_TAKEN, LEASE_UNUSED},
    driver_tests::{MovedClock, NEVER},
    pause,
    test_server::{ALICE, BOB, TestDevice, TestServer, owned_user},
};
use matrix_sdk_crypto::EncryptionSettings;
use meteor_crypto_store::WriteCost;
use ruma::{room_id, serde::Raw};
use serde_json::json;
use std::{collections::BTreeSet, time::Duration};

fn cost_so_far(device: &TestDevice) -> WriteCost {
    device.driver.olm_store().write_cost()
}

/// What `work` wrote, from no lease held to none held again.
///
/// The last commit of that is the task of the last guard giving the lease
/// up, some time after that guard ended. The lease in the file does not tell
/// when: it reads as free once it ran out, given up or not, and as given up
/// before that commit is counted. The task ending does.
async fn cost_of<T>(device: &TestDevice, what: &str, work: impl Future<Output = T>) -> WriteCost {
    device.driver.lease_settled().await;
    let before = cost_so_far(device);
    work.await;
    device.driver.lease_settled().await;
    let cost = cost_so_far(device) - before;
    eprintln!(
        "{what}: {} write transactions, {} commits of a lease, {} of anything else, \
         {} that synced the log",
        cost.transactions, cost.lease_commits, cost.data_commits, cost.synced_commits
    );
    assert_eq!(cost.synced_lease_commits, 0, "a lease synced the log");
    assert_eq!(cost.synced_commits, cost.data_commits);
    cost
}

async fn message_encrypted(device: &TestDevice) {
    let Ok(content) = Raw::new(&json!({ "msgtype": "m.text", "body": "hi" })) else {
        panic!("the content doesn't serialize");
    };
    let encrypted = device
        .outgoing
        .encrypt_for(
            room_id!("!room:localhost"),
            &BTreeSet::from([owned_user(BOB)]),
            EncryptionSettings::default(),
            HoldBack::EveryChangedIdentity,
            "m.room.message",
            &content.cast_unchecked(),
        )
        .await;
    assert!(encrypted.is_ok(), "{encrypted:?}");
}

async fn two_devices(server: &TestServer) -> (TestDevice, TestDevice) {
    let alice = TestDevice::new(server, ALICE, "ALICE").await;
    let bob = TestDevice::new(server, BOB, "BOB").await;
    for device in [&alice, &bob] {
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
    }
    (alice, bob)
}

async fn round_applied(device: &TestDevice) {
    let round = device.e2ee_sync().await.round().await;
    assert!(matches!(round, Ok(Round::Applied(_))), "{round:?}");
}

async fn guard_taken_and_dropped(device: &TestDevice) {
    let guard = device.driver.guard().await;
    assert!(guard.is_ok(), "{:?}", guard.err());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_what_a_message_or_a_sync_saves_syncs_the_log() {
    let server = TestServer::start().await;
    let (alice, bob) = two_devices(&server).await;

    let guard = cost_of(&alice, "a guard", guard_taken_and_dropped(&alice)).await;
    let first = cost_of(&alice, "the first message", message_encrypted(&alice)).await;
    let next = cost_of(&alice, "the next message", message_encrypted(&alice)).await;
    let key = cost_of(&bob, "a sync with a room key", round_applied(&bob)).await;
    let nothing = cost_of(&bob, "a sync with nothing", round_applied(&bob)).await;

    assert_eq!((guard.lease_commits, guard.synced_commits), (2, 0));
    assert!(first.data_commits > next.data_commits, "{first:?} {next:?}");
    assert!(key.data_commits > 0 && nothing.data_commits > 0);
}

/// A guard that is held costs a commit per renewal, and no sync of the log.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_renewal_is_one_commit_that_syncs_nothing() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let guard = alice.driver.guard().await;
    assert!(guard.is_ok(), "{:?}", guard.err());
    let mut renewed = pause::arm_of(LEASE_TAKEN, alice.driver.lease());
    renewed.until_arrived().await;

    for _ in 0..5 {
        let before = cost_so_far(&alice);
        let next = pause::arm_of(LEASE_TAKEN, alice.driver.lease());
        renewed.release();
        next.until_arrived().await;
        let cost = cost_so_far(&alice) - before;
        assert_eq!(
            (cost.transactions, cost.lease_commits, cost.synced_commits),
            (1, 1, 0)
        );
        renewed = next;
    }
    renewed.release();
}

/// How often a lease is renewed shows only over time, so this waits one
/// second out and asserts nothing.
#[tokio::test(crate = "crate::testing::scoped")]
#[ignore = "a measurement that takes its time"]
async fn what_a_guard_held_for_a_second_costs() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;

    cost_of(&alice, "a guard held for a second", async {
        let guard = alice.driver.guard().await;
        tokio::time::sleep(Duration::from_secs(1)).await;
        drop(guard);
    })
    .await;
}

/// The task that gives a lease up may get to it long after the last guard
/// ended, when the lease has run out by the clock already. What it writes
/// then is still of the work that took the guard.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_cost_of_a_guard_takes_in_a_giving_up_that_comes_late() {
    let _clock = MovedClock::set(NEVER);
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let unused = pause::arm_of(LEASE_UNUSED, alice.driver.lease());

    let late = async {
        unused.until_arrived().await;
        unused.release();
    };
    let measured = cost_of(
        &alice,
        "a guard given up late",
        guard_taken_and_dropped(&alice),
    );
    let (guard, ()) = tokio::join!(measured, late);

    assert_eq!((guard.lease_commits, guard.synced_commits), (2, 0));
}
