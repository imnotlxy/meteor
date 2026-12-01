//! Commits of a lease are not synced, see `try_take_leased_lock`. What that
//! leaves after a power cut is played through here: the files as some later
//! moment found them, with the log cut off wherever the last sync left it.

use crate::{
    Clock, DATABASE_NAME, LOCK_KEY, OlmStore, StoreError, WriteCost,
    connections::{Commit, Connections},
};
use matrix_sdk_crypto::store::CryptoStore;
use meteor_net::testing::{ScratchDir, scratch_dir};
use rusqlite::Connection;
use std::{
    error::Error,
    fs,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};

type TestResult = Result<(), Box<dyn Error>>;

const LEASE_MS: u32 = 500;
const KEPT: &str = "kept";
const LOG_HEADER: u64 = 32;
const FRAME_HEADER: u64 = 24;

#[derive(Debug)]
struct SetClock(AtomicU64);

impl SetClock {
    fn new() -> Arc<Self> {
        Self::at(1_700_000_000_000)
    }

    fn at(time: u64) -> Arc<Self> {
        Arc::new(Self(AtomicU64::new(time)))
    }

    fn passes(&self, milliseconds: u64) {
        self.0.fetch_add(milliseconds, Ordering::SeqCst);
    }
}

impl Clock for SetClock {
    fn wall(&self) -> u64 {
        self.0.load(Ordering::SeqCst)
    }

    fn uptime(&self) -> u64 {
        self.0.load(Ordering::SeqCst)
    }
}

async fn opened(dir: &Path, holder: &str, clock: &Arc<SetClock>) -> Result<OlmStore, StoreError> {
    OlmStore::open_with_clock(dir, holder, clock.clone()).await
}

/// Takes or renews the lease on the store as `holder`, which has to get it.
async fn leased(store: &OlmStore, holder: &str) -> Result<u64, Box<dyn Error>> {
    let generation = store
        .try_take_leased_lock(LEASE_MS, LOCK_KEY, holder)
        .await?
        .ok_or("the lease is with another holder")?;
    store.fence().lease_taken(generation);
    Ok(generation)
}

fn cost_of(after: WriteCost, before: WriteCost) -> (u64, u64, u64) {
    let cost = after - before;
    (cost.lease_commits, cost.data_commits, cost.synced_commits)
}

#[tokio::test]
async fn only_what_is_not_a_lease_syncs_the_log() -> TestResult {
    let dir = scratch_dir("lease-commits-unsynced");
    let clock = SetClock::new();
    let store = opened(&dir, "main", &clock).await?;

    let before = store.write_cost();
    leased(&store, "main").await?;
    leased(&store, "main").await?;
    assert_eq!(cost_of(store.write_cost(), before), (2, 0, 0));

    let before = store.write_cost();
    store.set_custom_value(KEPT, vec![1]).await?;
    assert_eq!(cost_of(store.write_cost(), before), (0, 1, 1));

    let before = store.write_cost();
    leased(&store, "main").await?;
    store.lease_hold().keep().await?;
    store.lease_hold().end().await?;
    store.lease_hold().give_up_lease(LOCK_KEY).await?;
    assert_eq!(cost_of(store.write_cost(), before), (2, 2, 2));

    let before = store.write_cost();
    leased(&store, "main").await?;
    store.set_custom_value(KEPT, vec![2]).await?;
    assert_eq!(cost_of(store.write_cost(), before), (1, 1, 1));
    assert_eq!(store.write_cost().synced_lease_commits, 0);
    Ok(())
}

