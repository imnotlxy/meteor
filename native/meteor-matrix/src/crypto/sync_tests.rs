use super::{
    CryptoError, E2eeChanges, E2eeHost, E2eeSync, Holder, KeysTrouble, Round, SyncEnd, WaitingKeys,
    driver::{LEASE_GIVEN_UP, LEASE_TAKEN},
    pause,
    sync::{earliest_of, sync_failure, take_in_waiting_keys},
    test_server::{
        ALICE, BOB, SyncSeen, TestDevice, TestServer, lease_as_another_process_once_free,
    },
};
use futures_util::FutureExt;
use matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent;
use matrix_sdk_crypto::store::CryptoStore;
use meteor_crypto_store::{LOCK_KEY, OlmStore};
use meteor_net::{
    NetError,
    testing::{HeldAnswers, Route},
};
use meteor_store::SyncConnection;
use meteor_sync::{Backoff, Connection, E2EE_CONNECTION, EarliestRetry, Recovery, SyncFailure};
use ruma::{owned_room_id, room_id, user_id};
use serde_json::json;
use std::{
    fs,
    future::Future,
    pin::pin,
    sync::atomic::{AtomicUsize, Ordering},
    time::{Duration, SystemTime},
};

async fn applied(round: Result<Round, super::CryptoError>) -> E2eeChanges {
    match round {
        Ok(Round::Applied(changes)) => changes,
        other => panic!("the round was not applied: {other:?}"),
    }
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

/// Follows Bob until nothing about him is left to fetch.
async fn tracking_bob_up_to_date(alice: &TestDevice) {
    let tracked = alice
        .driver
        .machine()
        .update_tracked_users([user_id!("@bob:localhost")])
        .await;
    assert!(tracked.is_ok(), "{tracked:?}");
    let sent = alice.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
}

async fn stored_pos(device: &TestDevice) -> Option<String> {
    let pos = device
        .state
        .read(|tx| tx.sync_pos(SyncConnection::E2ee))
        .await;
    match pos {
        Ok(pos) => pos,
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_session_fetches_the_devices_of_tracked_users_again() {
    let server = TestServer::start().await;
    let (alice, _bob) = two_devices(&server).await;
    tracking_bob_up_to_date(&alice).await;
    let queries = server.requests.count("/keys/query");

    let mut sync = alice.e2ee_sync().await;
    applied(sync.round().await).await;
    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count("/keys/query"), queries + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_stored_position_leaves_tracked_users_alone() {
    let server = TestServer::start().await;
    let (alice, _bob) = two_devices(&server).await;
    tracking_bob_up_to_date(&alice).await;
    applied(alice.e2ee_sync().await.round().await).await;
    let sent = alice.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let queries = server.requests.count("/keys/query");

    let mut restarted = alice.e2ee_sync().await;
    applied(restarted.round().await).await;
    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count("/keys/query"), queries);
    assert!(
        server
            .state()
            .syncs
            .last()
            .is_some_and(|seen| seen.pos.is_some())
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rejected_position_starts_over_with_dirty_users() {
    let server = TestServer::start().await;
    let (alice, _bob) = two_devices(&server).await;
    tracking_bob_up_to_date(&alice).await;
    let mut sync = alice.e2ee_sync().await;
    applied(sync.round().await).await;
    let sent = alice.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let queries = server.requests.count("/keys/query");
    server.state().forget_positions();

    let rejected = sync.round().await;
    assert!(
        matches!(rejected, Ok(Round::Failed(Recovery::ResetConnection))),
        "{rejected:?}"
    );
    assert_eq!(stored_pos(&alice).await, None);
    applied(sync.round().await).await;
    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count("/keys/query"), queries + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_stored_position_the_server_keeps_failing_at_is_given_up_after_a_restart() {
    let server = TestServer::start().await;
    let (alice, _bob) = two_devices(&server).await;
    tracking_bob_up_to_date(&alice).await;
    applied(alice.e2ee_sync().await.round().await).await;
    let sent = alice.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let Some(stuck) = stored_pos(&alice).await else {
        panic!("no position stored");
    };
    server.state().failing_positions.insert(stuck.clone());
    let queries = server.requests.count("/keys/query");

    let mut restarted = alice.e2ee_sync().await;
    let failed = restarted.round().await;
    assert!(
        matches!(failed, Ok(Round::Failed(Recovery::ResetConnection))),
        "{failed:?}"
    );
    assert_eq!(stored_pos(&alice).await, None);
    applied(restarted.round().await).await;
    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    let syncs = server.state().syncs.clone();
    let [.., at_stuck, new_session] = syncs.as_slice() else {
        panic!("fewer than two syncs: {syncs:?}");
    };
    assert_eq!(at_stuck.pos.as_deref(), Some(stuck.as_str()));
    assert_eq!(new_session.pos, None);
    assert!(at_stuck.since.is_some());
    assert_eq!(new_session.since, at_stuck.since);
    assert!(stored_pos(&alice).await.is_some_and(|pos| pos != stuck));
    assert_eq!(server.requests.count("/keys/query"), queries + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_changed_device_list_is_fetched() {
    let server = TestServer::start().await;
    let (alice, _bob) = two_devices(&server).await;
    tracking_bob_up_to_date(&alice).await;
    let mut sync = alice.e2ee_sync().await;
    applied(sync.round().await).await;
    let sent = alice.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let queries = server.requests.count("/keys/query");

    server.state().announce_device_change(BOB);
    applied(sync.round().await).await;
    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count("/keys/query"), queries + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_key_arrives_decrypted() {
    let server = TestServer::start().await;
    let (alice, bob) = two_devices(&server).await;
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;

    let changes = applied(alice.e2ee_sync().await.round().await).await;

    assert_eq!(changes.room_keys.len(), 1);
    assert_eq!(
        changes.room_keys[0].room_id,
        owned_room_id!("!room:localhost")
    );
    assert!(
        changes
            .to_device_events
            .iter()
            .any(|event| matches!(event, ProcessedToDeviceEvent::Decrypted { .. })),
        "{:?}",
        changes.to_device_events
    );
    assert_eq!(alice.room_key_count().await, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_to_device_token_comes_from_the_crypto_store_alone() {
    let server = TestServer::start().await;
    let (alice, bob) = two_devices(&server).await;
    server.state().to_device_limit = Some(1);
    bob.send_room_key(ALICE, room_id!("!one:localhost")).await;
    bob.send_room_key(ALICE, room_id!("!two:localhost")).await;

    applied(alice.e2ee_sync().await.round().await).await;
    let first_pos = stored_pos(&alice).await;
    applied(alice.e2ee_sync().await.round().await).await;

    assert_eq!(
        server.state().syncs.last(),
        Some(&SyncSeen {
            connection: E2EE_CONNECTION.to_owned(),
            pos: first_pos,
            since: Some("token-1".to_owned()),
        })
    );
    assert_eq!(alice.room_key_count().await, 2);
    let closed = alice.state.close().await;
    assert!(closed.is_ok(), "{closed:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_state_store_never_sees_the_to_device_token() {
    let server = TestServer::start().await;
    let dir = crate::testing::scratch_dir("token-in-state");
    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", super::Holder::MainApp).await;
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    for device in [&alice, &bob] {
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
    }
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;

    applied(alice.e2ee_sync().await.round().await).await;
    let token = alice.driver.machine().store().next_batch_token().await;
    assert!(
        matches!(&token, Ok(Some(token)) if token == "token-1"),
        "{token:?}"
    );

    let state_files = fs::read_dir(&*dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|file| {
            file.file_name()
                .to_string_lossy()
                .starts_with("state.sqlite3")
        });
    let mut read = 0;
    for file in state_files {
        let contents = fs::read(file.path()).unwrap_or_default();
        read += contents.len();
        assert!(!contents.windows(7).any(|window| window == b"token-1"));
    }
    assert!(read > 0, "the state store has no files");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn used_one_time_keys_are_replaced() {
    let server = TestServer::start().await;
    let (alice, _bob) = two_devices(&server).await;
    server.state().take_one_time_keys(ALICE, "ALICE", 0);

    applied(alice.e2ee_sync().await.round().await).await;
    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert!(server.state().one_time_key_count(ALICE, "ALICE") > 0);
    assert!(server.state().key_conflicts.is_empty());
}

fn wait_of(backoff: Backoff, now: SystemTime) -> Duration {
    backoff.delay.max(earliest_of(backoff, now))
}

#[derive(Default)]
struct CountingHost {
    delivered: AtomicUsize,
    outages: AtomicUsize,
}

impl E2eeHost for CountingHost {
    async fn wait(&self, _connection: &Connection, backoff: Backoff) {
        tokio::time::sleep(wait_of(backoff, SystemTime::now())).await;
    }

    async fn until_reachable(&self, _connection: &Connection) {
        self.outages.fetch_add(1, Ordering::Relaxed);
    }

    async fn deliver(&self, _changes: E2eeChanges) {
        self.delivered.fetch_add(1, Ordering::Relaxed);
    }
}

fn revoked() -> Route {
    Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "gone" }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_loop_waits_for_the_server_and_ends_with_the_session() {
    let server = TestServer::start().await;
    let (alice, _bob) = two_devices(&server).await;
    server.state().failures = vec![
        ("/sync", Route::page("200 OK", "not a sync response")),
        ("/sync", Route::ok(json!({ "pos": "made-up" }))),
        ("/sync", revoked()),
    ];
    let host = CountingHost::default();

    let end = alice.e2ee_sync().await.run(&host).await;

    assert!(matches!(end, SyncEnd::SessionInvalid), "{end:?}");
    assert_eq!(host.outages.load(Ordering::Relaxed), 1);
    assert_eq!(host.delivered.load(Ordering::Relaxed), 1);
}

/// Takes the wake [`E2eeSync::run`] starts with, then notes whether going on
/// after the outage came with one of its own.
struct WakeWatchingHost {
    driver: super::CryptoDriver,
    woken_on_return: AtomicUsize,
}

impl E2eeHost for WakeWatchingHost {
    async fn wait(&self, _connection: &Connection, backoff: Backoff) {
        tokio::time::sleep(wait_of(backoff, SystemTime::now())).await;
    }

    async fn until_reachable(&self, _connection: &Connection) {
        self.driver.inner.wake.notified().await;
    }

    fn resuming(&self, _connection: &Connection) {
        if self.driver.inner.wake.notified().now_or_never().is_some() {
            self.woken_on_return.fetch_add(1, Ordering::Relaxed);
        }
    }

    async fn deliver(&self, _changes: E2eeChanges) {}
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn coming_back_from_an_outage_sends_what_waited_for_the_network() {
    let server = TestServer::start().await;
    let (alice, _bob) = two_devices(&server).await;
    server.state().failures = vec![
        ("/sync", Route::page("200 OK", "not a sync response")),
        ("/sync", revoked()),
    ];
    let host = WakeWatchingHost {
        driver: alice.driver.clone(),
        woken_on_return: AtomicUsize::new(0),
    };

    let end = alice.e2ee_sync().await.run(&host).await;

    assert!(matches!(end, SyncEnd::SessionInvalid), "{end:?}");
    assert_eq!(host.woken_on_return.load(Ordering::Relaxed), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limit_is_waited_out_as_the_server_asks() {
    let server = TestServer::start().await;
    let (alice, _bob) = two_devices(&server).await;
    server.state().failures = vec![(
        "/sync",
        Route::with_status(
            "429 Too Many Requests",
            json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow down" }),
        )
        .with_header("retry-after", "7"),
    )];

    let round = alice.e2ee_sync().await.round().await;

    let Ok(Round::Failed(Recovery::Retry(backoff))) = round else {
        panic!("{round:?}");
    };
    assert_eq!(wait_of(backoff, SystemTime::now()), Duration::from_secs(7));
}

#[test]
fn the_wait_is_the_later_of_ours_and_the_servers() {
    let now = SystemTime::UNIX_EPOCH + Duration::from_secs(100);
    let backoff = |delay: u64, earliest| Backoff {
        attempt: 0,
        delay: Duration::from_secs(delay),
        earliest,
    };

    let wait = |backoff| wait_of(backoff, now).as_secs();
    assert_eq!(wait(backoff(2, None)), 2);
    assert_eq!(
        wait(backoff(
            2,
            Some(EarliestRetry::After(Duration::from_secs(5)))
        )),
        5
    );
    assert_eq!(
        wait(backoff(
            9,
            Some(EarliestRetry::After(Duration::from_secs(5)))
        )),
        9
    );
    let at = |seconds| {
        Some(EarliestRetry::At(
            SystemTime::UNIX_EPOCH + Duration::from_secs(seconds),
        ))
    };
    assert_eq!(wait(backoff(1, at(130))), 30);
    assert_eq!(wait(backoff(1, at(50))), 1);
}

#[test]
fn being_signed_out_ends_the_session_of_the_connection() {
    assert_eq!(
        sync_failure(&NetError::NotSignedIn),
        SyncFailure::InvalidSession
    );
}

/// Runs rounds until `settled` is through.
async fn rounds_until(sync: &mut E2eeSync, settled: impl Future<Output = ()>) {
    let mut settled = pin!(settled);
    loop {
        tokio::select! {
            biased;
            () = &mut settled => return,
            round = sync.round() => {
                applied(round).await;
            }
        }
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn someone_waiting_gets_the_key_a_long_poll_would_sit_on() {
    let server = TestServer::start().await;
    let (alice, bob) = two_devices(&server).await;
    let mut sync = alice.e2ee_sync().await;
    applied(sync.round().await).await;
    let long_polls = HeldAnswers::default();
    server.state().e2ee_long_polls = Some(long_polls.clone());
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;

    let round = async {
        long_polls.until_arrived().await;
        alice.driver.catch_up().settled().await;
    };
    rounds_until(&mut sync, round).await;

    long_polls.until_hung_up().await;
    let keys = alice
        .driver
        .machine()
        .store()
        .get_inbound_group_sessions()
        .await;
    assert!(keys.is_ok_and(|keys| keys.len() == 1));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nobody_waits_for_a_connection_behind_another_process() {
    let server = TestServer::start().await;
    let dir = crate::testing::scratch_dir("catch-up-lease");
    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    let sent = alice.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let mut sync = alice.e2ee_sync().await;
    applied(sync.round().await).await;
    lease_as_another_process_once_free(&dir).await;

    tokio::select! {
        biased;
        () = alice.driver.catch_up().settled() => {}
        round = sync.round() => panic!("the round ended: {round:?}"),
    }
}

/// The crypto store in `dir` as another process opens it.
async fn another_process(dir: &std::path::Path) -> OlmStore {
    match OlmStore::open(dir, "another-process").await {
        Ok(store) => store,
        Err(error) => panic!("opening the store failed: {error}"),
    }
}

/// Waits until the lease of `device` is free for `other`. The renewal task of
/// the last guard gives it up some time after that guard ended, which can be
/// after a request went out, and renews it until then.
async fn lease_given_up(device: &TestDevice, other: &OlmStore) {
    let given_up = pause::arm_of(LEASE_GIVEN_UP, device.driver.lease());
    given_up.release();
    let held = other.lease_hold().lease_is_with_another().await;
    let Ok(held) = held else {
        panic!("reading the lease failed: {held:?}");
    };
    if held {
        given_up.until_arrived().await;
    }
}

/// What another process does when this one slept through its lease. Its
/// renewal task is stopped meanwhile, which would otherwise renew the lease
/// between it lapsing and being taken.
async fn another_process_takes_over_while_asleep(dir: &std::path::Path, device: &TestDevice) {
    let renewal = pause::arm_of(LEASE_TAKEN, device.driver.lease());
    renewal.until_arrived().await;
    let lapsed = rusqlite::Connection::open(dir.join(meteor_crypto_store::DATABASE_NAME)).and_then(
        |connection| {
            connection.execute(
                "UPDATE lease_locks SET expiration = 0 WHERE key = ?1",
                [LOCK_KEY],
            )
        },
    );
    assert!(lapsed.is_ok(), "{lapsed:?}");
    another_process_takes_over(&another_process(dir).await).await;
    renewal.release();
}

/// Takes the lease, which has to be free, and counts up the generation that
/// says another process took over.
async fn another_process_takes_over(other: &OlmStore) {
    let taken = other
        .try_take_leased_lock(60_000, LOCK_KEY, "another-process")
        .await;
    let Ok(Some(generation)) = taken else {
        panic!("taking the lease failed: {taken:?}");
    };
    other.fence().lease_taken(generation);
    let set =
        CryptoStore::set_custom_value(other, "generation-counter", u64::MAX.to_le_bytes().to_vec())
            .await;
    assert!(set.is_ok(), "{set:?}");
    let given_up = other.lease_hold().give_up_lease(LOCK_KEY).await;
    assert!(given_up.is_ok(), "{given_up:?}");
}

pub(super) fn rename_lease_table(dir: &std::path::Path, from: &str, to: &str) {
    let connection = rusqlite::Connection::open(dir.join(meteor_crypto_store::DATABASE_NAME));
    let renamed = connection.and_then(|connection| {
        connection.execute_batch(&format!("ALTER TABLE {from} RENAME TO {to}"))
    });
    assert!(renamed.is_ok(), "{renamed:?}");
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_lease_that_cannot_be_read_fails_the_round_and_the_next_one_starts_over() {
    let server = TestServer::start().await;
    let dir = crate::testing::scratch_dir("unreadable-lease-round");
    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    for device in [&alice, &bob] {
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
    }
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;
    let mut sync = alice.e2ee_sync().await;
    let answer = server.requests.hold("/sync");

    let round = sync.round();
    let (round, ()) = tokio::join!(round, async {
        answer.until_arrived().await;
        rename_lease_table(&dir, "lease_locks", "lease_locks_away");
        answer.release();
    });

    assert!(matches!(round, Err(CryptoError::Store(_))), "{round:?}");
    assert!(!alice.driver.lost_turn());
    assert_eq!(alice.room_key_count().await, 0);

    rename_lease_table(&dir, "lease_locks_away", "lease_locks");
    let next = sync.round().await;
    assert!(matches!(next, Ok(Round::Applied(_))), "{next:?}");
    assert_eq!(alice.room_key_count().await, 1);
}

#[test]
fn damage_under_the_lease_is_told_as_damage() {
    let damage = rusqlite::Error::SqliteFailure(
        rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CORRUPT),
        None,
    );
    let store_error =
        meteor_crypto_store::StoreError::from(meteor_crypto_store::LeaseFault::from(damage));

    let error = CryptoError::Store(store_error.into());

    assert!(meteor_store::is_database_damage(&error));
}

/// Another process that took a turn while the answer was on its way, and left
/// the to-device token alone, took in nothing the answer holds.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_batch_answered_after_another_process_took_a_turn_is_saved_by_a_new_machine() {
    let server = TestServer::start().await;
    let dir = crate::testing::scratch_dir("outrun-round");
    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    for device in [&alice, &bob] {
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
    }
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;
    let mut sync = alice.e2ee_sync().await;
    let rebuilds = *alice.driver.rebuilds().borrow();
    let answer = server.requests.hold("/sync");

    let round = sync.round();
    let (round, ()) = tokio::join!(round, async {
        answer.until_arrived().await;
        let other = another_process(&dir).await;
        lease_given_up(&alice, &other).await;
        another_process_takes_over(&other).await;
        answer.release();
    });

    applied(round).await;
    assert_eq!(*alice.driver.rebuilds().borrow(), rebuilds + 1);
    assert_eq!(alice.room_key_count().await, 1);
    assert!(stored_pos(&alice).await.is_some());
}

/// The long poll goes out without the lease, so a push process can take in
/// the same to-device events meanwhile. The answer is dropped then, and the
/// next request goes on from where that process left the token.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn an_answer_whose_events_another_process_took_in_meanwhile_is_dropped() {
    let server = TestServer::start().await;
    let dir = crate::testing::scratch_dir("taken-in-meanwhile");
    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    for device in [&alice, &bob] {
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
    }
    let mut sync = alice.e2ee_sync().await;
    applied(sync.round().await).await;
    let pos = stored_pos(&alice).await;
    let push = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::Push).await;
    let long_polls = HeldAnswers::default();
    server.state().e2ee_long_polls = Some(long_polls.clone());
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;

    let (round, ()) = tokio::join!(sync.round(), async {
        long_polls.until_arrived().await;
        let taken = take_in_waiting_keys(&push.driver, &push.net).await;
        assert!(taken.is_ok(), "{taken:?}");
        long_polls.release();
    });

    assert!(matches!(round, Ok(Round::Outrun)), "{round:?}");
    assert_eq!(stored_pos(&alice).await, pos);
    let token = push.driver.to_device_token().await;
    let Ok(Some(token)) = token else {
        panic!("the push process left no token: {token:?}");
    };
    server.state().e2ee_long_polls = None;
    let changes = applied(sync.round().await).await;
    assert!(
        changes.to_device_events.is_empty() && changes.room_keys.is_empty(),
        "{changes:?}"
    );
    assert_eq!(
        server.state().syncs.last().map(|seen| seen.since.clone()),
        Some(Some(token))
    );
    assert_eq!(alice.room_key_count().await, 1);
    assert_eq!(server.state().unacknowledged(ALICE, "ALICE"), 0);
}

/// A push process asks without the e2ee extension, so a dropped answer was
/// the only one to tell of a device change and of keys used up. The position
/// stays where it was, from which the server tells of them again.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn what_a_dropped_answer_told_of_devices_and_keys_comes_again() {
    let server = TestServer::start().await;
    let dir = crate::testing::scratch_dir("dropped-device-news");
    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    for device in [&alice, &bob] {
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
    }
    tracking_bob_up_to_date(&alice).await;
    let mut sync = alice.e2ee_sync().await;
    applied(sync.round().await).await;
    let sent = alice.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let push = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::Push).await;
    server.state().take_one_time_keys(ALICE, "ALICE", 0);
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;
    assert!(!server.state().has_unused_fallback_key(ALICE, "ALICE"));
    server.state().announce_device_change(BOB);
    let queries = server.requests.count("/keys/query");
    let long_polls = HeldAnswers::default();
    server.state().e2ee_long_polls = Some(long_polls.clone());

    let (round, ()) = tokio::join!(sync.round(), async {
        long_polls.until_arrived().await;
        let taken = take_in_waiting_keys(&push.driver, &push.net).await;
        assert!(taken.is_ok(), "{taken:?}");
        long_polls.release();
    });
    assert!(matches!(round, Ok(Round::Outrun)), "{round:?}");
    assert_eq!(server.requests.count("/keys/query"), queries);

    server.state().e2ee_long_polls = None;
    applied(sync.round().await).await;
    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count("/keys/query"), queries + 1);
    assert!(server.state().one_time_key_count(ALICE, "ALICE") > 0);
    assert_eq!(alice.room_key_count().await, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_keys_waiting_for_a_push_are_all_taken_in_on_a_connection_of_its_own() {
    let server = TestServer::start().await;
    let (alice, bob) = two_devices(&server).await;
    server.state().to_device_limit = Some(1);
    bob.send_room_key(ALICE, room_id!("!one:localhost")).await;
    bob.send_room_key(ALICE, room_id!("!two:localhost")).await;

    let taken = take_in_waiting_keys(&alice.driver, &alice.net).await;

    assert!(taken.is_ok(), "{taken:?}");
    assert_eq!(alice.room_key_count().await, 2);
    assert_eq!(stored_pos(&alice).await, None);
    let token = alice.driver.machine().store().next_batch_token().await;
    assert!(token.is_ok_and(|token| token.is_some()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn keys_taken_in_for_a_push_do_not_come_again_to_the_main_connection() {
    let server = TestServer::start().await;
    let (alice, bob) = two_devices(&server).await;
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;
    let taken = take_in_waiting_keys(&alice.driver, &alice.net).await;
    assert!(taken.is_ok(), "{taken:?}");

    let changes = applied(alice.e2ee_sync().await.round().await).await;

    assert!(
        changes.to_device_events.is_empty(),
        "{:?}",
        changes.to_device_events
    );
}

/// The write that fails is the one of the whole batch, after the one of the
/// Olm session alone.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn keys_that_could_not_be_stored_do_not_keep_their_connection_busy() {
    let server = TestServer::start().await;
    let (alice, bob) = two_devices(&server).await;
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;
    let mut keys = WaitingKeys::default();
    let of_the_session = pause::arm("crypto.save.changes");

    let (taken, ()) = tokio::join!(keys.take_in(&alice.driver, &alice.net), async {
        of_the_session.until_arrived().await;
        let of_the_batch = pause::arm("crypto.save.changes");
        of_the_session.release();
        of_the_batch.until_arrived().await;
        pause::fail_next("crypto.save.changes");
        of_the_batch.release();
    });
    let store_failed = matches!(
        &taken,
        Err(KeysTrouble::Other(CryptoError::Unsaved(failed))) if matches!(**failed, CryptoError::Olm(_))
    );
    assert!(store_failed, "{taken:?}");

    let taken = keys.take_in(&alice.driver, &alice.net).await;

    assert!(taken.is_ok(), "{taken:?}");
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn keys_answered_after_another_process_took_over_are_not_saved() {
    let server = TestServer::start().await;
    let dir = crate::testing::scratch_dir("outrun-push");
    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::Push).await;
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    for device in [&alice, &bob] {
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
    }
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;
    let answer = server.requests.hold("/sync");

    let (taken, ()) = tokio::join!(take_in_waiting_keys(&alice.driver, &alice.net), async {
        answer.until_arrived().await;
        another_process_takes_over_while_asleep(&dir, &alice).await;
        answer.release();
    });

    assert!(matches!(taken, Err(CryptoError::Outrun)), "{taken:?}");
    assert_eq!(alice.room_key_count().await, 0);
}

/// Has every write to `table` of the crypto store in `dir` fail, as a full
/// disk would, or no longer.
fn writes_to(dir: &std::path::Path, table: &str, failing: bool) {
    let sql = match failing {
        true => format!(
            "CREATE TRIGGER failing_insert BEFORE INSERT ON {table}
             BEGIN SELECT RAISE(ABORT, 'the disk is full'); END;
             CREATE TRIGGER failing_update BEFORE UPDATE ON {table}
             BEGIN SELECT RAISE(ABORT, 'the disk is full'); END;"
        ),
        false => "DROP TRIGGER failing_insert; DROP TRIGGER failing_update;".to_owned(),
    };
    let connection = rusqlite::Connection::open(dir.join(meteor_crypto_store::DATABASE_NAME));
    let changed = connection.and_then(|connection| connection.execute_batch(&sql));
    assert!(changed.is_ok(), "{changed:?}");
}

/// The machine saves a new Olm session on its own the moment it decrypted
/// the pre-key message, along with the sender's device if it knows it, and
/// takes a failure of that save for a message it can't decrypt. Nothing of
/// the round may be saved then, the token least of all, so that the server
/// sends the message again.
async fn a_new_olm_session_whose_write_fails(table: &str, knowing_bob: bool) {
    let server = TestServer::start().await;
    let dir = crate::testing::scratch_dir("olm-session-write-fails");
    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    for device in [&alice, &bob] {
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
    }
    if knowing_bob {
        tracking_bob_up_to_date(&alice).await;
    }
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;
    let mut sync = alice.e2ee_sync().await;

    writes_to(&dir, table, true);
    let round = sync.round().await;
    assert!(matches!(round, Err(CryptoError::Unsaved(_))), "{round:?}");
    assert_eq!(alice.room_key_count().await, 0);
    assert_eq!(server.state().unacknowledged(ALICE, "ALICE"), 1);

    writes_to(&dir, table, false);
    let changes = applied(sync.round().await).await;
    assert_eq!(changes.room_keys.len(), 1);
    assert!(
        !changes
            .to_device_events
            .iter()
            .any(|event| matches!(event, ProcessedToDeviceEvent::UnableToDecrypt { .. })),
        "{:?}",
        changes.to_device_events
    );
    assert_eq!(alice.room_key_count().await, 1);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_new_olm_session_that_fails_to_be_written_is_taken_in_again() {
    a_new_olm_session_whose_write_fails("session", false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_sender_device_that_fails_to_be_written_with_a_new_olm_session_is_taken_in_again() {
    a_new_olm_session_whose_write_fails("device", true).await;
}
