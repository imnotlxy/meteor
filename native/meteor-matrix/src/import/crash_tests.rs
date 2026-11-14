//! Kills an import at every crash point it passes, and every passing of it,
//! and has the next start finish the job. What to kill is enumerated from a
//! dry run, so a new point is covered once an import reaches it.

use super::tests::{Fixture, database, import, must};
use crate::testing::{Share, nth_of};
use meteor_faults::POINTS;
use meteor_store::Store;
use std::{
    collections::BTreeMap,
    env, fs,
    os::unix::process::ExitStatusExt,
    path::Path,
    process::{Command, ExitStatus},
};

const DIR: &str = "METEOR_IMPORT_CRASH_DIR";
const SIGKILL: i32 = 9;

fn child(dir: &Path) -> Command {
    let mut child = Command::new(must(env::current_exe()));
    child
        .args([
            "--exact",
            "import::crash_tests::import_crash_workload",
            "--ignored",
            "--nocapture",
        ])
        .env(DIR, dir);
    child
}

async fn finished(command: Command) -> ExitStatus {
    let mut child = must(crate::testing::spawn(
        command,
        crate::testing::Streams::quiet(),
    ));
    must(must(
        tokio::task::spawn_blocking(move || child.wait()).await,
    ))
}

/// Runs in a process of its own, which may get killed on the way.
#[tokio::test(crate = "crate::testing::scoped")]
#[ignore = "started by the crash tests"]
async fn import_crash_workload() {
    let Ok(dir) = env::var(DIR) else {
        return;
    };
    let fixture = Fixture::at(dir.into());
    let (user_id, account) = fixture.first_account();
    import(&account, &user_id).await;
}

/// All there is to compare of a finished import.
async fn outcome(fixture: &Fixture) -> Vec<String> {
    let (_, account) = fixture.first_account();
    assert!(!matches!(super::is_pending(&account), Ok(true)));
    for store in [super::EVENT_CACHE_STORE, super::MEDIA_STORE] {
        assert!(
            !account.store().join(store).exists(),
            "{store} stayed behind"
        );
    }
    let store = must(Store::open(database(&account)).await);
    let summary = must(
        store
            .read(|tx| {
                let mut lines = Vec::new();
                for room in tx.rooms()? {
                    let chunks = tx.chunks(&room.room_id)?;
                    let mut events = 0;
                    for chunk in &chunks {
                        events += tx.chunk_events(&room.room_id, chunk.chunk_id)?.len();
                    }
                    lines.push(format!(
                        "{} {:?} {} chunks {} events unread {}",
                        room.room_id,
                        room.name,
                        chunks.len(),
                        events,
                        room.unread_messages
                    ));
                }
                let sends = tx.all_sends()?;
                lines.extend(sends.iter().map(|row| {
                    let kind = row.kind;
                    let txn = if kind == meteor_store::SendKind::Upload {
                        "upload"
                    } else {
                        row.txn_id.as_str()
                    };
                    format!("{txn} {kind:?} {} {:?}", row.seq, row.stage)
                }));
                Ok(lines)
            })
            .await,
    );
    must(store.close().await);
    summary
}

fn passings(trace: &Path) -> BTreeMap<String, usize> {
    let mut passings = BTreeMap::new();
    for line in must(fs::read_to_string(trace)).lines() {
        *passings.entry(line.to_owned()).or_default() += 1;
    }
    passings
}

/// Its share of the kills of an import: every passing of every point.
async fn every_kill_of_an_import(share: Share) {
    let clean = Fixture::copied("import-crash-clean");
    let trace = clean.root.join("trace");
    let mut dry_run = child(&clean.root);
    dry_run.env("METEOR_CRASH_TRACE", &trace);
    let status = finished(dry_run).await;
    assert!(status.success(), "{status}");
    let expected = outcome(&clean).await;
    assert!(!expected.is_empty());

    let reached = passings(&trace);
    let import_points = POINTS.iter().filter(|point| point.starts_with("import."));
    for point in import_points {
        assert!(reached.contains_key(*point), "nothing passes {point}");
    }
    let kills = reached
        .iter()
        .flat_map(|(point, count)| (1..=*count).map(move |passing| format!("{point}:{passing}")));
    let mut kills = share.of(kills).peekable();
    assert!(
        kills.peek().is_some(),
        "the import has no kill for this share"
    );
    for kill in kills {
        let fixture = Fixture::copied("import-crash");
        let root = fixture.root.clone();
        let (_, account) = fixture.first_account();
        let keys = must(fs::read(account.store().join("matrix-sdk-crypto.sqlite3")));

        let mut killed = child(&root);
        killed.env("METEOR_CRASH_AT", &kill);
        let status = finished(killed).await;
        assert_eq!(status.signal(), Some(SIGKILL), "{kill}: {status}");
        assert_eq!(
            must(fs::read(account.store().join("matrix-sdk-crypto.sqlite3"))),
            keys,
            "{kill}"
        );

        let status = finished(child(&root)).await;
        assert!(status.success(), "after {kill}: {status}");
        assert_eq!(outcome(&fixture).await, expected, "after {kill}");
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_import_survives_a_crash_at_every_point_1_of_3() {
    every_kill_of_an_import(nth_of(1, 3)).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_import_survives_a_crash_at_every_point_2_of_3() {
    every_kill_of_an_import(nth_of(2, 3)).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_import_survives_a_crash_at_every_point_3_of_3() {
    every_kill_of_an_import(nth_of(3, 3)).await;
}
