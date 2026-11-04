//! Moves the files of the single-account layout, where the stored session and
//! the SDK stores sat directly in the app data directory and the media cache
//! inside the store, into the layout of [`super::layout`].
//!
//! Temporary: delete this module, and its calls, before the first release
//! (tracked in #314). Nobody outside development builds has the old layout.
//!
//! The session and the store are one unit: a session restored with another
//! account's store, or a store deleted as a leftover of a logout, would lose
//! the account's keys. So a migration first writes down what it is about to
//! move in a record, and only removes the record once all of it has moved.
//! While the record exists nothing may restore, clean up or log in, and the
//! next attempt continues from it. Every step is a rename within the app data
//! directory, so a file is always in exactly one place. Without a record,
//! files at the target can't be shown to belong to the old ones: that is a
//! [`MigrationError::Conflict`], which leaves everything where it is.
//!
//! A notification process runs while the app starts and opens the files of
//! whichever layout it finds, so it holds [`layout::hold_layout`] from choosing
//! a directory until its client is closed, and a migration holds
//! [`layout::take_layout`]. That also leaves the old session lock unheld, as
//! only such a process uses it: the migration deletes it, and the account's
//! directory gets a new one on first use. The stored session itself moves as
//! it is, tokens it replaced included.

use super::layout::{
    self, AccountDir, DATA_DIR, DOOMED_DATA_DIR, SESSION_FILE, SESSION_LOCK_FILE, accounts_dir,
    media_cache_dir,
};
use serde::{Deserialize, Serialize};
use std::{
    fmt,
    fs::File,
    io::{self, Write},
    path::{Path, PathBuf},
};

/// The directory the account of the old layout moves to. Fixed, so that a
/// migration interrupted after its first step continues into the same one.
const MIGRATED_ACCOUNT_ID: &str = "migrated";
const OLD_MEDIA_CACHE_DIR: &str = "media-cache";
const RECORD_FILE: &str = "layout-migration.json";

#[derive(Debug)]
pub(in crate::client) enum MigrationError {
    Io(io::Error),
    /// The files found can't be shown to be one account's, so none of them
    /// may be used. Sorting them out takes a person.
    Conflict,
}

impl From<io::Error> for MigrationError {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

impl fmt::Display for MigrationError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(error) => {
                write!(formatter, "moving the stored account failed: {error}")
            }
            Self::Conflict => formatter.write_str(
                "the stored account can't be moved: its files conflict with an existing account",
            ),
        }
    }
}

/// What a migration set out to move.
#[derive(Clone, Copy, Serialize, Deserialize)]
struct MigrationRecord {
    store: bool,
    session: bool,
}

/// The files of the old layout and where they go.
struct Paths {
    old_store: PathBuf,
    old_session: PathBuf,
    old_session_lock: PathBuf,
    account: AccountDir,
    record: PathBuf,
}

impl Paths {
    fn of(app_dir: &Path) -> Self {
        Self {
            old_store: app_dir.join(DATA_DIR),
            old_session: app_dir.join(SESSION_FILE),
            old_session_lock: app_dir.join(SESSION_LOCK_FILE),
            account: AccountDir::at(accounts_dir(app_dir).join(MIGRATED_ACCOUNT_ID)),
            record: app_dir.join(RECORD_FILE),
        }
    }

    fn has_old_account(&self) -> bool {
        self.old_store.exists() || self.old_session.exists()
    }

    /// Whether moving the old files would put them next to an account that
    /// is already there.
    fn target_is_taken(&self, app_dir: &Path) -> bool {
        self.account.store().exists()
            || self.account.has_session()
            || layout::account_dirs(app_dir)
                .iter()
                .any(AccountDir::has_session)
    }
}

/// The account a push belongs to, see [`layout::account_for_push`]. Before
/// the app has moved the old layout, that is the old account, for a push that
/// names none: pushers only name accounts of the new layout. While a
/// migration is incomplete or conflicts, no account is safe to open. Call
/// under [`layout::hold_layout`].
pub(in crate::client) fn account_for_push(
    app_dir: &Path,
    account_id: Option<&str>,
) -> Option<AccountDir> {
    let paths = Paths::of(app_dir);
    if paths.record.exists() {
        return None;
    }
    if !paths.has_old_account() {
        return layout::account_for_push(app_dir, account_id);
    }
    let usable =
        account_id.is_none() && paths.old_session.exists() && !paths.target_is_taken(app_dir);
    usable.then(|| AccountDir::at(app_dir.to_path_buf()))
}

