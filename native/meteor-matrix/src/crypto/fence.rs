//! What keeps a process that lost the lease from writing to the crypto store.
//!
//! A lease lapses when its holder stops renewing, which a suspended process
//! can't notice: it wakes up with guards that look valid and a machine older
//! than the store. Looking at the lease before saving leaves the moment
//! between the look and the commit, in which it can be suspended all the same.
//! So the look is part of the commit: every connection of this process to a
//! fenced store gets a commit hook, which runs with SQLite's write lock held
//! and turns the transaction into a rollback unless the lease row still names
//! the turn this process took. Nobody can take the lease between the hook and
//! the commit, as that takes the same write lock. `matrix-sdk-sqlite` doesn't
//! hand out its connections, so they are reached through SQLite's list of
//! things to run on every connection that opens.
//!
//! Olm changes and the to-device token are one `save_changes`, so a refused
//! commit loses neither alone. The machine that made them is ahead of the
//! store by then, and only goes on after [`Fence::begin_turn`] replaced it.

use super::driver::LOCK_KEY;
use rusqlite::{
    Connection, OpenFlags, OptionalExtension, auto_extension::register_auto_extension, ffi,
};
use std::{
    collections::HashMap,
    ffi::{CStr, c_char, c_int, c_void},
    fs, io,
    path::{Path, PathBuf},
    sync::{
        Arc, LazyLock, Mutex, MutexGuard, Once, PoisonError,
        atomic::{AtomicBool, Ordering},
    },
};

const DATABASE_NAME: &str = "matrix-sdk-crypto.sqlite3";
const LEASE_TABLE: &CStr = c"lease_locks";
const WATCH_DATA: &CStr = c"meteor-crypto-fence";

static FENCES: LazyLock<Mutex<HashMap<PathBuf, Arc<Fence>>>> = LazyLock::new(Mutex::default);
static INSTALL: Once = Once::new();

fn fences() -> MutexGuard<'static, HashMap<PathBuf, Arc<Fence>>> {
    FENCES.lock().unwrap_or_else(PoisonError::into_inner)
}

/// One lease taken under a holder's name, as the store numbers them.
#[derive(Debug)]
struct Turn {
    holder: String,
    generation: u64,
    /// The store moved on from what this holder's machine knows.
    lost: bool,
}

/// The turns this process took on one crypto store. It is one turn outside of
/// tests, which also run the processes of an account side by side in one.
#[derive(Debug)]
pub(super) struct Fence {
    database: PathBuf,
    turns: Mutex<Vec<Turn>>,
}

impl Fence {
    /// The fence of the store in `dir`, to be asked for before the store
    /// opens: connections only get it from then on.
    pub(super) fn of(dir: &Path) -> io::Result<Arc<Self>> {
        fs::create_dir_all(dir)?;
        INSTALL.call_once(|| {
            // SAFETY: `watch_connection` has the signature SQLite calls it
            // with, and neither closes the connection nor changes this list.
            if unsafe { register_auto_extension(watch_connection) }.is_err() {
                eprintln!("meteor: the crypto store goes without its fence");
            }
        });
        let dir = dir.canonicalize()?;
        let mut fences = fences();
        let fence = fences.entry(dir.clone()).or_insert_with(|| {
            Arc::new(Self {
                database: dir.join(DATABASE_NAME),
                turns: Mutex::default(),
            })
        });
        Ok(fence.clone())
    }

    fn turns(&self) -> MutexGuard<'_, Vec<Turn>> {
        self.turns.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The lease is `holder`'s under `generation`. A lease can also come back
    /// to a renewal after a gap, with the store changed in between and old
    /// guards still around, which is why this alone settles nothing.
    pub(super) fn lease_taken(&self, holder: &str, generation: u64) {
        let mut turns = self.turns();
        match turns.iter_mut().find(|turn| turn.holder == holder) {
            Some(turn) => {
                turn.lost |= turn.generation != generation;
                turn.generation = generation;
            }
            None => turns.push(Turn {
                holder: holder.to_owned(),
                generation,
                lost: false,
            }),
        }
    }

    /// Someone else has the lease, which is how a renewal hears it lost it.
    pub(super) fn lease_refused(&self, holder: &str) {
        if let Some(turn) = self.turns().iter_mut().find(|turn| turn.holder == holder) {
            turn.lost = true;
        }
    }

    pub(super) fn is_lost(&self, holder: &str) -> bool {
        self.turns()
            .iter()
            .any(|turn| turn.holder == holder && turn.lost)
    }

    /// To be called with the lease just taken and no guard left of an earlier
    /// turn. `true` if the machine has to be replaced before anything else.
    pub(super) fn begin_turn(&self, holder: &str) -> bool {
        self.turns()
            .iter_mut()
            .find(|turn| turn.holder == holder)
            .is_some_and(|turn| std::mem::take(&mut turn.lost))
    }

    /// `holder` is done with the store and what it knew of it.
    pub(super) fn forget(&self, holder: &str) {
        self.turns().retain(|turn| turn.holder != holder);
    }

    /// A process that took no lease claims nothing, like one opening a store
    /// or a reader. What can't be read counts against the commit.
    fn allows_commit(&self) -> bool {
        let mut turns = self.turns();
        if turns.is_empty() {
            return true;
        }
        let current = lease_row(&self.database).unwrap_or_else(|error| {
            eprintln!("meteor: reading the crypto lease failed: {error}");
            None
        });
        let allowed = turns.iter().any(|turn| {
            !turn.lost
                && current.as_ref().is_some_and(|(holder, generation)| {
                    *holder == turn.holder && *generation == turn.generation
                })
        });
        if !allowed {
            for turn in turns.iter_mut() {
                turn.lost = true;
            }
        }
        allowed
    }
}