/// The level is set before the transaction starts, so one that fails leaves
/// the connection at its level, which the next transaction must not inherit.
#[tokio::test]
async fn a_write_after_a_lease_transaction_that_failed_syncs_the_log() -> TestResult {
    let dir = scratch_dir("failed-lease-commit");
    let connections = Connections::open(dir.join("database")).await?;
    connections
        .write(Commit::Synced, |transaction| {
            Ok(transaction.execute_batch("CREATE TABLE written (value INTEGER)")?)
        })
        .await?;

    let failed = connections
        .write(Commit::Unsynced, |_| Err::<(), _>(StoreError::Closed))
        .await;
    assert!(failed.is_err());
    let before = connections.write_cost();
    connections
        .write(Commit::Synced, |transaction| {
            transaction.execute("INSERT INTO written VALUES (1)", ())?;
            Ok(())
        })
        .await?;

    assert_eq!(cost_of(connections.write_cost(), before), (0, 1, 1));
    Ok(())
}

/// Holder, generation and expiration of the lease in the file.
type Lease = (String, u64, u64);

fn lease_in(dir: &Path) -> rusqlite::Result<Lease> {
    Connection::open(dir.join(DATABASE_NAME))?.query_row(
        "SELECT holder, generation, expiration FROM lease_locks WHERE key = ?1",
        [LOCK_KEY],
        |row| {
            // The SDK made the column one of reals.
            let expiration: f64 = row.get(2)?;
            Ok((row.get(0)?, row.get(1)?, expiration as u64))
        },
    )
}

fn log_of(dir: &Path) -> std::path::PathBuf {
    dir.join(format!("{DATABASE_NAME}-wal"))
}

/// The lease after each of its commits, and how long the log was by then.
struct Told {
    dir: ScratchDir,
    clock: Arc<SetClock>,
    /// As of the last commit that synced the log, and then after every
    /// commit of a lease that followed, none of which did.
    moments: Vec<(u64, Lease)>,
}

impl Told {
    fn moment(dir: &Path) -> Result<(u64, Lease), Box<dyn Error>> {
        Ok((fs::metadata(log_of(dir))?.len(), lease_in(dir)?))
    }

    /// A store that was written to under a lease, and then saw the lease
    /// renewed, given up and taken by one process after the other, with
    /// nothing else written.
    async fn new() -> Result<(Self, OlmStore, OlmStore), Box<dyn Error>> {
        let dir = scratch_dir("leases-told");
        let clock = SetClock::new();
        let main = opened(&dir, "main", &clock).await?;
        let push = opened(&dir, "push", &clock).await?;
        leased(&main, "main").await?;
        main.set_custom_value(KEPT, vec![1]).await?;
        let mut moments = vec![Self::moment(&dir)?];
        let synced_before = main.write_cost().synced_commits + push.write_cost().synced_commits;

        clock.passes(100);
        leased(&main, "main").await?;
        moments.push(Self::moment(&dir)?);
        main.lease_hold().give_up_lease(LOCK_KEY).await?;
        moments.push(Self::moment(&dir)?);
        leased(&push, "push").await?;
        moments.push(Self::moment(&dir)?);
        clock.passes(100);
        leased(&push, "push").await?;
        moments.push(Self::moment(&dir)?);
        push.lease_hold().give_up_lease(LOCK_KEY).await?;
        moments.push(Self::moment(&dir)?);
        leased(&main, "main").await?;
        moments.push(Self::moment(&dir)?);

        let synced = main.write_cost().synced_commits + push.write_cost().synced_commits;
        assert_eq!(synced, synced_before, "the log was synced in between");
        let lengths: Vec<u64> = moments.iter().map(|(length, _)| *length).collect();
        assert!(lengths.is_sorted_by(|earlier, later| earlier < later));
        let told = Self {
            dir,
            clock,
            moments,
        };
        Ok((told, main, push))
    }

    /// The files as a power cut could leave them: the database as it is,
    /// which nothing wrote to since, and of the log what `log` makes of it.
    fn after_a_power_cut(
        &self,
        log: impl FnOnce(&mut Vec<u8>),
    ) -> Result<ScratchDir, Box<dyn Error>> {
        let cut = scratch_dir("leases-after-a-power-cut");
        fs::copy(self.dir.join(DATABASE_NAME), cut.join(DATABASE_NAME))?;
        let mut bytes = fs::read(log_of(&self.dir))?;
        log(&mut bytes);
        fs::write(log_of(&cut), bytes)?;
        Ok(cut)
    }