/// Finishes moving the old layout, if there is anything to move. Nothing may
/// touch the account directories until this has succeeded. Waits for
/// notification processes that hold the layout, but only while there is
/// something to migrate.
pub(in crate::client) fn migrate(app_dir: &Path) -> Result<(), MigrationError> {
    let paths = Paths::of(app_dir);
    let doomed_store = app_dir.join(DOOMED_DATA_DIR);
    if !paths.record.exists()
        && !paths.has_old_account()
        && !doomed_store.exists()
        && !paths.old_session_lock.exists()
    {
        return Ok(());
    }
    let _layout = layout::take_layout(app_dir)?;
    if let Some(record) = recorded_or_new(app_dir, &paths)? {
        move_account(app_dir, &paths, record)?;
    }
    remove_doomed_store(&doomed_store);
    remove_old_session_lock(&paths.old_session_lock);
    Ok(())
}

/// The migration to run: the interrupted one, or else a new one if there is
/// an old account, which is recorded before anything moves.
fn recorded_or_new(
    app_dir: &Path,
    paths: &Paths,
) -> Result<Option<MigrationRecord>, MigrationError> {
    match std::fs::read(&paths.record) {
        Ok(contents) => {
            return serde_json::from_slice(&contents)
                .map(Some)
                .map_err(|_| MigrationError::Conflict);
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    if !paths.has_old_account() {
        return Ok(None);
    }
    if paths.target_is_taken(app_dir) {
        return Err(MigrationError::Conflict);
    }
    let record = MigrationRecord {
        store: paths.old_store.exists(),
        session: paths.old_session.exists(),
    };
    write_record(&paths.record, record)?;
    Ok(Some(record))
}

/// Durable before the first rename: a target without a record is a conflict.
fn write_record(path: &Path, record: MigrationRecord) -> io::Result<()> {
    let temporary = path.with_extension("json.tmp");
    let mut file = File::create(&temporary)?;
    file.write_all(&serde_json::to_vec(&record)?)?;
    file.sync_all()?;
    std::fs::rename(&temporary, path)
}

fn move_account(
    app_dir: &Path,
    paths: &Paths,
    record: MigrationRecord,
) -> Result<(), MigrationError> {
    let store = (&paths.old_store, &paths.account.store(), record.store);
    let session = (
        &paths.old_session,
        &paths.account.session_file(),
        record.session,
    );
    let pending_store = is_pending(store.0, store.1, store.2)?;
    let pending_session = is_pending(session.0, session.1, session.2)?;

    // Before the store moves, since it lives inside the store.
    move_media_cache(
        &paths.old_store.join(OLD_MEDIA_CACHE_DIR),
        &media_cache_dir(app_dir),
    )?;
    std::fs::create_dir_all(paths.account.path())?;
    if pending_store {
        std::fs::rename(store.0, store.1)?;
    }
    if pending_session {
        std::fs::rename(session.0, session.1)?;
    }
    std::fs::remove_file(&paths.record)?;
    Ok(())
}

/// Whether a part of the account has yet to move. Anything but the part being
/// in exactly the one place the record allows means these are not the files
/// the migration set out to move.
fn is_pending(from: &Path, to: &Path, recorded: bool) -> Result<bool, MigrationError> {
    match (recorded, from.exists(), to.exists()) {
        (true, true, false) => Ok(true),
        (true, false, true) | (false, false, false) => Ok(false),
        _ => Err(MigrationError::Conflict),
    }
}

/// A store the old layout was deleting when the app stopped.
fn remove_doomed_store(path: &Path) {
    match std::fs::remove_dir_all(path) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => eprintln!("meteor: removing the old ended store failed: {error}"),
    }
}

/// Last, so that a migration that failed keeps it for the old session that is
/// still in use, and one that was interrupted removes it on the next start.
fn remove_old_session_lock(path: &Path) {
    if let Err(error) = std::fs::remove_file(path)
        && error.kind() != io::ErrorKind::NotFound
    {
        eprintln!("meteor: removing the old session lock failed: {error}");
    }
}

fn move_media_cache(from: &Path, to: &Path) -> io::Result<()> {
    if !from.exists() {
        return Ok(());
    }
    if to.exists() {
        return std::fs::remove_dir_all(from);
    }
    if let Some(parent) = to.parent() {
        std::fs::create_dir_all(parent)?;
    }
    std::fs::rename(from, to)
}

#[cfg(test)]
mod tests {
    use super::{MIGRATED_ACCOUNT_ID, MigrationError, RECORD_FILE, account_for_push, migrate};
    use crate::client::session::layout::{
        AccountDir, DATA_DIR, LAYOUT_LOCK_FILE, SESSION_FILE, SESSION_LOCK_FILE, account_dirs,
        hold_layout, main_account_dir, media_cache_dir,
    };
    use std::fs::{File, TryLockError};
    use std::path::{Path, PathBuf};

    fn scratch(name: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("meteor-migrate-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    fn write(path: &Path, contents: &str) {
        let written = path
            .parent()
            .map_or(Ok(()), std::fs::create_dir_all)
            .and_then(|()| std::fs::write(path, contents));
        assert!(written.is_ok(), "{written:?}");
    }

    fn read(path: &Path) -> Option<String> {
        std::fs::read_to_string(path).ok()
    }

    fn old_layout(app: &Path) {
        write(&app.join(SESSION_FILE), "session");
        write(
            &app.join(DATA_DIR).join("matrix-sdk-state.sqlite3"),
            "state",
        );
        write(
            &app.join(DATA_DIR)
                .join("media-cache")
                .join("ab")
                .join("file"),
            "media",
        );
        write(&app.join("settings.json"), "settings");
    }

    fn assert_migrated(app: &Path) {
        let account = AccountDir::at(app.join("accounts").join(MIGRATED_ACCOUNT_ID));
        assert_eq!(account_dirs(app), vec![account.clone()]);
        assert_eq!(main_account_dir(app), account);
        assert_eq!(read(&account.session_file()).as_deref(), Some("session"));
        assert_eq!(
            read(&account.store().join("matrix-sdk-state.sqlite3")).as_deref(),
            Some("state")
        );
        assert_eq!(
            read(&media_cache_dir(app).join("ab").join("file")).as_deref(),
            Some("media")
        );
        assert!(!account.store().join("media-cache").exists());
        assert!(!app.join(SESSION_FILE).exists());
        assert!(!app.join(DATA_DIR).exists());
        assert!(!app.join(RECORD_FILE).exists());
        assert_eq!(
            read(&app.join("settings.json")).as_deref(),
            Some("settings")
        );
    }

    #[test]
    fn the_old_layout_moves_into_an_account_directory() {
        let app = scratch("moves");
        old_layout(&app);
        assert!(migrate(&app).is_ok());
        assert_migrated(&app);
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn the_old_session_lock_does_not_outlive_the_migration() {
        let app = scratch("session-lock");
        old_layout(&app);
        write(&app.join(SESSION_LOCK_FILE), "");
        assert!(migrate(&app).is_ok());
        assert_migrated(&app);
        assert!(!app.join(SESSION_LOCK_FILE).exists());
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn an_old_session_lock_is_removed_after_the_account_it_guarded_is_gone() {
        let app = scratch("lone-session-lock");
        write(&app.join(SESSION_LOCK_FILE), "");
        assert!(migrate(&app).is_ok());
        assert!(!app.join(SESSION_LOCK_FILE).exists());
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn a_conflicting_migration_leaves_the_old_session_lock_in_place() {
        let app = scratch("conflict-session-lock");
        old_layout(&app);
        write(&app.join(SESSION_LOCK_FILE), "");
        let account = AccountDir::at(app.join("accounts").join(MIGRATED_ACCOUNT_ID));
        write(&account.session_file(), "foreign");
        assert!(matches!(migrate(&app), Err(MigrationError::Conflict)));
        assert!(app.join(SESSION_LOCK_FILE).exists());
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn migrating_again_changes_nothing() {
        let app = scratch("again");
        old_layout(&app);
        assert!(migrate(&app).is_ok());
        assert!(migrate(&app).is_ok());
        assert_migrated(&app);
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn an_interrupted_migration_finishes_on_the_next_start() {
        let app = scratch("interrupted");
        old_layout(&app);
        let account = app.join("accounts").join(MIGRATED_ACCOUNT_ID);
        // Stopped after the media cache and store moved, before the session.
        write(&app.join(RECORD_FILE), r#"{"store":true,"session":true}"#);
        assert!(std::fs::create_dir_all(&account).is_ok());
        assert!(
            std::fs::rename(
                app.join(DATA_DIR).join("media-cache"),
                media_cache_dir(&app)
            )
            .is_ok()
        );
        assert!(std::fs::rename(app.join(DATA_DIR), account.join(DATA_DIR)).is_ok());

        assert!(migrate(&app).is_ok());
        assert_migrated(&app);
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn a_new_layout_is_left_alone() {
        let app = scratch("new");
        let account = AccountDir::at(app.join("accounts").join("0123"));
        write(&account.session_file(), "session");
        write(&media_cache_dir(&app).join("file"), "media");

        assert!(migrate(&app).is_ok());
        assert_eq!(account_dirs(&app), vec![account.clone()]);
        assert_eq!(read(&account.session_file()).as_deref(), Some("session"));
        assert_eq!(
            read(&media_cache_dir(&app).join("file")).as_deref(),
            Some("media")
        );
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn a_stale_store_without_a_session_still_moves_to_be_cleaned_up_there() {
        let app = scratch("orphan");
        write(
            &app.join(DATA_DIR).join("matrix-sdk-state.sqlite3"),
            "state",
        );
        assert!(migrate(&app).is_ok());
        let account = AccountDir::at(app.join("accounts").join(MIGRATED_ACCOUNT_ID));
        assert!(account.store().exists());
        assert!(!account.has_session());
        assert!(!app.join(RECORD_FILE).exists());
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn a_failed_move_stays_recorded_and_finishes_on_the_next_attempt() {
        let app = scratch("failed");
        old_layout(&app);
        let account = app.join("accounts").join(MIGRATED_ACCOUNT_ID);
        write(&account, "a file where the directory goes");

        assert!(matches!(migrate(&app), Err(MigrationError::Io(_))));
        assert!(app.join(RECORD_FILE).exists());
        assert_eq!(account_for_push(&app, None), None);

        assert!(std::fs::remove_file(&account).is_ok());
        assert!(migrate(&app).is_ok());
        assert_migrated(&app);
        let _ = std::fs::remove_dir_all(&app);
    }

    fn assert_nothing_moved(app: &Path, target_file: &Path, contents: &str) {
        assert!(matches!(migrate(app), Err(MigrationError::Conflict)));
        assert_eq!(read(&app.join(SESSION_FILE)).as_deref(), Some("session"));
        assert!(app.join(DATA_DIR).join("media-cache").exists());
        assert_eq!(read(target_file).as_deref(), Some(contents));
        assert!(!app.join(RECORD_FILE).exists());
        assert_eq!(account_for_push(app, None), None);
    }

    #[test]
    fn a_foreign_store_at_the_target_keeps_the_session_from_moving() {
        let app = scratch("foreign-store");
        old_layout(&app);
        let account = AccountDir::at(app.join("accounts").join(MIGRATED_ACCOUNT_ID));
        let foreign = account.store().join("matrix-sdk-state.sqlite3");
        write(&foreign, "foreign");
        assert_nothing_moved(&app, &foreign, "foreign");
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn a_foreign_session_at_the_target_keeps_the_store_from_moving() {
        let app = scratch("foreign-session");
        old_layout(&app);
        let account = AccountDir::at(app.join("accounts").join(MIGRATED_ACCOUNT_ID));
        write(&account.session_file(), "foreign");
        assert_nothing_moved(&app, &account.session_file(), "foreign");
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn another_signed_in_account_keeps_the_old_one_from_moving() {
        let app = scratch("other-account");
        old_layout(&app);
        let other = AccountDir::at(app.join("accounts").join("0123"));
        write(&other.session_file(), "other");
        assert_nothing_moved(&app, &other.session_file(), "other");
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn a_recorded_part_that_is_in_neither_place_is_a_conflict() {
        let app = scratch("lost");
        write(&app.join(RECORD_FILE), r#"{"store":true,"session":true}"#);
        write(&app.join(SESSION_FILE), "session");
        assert!(matches!(migrate(&app), Err(MigrationError::Conflict)));
        assert_eq!(read(&app.join(SESSION_FILE)).as_deref(), Some("session"));
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn a_holder_of_the_layout_excludes_a_migration_but_not_another_holder() {
        let app = scratch("lock");
        let held = hold_layout(&app);
        assert!(held.is_ok(), "{held:?}");
        assert!(hold_layout(&app).is_ok());

        let lock = File::options().write(true).open(app.join(LAYOUT_LOCK_FILE));
        assert!(matches!(
            lock.map(|lock| lock.try_lock()),
            Ok(Err(TryLockError::WouldBlock))
        ));
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn a_migration_waits_for_the_holder_of_the_layout_and_the_holder_finds_the_new_place() {
        let app = scratch("wait");
        old_layout(&app);
        let held = hold_layout(&app);
        assert!(held.is_ok(), "{held:?}");
        assert_eq!(
            account_for_push(&app, None),
            Some(AccountDir::at(app.clone()))
        );

        let migrating = std::thread::spawn({
            let app = app.clone();
            move || migrate(&app).is_ok()
        });
        // Nothing moves until the holder lets go, however long that takes.
        assert_eq!(read(&app.join(SESSION_FILE)).as_deref(), Some("session"));
        drop(held);
        assert!(migrating.join().is_ok_and(|migrated| migrated));

        assert_migrated(&app);
        let moved = AccountDir::at(app.join("accounts").join(MIGRATED_ACCOUNT_ID));
        assert_eq!(account_for_push(&app, None), Some(moved.clone()));
        assert_eq!(
            account_for_push(&app, Some(MIGRATED_ACCOUNT_ID)),
            Some(moved)
        );
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn a_push_naming_an_account_never_opens_the_old_layout() {
        let app = scratch("named");
        old_layout(&app);
        assert_eq!(account_for_push(&app, Some("0123")), None);
        let _ = std::fs::remove_dir_all(&app);
    }
}