/// Reads on a connection of its own: the one committing can't run a statement
/// in its hook. It sees what the last commit left, and nothing can commit
/// while the hook runs.
fn lease_row(database: &Path) -> rusqlite::Result<Option<(String, u64)>> {
    let connection = Connection::open_with_flags(database, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    connection
        .query_row(
            "SELECT holder, generation FROM lease_locks WHERE key = ?1",
            [LOCK_KEY],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
}

fn fence_of_database(database: &Path) -> Option<Arc<Fence>> {
    if database.file_name()?.to_str()? != DATABASE_NAME {
        return None;
    }
    let dir = database.parent()?.canonicalize().ok()?;
    fences().get(&dir).cloned()
}

/// What the hooks of one connection share. `DELETE` without a `WHERE` would
/// not show here, and tables without row ids neither: the store has neither.
struct Watch {
    fence: Arc<Fence>,
    /// The open transaction changed more than the lease, which is free to
    /// change: it is what a process that lost its turn needs to get a new one.
    wrote: AtomicBool,
}

/// # Safety
/// For SQLite to call, with a connection that is being opened.
unsafe extern "C" fn watch_connection(
    db: *mut ffi::sqlite3,
    _error: *mut *mut c_char,
    _api: *const ffi::sqlite3_api_routines,
) -> c_int {
    // SAFETY: `db` is a valid connection, "main" its only database so far, and
    // what comes back is a string that lives as long as the connection.
    let name = unsafe { ffi::sqlite3_db_filename(db, c"main".as_ptr()) };
    if name.is_null() {
        return ffi::SQLITE_OK;
    }
    // SAFETY: as above.
    let name = unsafe { CStr::from_ptr(name) };
    let Some(fence) = name
        .to_str()
        .ok()
        .and_then(|name| fence_of_database(Path::new(name)))
    else {
        return ffi::SQLITE_OK;
    };
    let watch = Box::into_raw(Box::new(Watch {
        fence,
        wrote: AtomicBool::new(false),
    }));
    // SAFETY: `watch` outlives every hook, being the connection's client data
    // that `free_watch` frees when the connection closes.
    unsafe {
        ffi::sqlite3_set_clientdata(db, WATCH_DATA.as_ptr(), watch.cast(), Some(free_watch));
        ffi::sqlite3_update_hook(db, Some(on_update), watch.cast());
        ffi::sqlite3_commit_hook(db, Some(on_commit), watch.cast());
        ffi::sqlite3_rollback_hook(db, Some(on_rollback), watch.cast());
    }
    ffi::SQLITE_OK
}

/// # Safety
/// `watch` comes from [`watch_connection`], and nothing uses it after this.
unsafe extern "C" fn free_watch(watch: *mut c_void) {
    // SAFETY: made by `Box::into_raw`, and SQLite calls this once.
    drop(unsafe { Box::from_raw(watch.cast::<Watch>()) });
}

/// # Safety
/// `watch` comes from [`watch_connection`], `table` is a string.
unsafe extern "C" fn on_update(
    watch: *mut c_void,
    _operation: c_int,
    _database: *const c_char,
    table: *const c_char,
    _row: ffi::sqlite3_int64,
) {
    // SAFETY: SQLite passes the table's name, and `watch` lives on.
    let (watch, table) = unsafe { (&*watch.cast::<Watch>(), CStr::from_ptr(table)) };
    if table != LEASE_TABLE {
        watch.wrote.store(true, Ordering::Relaxed);
    }
}

/// # Safety
/// `watch` comes from [`watch_connection`].
unsafe extern "C" fn on_commit(watch: *mut c_void) -> c_int {
    // SAFETY: the connection that is committing keeps it alive.
    let watch = unsafe { &*watch.cast::<Watch>() };
    let refused = watch.wrote.swap(false, Ordering::Relaxed) && !watch.fence.allows_commit();
    c_int::from(refused)
}

/// # Safety
/// `watch` comes from [`watch_connection`].
unsafe extern "C" fn on_rollback(watch: *mut c_void) {
    // SAFETY: the connection that is rolling back keeps it alive.
    unsafe { &*watch.cast::<Watch>() }
        .wrote
        .store(false, Ordering::Relaxed);
}

#[cfg(test)]
mod tests {
    use super::Fence;
    use crate::testing::scratch_dir;

    #[test]
    fn a_lease_that_came_back_in_another_generation_was_lost_in_between() {
        let dir = scratch_dir("fence-gap");
        let fence = Fence::of(&dir);
        let fence = fence.unwrap_or_else(|error| panic!("{error}"));
        fence.lease_taken("holder", 1);
        assert!(!fence.is_lost("holder"));

        fence.lease_taken("holder", 2);

        assert!(fence.is_lost("holder"));
        assert!(fence.begin_turn("holder"));
        assert!(!fence.is_lost("holder"));
        assert!(!fence.begin_turn("holder"));
    }

    #[test]
    fn a_renewal_in_the_same_generation_loses_nothing() {
        let dir = scratch_dir("fence-renewal");
        let fence = Fence::of(&dir);
        let fence = fence.unwrap_or_else(|error| panic!("{error}"));
        fence.lease_taken("holder", 1);

        fence.lease_taken("holder", 1);

        assert!(!fence.is_lost("holder"));
    }

    #[test]
    fn a_refused_renewal_is_lost_for_that_holder_alone() {
        let dir = scratch_dir("fence-refused");
        let fence = Fence::of(&dir);
        let fence = fence.unwrap_or_else(|error| panic!("{error}"));
        fence.lease_taken("holder", 1);
        fence.lease_taken("other", 1);

        fence.lease_refused("holder");

        assert!(fence.is_lost("holder"));
        assert!(!fence.is_lost("other"));
    }
}
