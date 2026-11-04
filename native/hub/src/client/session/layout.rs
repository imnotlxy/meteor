//! Where Meteor keeps its files, under the app data directory Dart chose:
//!
//! ```text
//! <app data>/
//!   accounts/<id>/            one directory per account, see AccountDir
//!     meteor_session.json     the stored session (tokens, homeserver)
//!     meteor_session.lock     held across every update of the stored session
//!     data/                   the SDK stores: state (drafts included), crypto
//!                             and event cache
//!     data.removing/          a store on its way out
//!   layout.lock               see hold_layout
//!   media-cache/              plain copies of media for the players; shared by
//!                             content, so every account can use them
//!   transfers/                partial downloads, notification_avatars/ and
//!                             Dart's settings: the device's, not an account's
//! ```
//!
//! An account directory is named by an opaque id chosen when its login
//! starts, since the account is only known once the login succeeds. For now
//! there is at most one: every login first removes the previous account.
//!
//! Two kinds of file lock guard these files. A process that needs both takes
//! the layout lock first, and nothing waits for the layout lock while holding
//! a session lock, so neither can deadlock the other.

use std::{
    fs::File,
    io,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

const ACCOUNTS_DIR: &str = "accounts";
const MEDIA_CACHE_DIR: &str = "media-cache";
pub(in crate::client) const LAYOUT_LOCK_FILE: &str = "layout.lock";
pub(in crate::client) const SESSION_FILE: &str = "meteor_session.json";
pub(in crate::client) const SESSION_LOCK_FILE: &str = "meteor_session.lock";
pub(in crate::client) const DATA_DIR: &str = "data";
pub(in crate::client) const DOOMED_DATA_DIR: &str = "data.removing";

/// The directory of one account: its stored session and its SDK stores.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(in crate::client) struct AccountDir(PathBuf);

impl AccountDir {
    pub(in crate::client) fn at(path: PathBuf) -> Self {
        Self(path)
    }

    pub(in crate::client) fn path(&self) -> &Path {
        &self.0
    }

    /// The opaque name of the account's directory, also what push data
    /// carries to find the account again.
    pub(in crate::client) fn id(&self) -> Option<&str> {
        self.0.file_name()?.to_str()
    }

    pub(in crate::client) fn session_file(&self) -> PathBuf {
        self.0.join(SESSION_FILE)
    }

    pub(in crate::client) fn session_lock_file(&self) -> PathBuf {
        self.0.join(SESSION_LOCK_FILE)
    }

    pub(in crate::client) fn store(&self) -> PathBuf {
        self.0.join(DATA_DIR)
    }

    pub(in crate::client) fn has_session(&self) -> bool {
        self.session_file().is_file()
    }

    /// The app data directory of this account, `None` for a directory outside
    /// the layout, which is what tests pass.
    pub(in crate::client) fn app_dir(&self) -> Option<&Path> {
        let accounts = self.0.parent()?;
        let app_dir = accounts.parent()?;
        (accounts == accounts_dir(app_dir)).then_some(app_dir)
    }
}

pub(in crate::client) fn accounts_dir(app_dir: &Path) -> PathBuf {
    app_dir.join(ACCOUNTS_DIR)
}

pub(in crate::client) fn media_cache_dir(app_dir: &Path) -> PathBuf {
    app_dir.join(MEDIA_CACHE_DIR)
}

/// Every account directory, those with a stored session first, then by name
/// so that the choice among several is stable.
pub(in crate::client) fn account_dirs(app_dir: &Path) -> Vec<AccountDir> {
    let Ok(entries) = std::fs::read_dir(accounts_dir(app_dir)) else {
        return Vec::new();
    };
    let mut dirs: Vec<AccountDir> = entries
        .filter_map(Result::ok)
        .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_dir()))
        .map(|entry| AccountDir(entry.path()))
        .collect();
    dirs.sort_by(|a, b| (!a.has_session(), &a.0).cmp(&(!b.has_session(), &b.0)));
    dirs
}

/// The directory of the one account the app runs, created on first use.
pub(in crate::client) fn main_account_dir(app_dir: &Path) -> AccountDir {
    account_dirs(app_dir)
        .into_iter()
        .next()
        .unwrap_or_else(|| AccountDir(accounts_dir(app_dir).join(new_account_id())))
}

/// The account a push for this device belongs to: the one `account_id`
/// names, which must exist, as a push for an account signed out since must
/// not be shown as another's. A push naming none, from a pusher registered
/// before pushes named accounts or a gateway that drops the name, can only be
/// told apart while there is exactly one account signed in.
pub(in crate::client) fn account_for_push(
    app_dir: &Path,
    account_id: Option<&str>,
) -> Option<AccountDir> {
    let mut signed_in = account_dirs(app_dir)
        .into_iter()
        .filter(AccountDir::has_session);
    if let Some(account_id) = account_id {
        return signed_in.find(|dir| dir.id() == Some(account_id));
    }
    let only = signed_in.next()?;
    signed_in.next().is_none().then_some(only)
}

/// Keeps account directories from being moved or removed until dropped. A
/// notification process opens the files of the directory it chose, so it holds
/// this from choosing one until its client is closed. Blocks while a holder of
/// [`take_layout`] works.
pub(in crate::client) fn hold_layout(app_dir: &Path) -> io::Result<File> {
    let lock = open_layout_lock(app_dir)?;
    lock.lock_shared()?;
    Ok(lock)
}