    /// What the processes find when they start again on `cut`, none of them
    /// knowing anything of before: the store as of `moment`, with everything
    /// that was written under a lease, and a lease that whoever it does not
    /// name gets once it ran out, as after a holder that was killed.
    async fn starts_again_as_of(&self, cut: &Path, moment: usize) -> TestResult {
        let lease = lease_in(cut)?;
        assert_eq!(lease, self.moments[moment].1);
        let integrity: String = Connection::open(cut.join(DATABASE_NAME))?.query_row(
            "PRAGMA integrity_check",
            (),
            |row| row.get(0),
        )?;
        assert_eq!(integrity, "ok");
        let (holder, generation, expiration) = lease;

        let clock = SetClock::at(self.clock.wall());
        let main = opened(cut, "main", &clock).await?;
        let push = opened(cut, "push", &clock).await?;
        assert_eq!(main.get_custom_value(KEPT).await?, Some(vec![1]));
        let (named, name, other, other_name) = match holder.as_str() {
            "main" => (&main, "main", &push, "push"),
            _ => (&push, "push", &main, "main"),
        };
        if expiration > clock.wall() {
            let early = other
                .try_take_leased_lock(LEASE_MS, LOCK_KEY, other_name)
                .await?;
            assert_eq!(early, None);
            clock.passes(expiration - clock.wall());
        }
        assert_eq!(leased(other, other_name).await?, generation + 1);
        other.set_custom_value("after", vec![2]).await?;

        let late = named.try_take_leased_lock(LEASE_MS, LOCK_KEY, name).await?;
        assert_eq!(late, None);
        let written = named.set_custom_value("after", vec![3]).await;
        assert!(
            matches!(written, Err(StoreError::LeaseNotTaken)),
            "{written:?}"
        );
        assert_eq!(named.get_custom_value("after").await?, Some(vec![2]));
        main.close().await?;
        push.close().await?;
        Ok(())
    }
}

/// The log is only ever cut after the last commit that synced it, which is
/// the last write of anything but a lease. So what a power cut takes back is
/// leases, the newest first.
#[tokio::test]
async fn a_power_cut_takes_back_leases_from_the_newest_on_and_nothing_else() -> TestResult {
    let (told, _main, _push) = Told::new().await?;

    for (moment, (length, _)) in told.moments.iter().enumerate() {
        let cut =
            told.after_a_power_cut(|log| log.truncate(usize::try_from(*length).unwrap_or(0)))?;
        told.starts_again_as_of(&cut, moment).await?;
    }
    Ok(())
}

/// A commit whose frame reached the disk in part is no commit.
#[tokio::test]
async fn a_lease_commit_cut_off_half_way_counts_as_not_made() -> TestResult {
    let (told, _main, _push) = Told::new().await?;

    for moment in 0..told.moments.len() - 1 {
        let (length, next) = (told.moments[moment].0, told.moments[moment + 1].0);
        let half_way = usize::try_from(length + (next - length) / 2)?;
        let cut = told.after_a_power_cut(|log| log.truncate(half_way))?;
        told.starts_again_as_of(&cut, moment).await?;
    }
    Ok(())
}

/// Nothing says in which order what was not synced reaches the disk. SQLite
/// reads the log up to the first frame that is not as it was written, so
/// commits past a hole count for nothing, and the leases a store starts again
/// with are still those of one moment.
#[tokio::test]
async fn lease_commits_that_reached_the_disk_past_one_that_did_not_are_gone_too() -> TestResult {
    let (told, _main, _push) = Told::new().await?;

    for moment in 0..told.moments.len() - 1 {
        let (length, next) = (told.moments[moment].0, told.moments[moment + 1].0);
        assert!(next - length > FRAME_HEADER && length >= LOG_HEADER);
        let lost = usize::try_from(length)?..usize::try_from(next)?;
        let cut = told.after_a_power_cut(|log| log[lost].fill(0))?;
        told.starts_again_as_of(&cut, moment).await?;
    }
    Ok(())
}