/// Waits for every holder of [`hold_layout`] and keeps new ones out until
/// dropped, which also means nobody but this process holds a session lock.
pub(in crate::client) fn take_layout(app_dir: &Path) -> io::Result<File> {
    let lock = open_layout_lock(app_dir)?;
    lock.lock()?;
    Ok(lock)
}

fn open_layout_lock(app_dir: &Path) -> io::Result<File> {
    std::fs::create_dir_all(app_dir)?;
    File::options()
        .create(true)
        .truncate(false)
        .write(true)
        .open(app_dir.join(LAYOUT_LOCK_FILE))
}

/// Unique enough to never meet another account's directory: the time down to
/// the nanosecond and the process, hashed so the name says nothing.
fn new_account_id() -> String {
    use sha2::{Digest, Sha256};
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_nanos());
    let digest = Sha256::digest(format!("{nanos}:{}", std::process::id()));
    digest[..8]
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// Removes `dir` if it is an account directory nothing but its session lock
/// is left in. The lock file has to go too, or the next login would reuse the
/// directory and pushes for the signed-out account would find the new one.
/// Call under [`take_layout`], so that nobody can hold that lock.
pub(in crate::client) fn remove_if_empty(dir: &AccountDir) {
    if dir.has_session() {
        return;
    }
    if let Err(error) = std::fs::remove_file(dir.session_lock_file())
        && error.kind() != io::ErrorKind::NotFound
    {
        eprintln!("meteor: removing the session lock file failed: {error}");
    }
    match std::fs::remove_dir(dir.path()) {
        Ok(()) => {}
        Err(error)
            if matches!(
                error.kind(),
                io::ErrorKind::NotFound | io::ErrorKind::DirectoryNotEmpty
            ) => {}
        Err(error) => eprintln!(
            "meteor: removing the account directory {} failed: {error}",
            dir.path().display()
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::{
        AccountDir, SESSION_FILE, SESSION_LOCK_FILE, account_dirs, account_for_push,
        main_account_dir, remove_if_empty,
    };
    use std::path::{Path, PathBuf};

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("meteor-layout-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    fn signed_in(dir: &Path) {
        let created = std::fs::create_dir_all(dir)
            .and_then(|()| std::fs::write(dir.join(SESSION_FILE), "{}"));
        assert!(created.is_ok(), "{created:?}");
    }

    #[test]
    fn the_main_account_is_the_signed_in_one_or_a_new_one() {
        let app = scratch("main");
        let fresh = main_account_dir(&app);
        assert_eq!(fresh.path().parent(), Some(app.join("accounts").as_path()));
        assert!(account_dirs(&app).is_empty());

        let leftover = app.join("accounts").join("0-leftover");
        assert!(std::fs::create_dir_all(&leftover).is_ok());
        let account = app.join("accounts").join("1-account");
        signed_in(&account);

        assert_eq!(main_account_dir(&app), AccountDir::at(account));
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn a_push_finds_the_named_account_or_the_only_signed_in_one() {
        let app = scratch("push");
        assert_eq!(account_for_push(&app, None), None);

        let first = app.join("accounts").join("a");
        signed_in(&first);
        assert_eq!(
            account_for_push(&app, None),
            Some(AccountDir::at(first.clone()))
        );
        assert_eq!(account_for_push(&app, Some("gone")), None);

        let second = app.join("accounts").join("b");
        signed_in(&second);
        assert_eq!(account_for_push(&app, None), None);
        assert_eq!(
            account_for_push(&app, Some("b")),
            Some(AccountDir::at(second))
        );
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn only_a_directory_within_the_layout_knows_its_app_directory() {
        let app = scratch("app-dir");
        let account = AccountDir::at(app.join("accounts").join("a"));
        assert_eq!(account.app_dir(), Some(app.as_path()));
        assert_eq!(AccountDir::at(app.join("bare")).app_dir(), None);
    }

    #[test]
    fn an_account_directory_goes_with_its_session_lock_but_not_with_its_session() {
        let app = scratch("remove");
        let signed_out = app.join("accounts").join("a");
        let signed_in_dir = app.join("accounts").join("b");
        signed_in(&signed_in_dir);
        let created = std::fs::create_dir_all(&signed_out)
            .and_then(|()| std::fs::write(signed_out.join(SESSION_LOCK_FILE), ""))
            .and_then(|()| std::fs::write(signed_in_dir.join(SESSION_LOCK_FILE), ""));
        assert!(created.is_ok(), "{created:?}");

        remove_if_empty(&AccountDir::at(signed_out.clone()));
        remove_if_empty(&AccountDir::at(signed_in_dir.clone()));

        assert!(!signed_out.exists());
        assert!(signed_in_dir.join(SESSION_LOCK_FILE).exists());
        let _ = std::fs::remove_dir_all(&app);
    }

    #[test]
    fn a_push_never_finds_a_directory_without_a_session() {
        let app = scratch("push-signed-out");
        assert!(std::fs::create_dir_all(app.join("accounts").join("a")).is_ok());
        assert_eq!(account_for_push(&app, Some("a")), None);
        let _ = std::fs::remove_dir_all(&app);
    }
}
