//! Where Meteor keeps its files, under the app data directory Dart chose:
//!
//! ```text
//! <app data>/
//!   accounts/<id>/            one directory per account, see AccountDir
//!     meteor_session.json     the stored session (tokens, homeserver)
//!     meteor_session.lock     held across every update of the stored session
//!     .lock                   held by the process that has the account open,
//!                             see AccountDir::lock
//!     meteor_account.json     what the account switcher shows of the account
//!                             while it is not running, see AccountCard
//!     meteor_account.lock     held across every update of that, see
//!                             AccountDir::update_card
//!     avatar-<digest>         the account's own avatar, last fetched while it
//!                             ran, named by its contents, see
//!                             AccountDir::keep_avatar
//!     chat_backgrounds/       Dart's chat backgrounds of the account: which
//!                             one each room shows, and the chosen images
//!     chat_backgrounds.removing/  chat backgrounds on their way out
//!     meteor_discard          present while the directory is meant to go: its
//!                             login has not finished, or it is being removed
//!     data/                   the crypto store and the search-index/
//!     data.removing/          a store on its way out
//!     native/                 meteor.sqlite3 and the media/ file cache
//!     native.removing/        those on their way out
//!     replaced-stores/<id>/   the `data/` of account <id> this account signed
//!                             in again for, kept with the keys it may hold
//!                             until the account is signed out
//!   active_account            the id of the account the next launch starts
//!   active_account.lock       held across every change of that
//!   layout.lock               see hold_layout
//!   media-cache/              plain copies of media for the players; shared by
//!                             content, so every account can use them
//!   notification_avatars/     room pictures for notifications, named by the
//!                             digest of their address and shared by every
//!                             account; only those used last, see notify/avatar.rs
//!   transfers/                partial downloads and Dart's settings: the
//!                             device's, not an account's
//! ```
//!
//! An account directory is named by an opaque id chosen when its login
//! starts, since the account is only known once the login succeeds. Every
//! signed-in account keeps its directory; the app runs one of them at a time.
//! `active_account` names the one a launch starts; which ones run right now
//! only the [`super::AccountManager`] knows.
//!
//! Two kinds of file lock guard these files. A process that needs both takes
//! the layout lock first, and nothing waits for the layout lock while holding
//! a session lock, so neither can deadlock the other. The third, `.lock`, is
//! never waited for: a process either gets it or does not open the account.
//! Opening takes it under [`hold_layout`] and removing under [`take_layout`],
//! so an account's directory can't go, or come back, between an opener looking
//! at it and locking it. The card's lock is only held for the file access of
//! one update, and nothing is waited for under it. On Windows readers of the
//! card, the session and `active_account` wait for the lock their writers
//! hold, see [`while_not_replaced`].
//!
//! On Unix only their owner may enter the app data directory and the account
//! directories, see [`keep_private`].

use meteor_dto::AccountUnreadData;
pub use meteor_net::{
    REFRESH_FLIGHT_LOCK_FILE, REFRESH_LOCK_FILE, SESSION_FILE, SESSION_LOCK_FILE,
};
use meteor_net::{
    SessionStore, create_private_folder, make_private, while_not_replaced,
    while_not_replaced_making_lock,
};
use std::{
    fs::{File, TryLockError},
    io,
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};

const ACCOUNTS_DIR: &str = "accounts";
const ACTIVE_ACCOUNT_FILE: &str = "active_account";
const ACTIVE_ACCOUNT_LOCK_FILE: &str = "active_account.lock";
const ACCOUNT_LOCK_FILE: &str = ".lock";
const ACCOUNT_CARD_FILE: &str = "meteor_account.json";
const ACCOUNT_CARD_LOCK_FILE: &str = "meteor_account.lock";
const TEMPORARY_FILE_SUFFIX: &str = ".tmp";
const AVATAR_FILE_PREFIX: &str = "avatar-";
const CHAT_BACKGROUNDS_DIR: &str = "chat_backgrounds";
const DOOMED_CHAT_BACKGROUNDS_DIR: &str = "chat_backgrounds.removing";
const DISCARD_MARKER_FILE: &str = "meteor_discard";
const MEDIA_CACHE_DIR: &str = "media-cache";
pub const LAYOUT_LOCK_FILE: &str = "layout.lock";
pub const DATA_DIR: &str = "data";
pub const DOOMED_DATA_DIR: &str = "data.removing";
pub const NATIVE_DIR: &str = "native";
pub const DOOMED_NATIVE_DIR: &str = "native.removing";
pub const REPLACED_STORES_DIR: &str = "replaced-stores";
const SEARCH_INDEX_DIR: &str = "search-index";

/// The directory of one account: its stored session and its stores.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct AccountDir(PathBuf);

/// Why a process could not get an account's `.lock`.
#[derive(Debug)]
pub enum AccountLockError {
    /// Someone has the account open, this process included.
    Held,
    Io(io::Error),
}

impl AccountDir {
    pub fn at(path: PathBuf) -> Self {
        Self(path)
    }

    pub fn path(&self) -> &Path {
        &self.0
    }

    /// The opaque name of the account's directory, also what push data
    /// carries to find the account again.
    pub fn id(&self) -> Option<&str> {
        self.0.file_name()?.to_str()
    }

    /// Fails rather than waits, and also for a second opening in this
    /// process, as the lock belongs to the open file. Held until the file is
    /// dropped; the kernel releases it however the holder dies. A notification
    /// process does not take it: it runs alongside the app on purpose. Does
    /// not bring back a directory that is gone.
    pub fn lock(&self) -> Result<File, AccountLockError> {
        let lock = File::options()
            .create(true)
            .truncate(false)
            .write(true)
            .open(self.0.join(ACCOUNT_LOCK_FILE))
            .map_err(AccountLockError::Io)?;
        match lock.try_lock() {
            Ok(()) => Ok(lock),
            Err(TryLockError::WouldBlock) => Err(AccountLockError::Held),
            Err(TryLockError::Error(error)) => Err(AccountLockError::Io(error)),
        }
    }

    pub fn session_store(&self) -> SessionStore {
        SessionStore::at(&self.0)
    }

    /// Whether only a new login brings the account back, also before any
    /// restore tried: an account that does not run may have lost its session
    /// since it last did.
    pub fn waits_for_sign_in(&self, card: &AccountCard) -> bool {
        card.needs_sign_in
            || card.session_ended
            || self.lost_its_session()
            || matches!(self.session_store().parse(), Ok(Err(_)))
    }

    pub fn session_file(&self) -> PathBuf {
        self.0.join(SESSION_FILE)
    }

    pub fn session_lock_file(&self) -> PathBuf {
        self.0.join(SESSION_LOCK_FILE)
    }

    pub fn store(&self) -> PathBuf {
        self.0.join(DATA_DIR)
    }

    /// Everything of the account that its client keeps besides the crypto
    /// store. It never moves to another account, see [`Self::take_stores_of`].
    pub fn native(&self) -> PathBuf {
        self.0.join(NATIVE_DIR)
    }

    fn replaced_stores(&self) -> PathBuf {
        self.0.join(REPLACED_STORES_DIR)
    }

    /// The stores this account took over from those it replaced, see
    /// [`Self::take_stores_of`].
    pub fn replaced_store_dirs(&self) -> io::Result<Vec<PathBuf>> {
        match std::fs::read_dir(self.replaced_stores()) {
            Ok(entries) => entries
                .map(|entry| entry.map(|entry| entry.path()))
                .collect(),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
            Err(error) => Err(error),
        }
    }

    pub fn search_index(&self) -> PathBuf {
        self.store().join(SEARCH_INDEX_DIR)
    }

    pub fn card_file(&self) -> PathBuf {
        self.0.join(ACCOUNT_CARD_FILE)
    }

    /// The copy of the account's own avatar the switcher shows, if the card
    /// has one of the avatar it names.
    pub fn kept_avatar(&self, card: &AccountCard) -> Option<PathBuf> {
        if card.avatar_url.is_none() || card.avatar_file_url != card.avatar_url {
            return None;
        }
        let file = self.0.join(card.avatar_file.as_ref()?);
        file.is_file().then_some(file)
    }

    /// Keeps `bytes`, fetched from `avatar_url`, as the copy of the account's
    /// own avatar, unless the card names another avatar by now or already
    /// has a copy of this one at least as large. Each copy is named by its
    /// contents, so whoever shows the last one by its path never gets an old
    /// picture for the new: the old copies go once the card names the new.
    pub fn keep_avatar(&self, avatar_url: &str, bytes: &[u8]) -> io::Result<()> {
        let _writer = self.lock_card()?;
        let mut card = self.card_held();
        if card.avatar_url.as_deref() != Some(avatar_url) {
            return Ok(());
        }
        let kept = card.avatar_file.as_ref().map(|name| self.0.join(name));
        let kept_size = kept
            .and_then(|kept| std::fs::metadata(kept).ok())
            .map_or(0, |kept| kept.len());
        if card.avatar_file_url.as_deref() == Some(avatar_url) && kept_size >= bytes.len() as u64 {
            return Ok(());
        }
        let name = avatar_file_name(bytes);
        write_atomically(&self.0.join(&name), bytes)?;
        card.avatar_file_url = Some(avatar_url.to_owned());
        card.avatar_file = Some(name);
        self.write_card(&card)?;
        self.remove_avatar_copies_but(card.avatar_file.as_deref());
        Ok(())
    }

    /// Under the card lock, so that no copy is on its way into the card.
    fn remove_avatar_copies_but(&self, current: Option<&str>) {
        for file in self.avatar_copies() {
            let name = file.file_name().and_then(|name| name.to_str());
            if name != current {
                let _ = std::fs::remove_file(&file);
            }
        }
    }

    fn avatar_copies(&self) -> Vec<PathBuf> {
        let entries = std::fs::read_dir(&self.0).into_iter().flatten();
        entries
            .filter_map(Result::ok)
            .map(|entry| entry.path())
            .filter(|path| {
                path.file_name()
                    .and_then(|name| name.to_str())
                    .is_some_and(|name| name.starts_with(AVATAR_FILE_PREFIX))
            })
            .collect()
    }

    pub fn chat_backgrounds(&self) -> PathBuf {
        self.0.join(CHAT_BACKGROUNDS_DIR)
    }

    pub fn doomed_chat_backgrounds(&self) -> PathBuf {
        self.0.join(DOOMED_CHAT_BACKGROUNDS_DIR)
    }

    /// What was last recorded of the account, empty when nothing was.
    pub fn card(&self) -> AccountCard {
        while_not_replaced(&self.0.join(ACCOUNT_CARD_LOCK_FILE), || self.card_held())
    }

    /// [`Self::card`] for the holder of the card's lock, who would wait for
    /// itself.
    fn card_held(&self) -> AccountCard {
        std::fs::read_to_string(self.card_file())
            .ok()
            .and_then(|contents| serde_json::from_str(&contents).ok())
            .unwrap_or_default()
    }

    /// The one way to change the card: `update` sees what is recorded now, and
    /// no other update, in any process, comes between that and the write.
    /// Blocks, and holds off the others, for as long as `update` takes, which
    /// on Windows includes readers.
    pub fn update_card(
        &self,
        update: impl FnOnce(&mut AccountCard) -> io::Result<()>,
    ) -> io::Result<()> {
        let _writer = self.lock_card()?;
        let mut card = self.card_held();
        let before = card.clone();
        update(&mut card)?;
        if card == before {
            return Ok(());
        }
        self.write_card(&card)
    }

    fn lock_card(&self) -> io::Result<File> {
        let file = File::options()
            .create(true)
            .truncate(false)
            .write(true)
            .open(self.0.join(ACCOUNT_CARD_LOCK_FILE))?;
        lock_exclusively(&file)?;
        Ok(file)
    }

    fn write_card(&self, card: &AccountCard) -> io::Result<()> {
        let contents = serde_json::to_vec(card).map_err(io::Error::other)?;
        write_atomically(&self.card_file(), &contents)
    }

    pub fn has_session(&self) -> bool {
        self.session_store().exists()
    }

    /// Whether the directory is meant to go, which is all that allows a start
    /// to delete stores: a session file can also go missing by accident.
    pub fn is_marked_for_discard(&self) -> bool {
        self.discard_marker().exists()
    }

    /// Never replaces a marker already there, which readers on Windows
    /// would find missing while it is replaced.
    pub fn mark_for_discard(&self) -> io::Result<()> {
        create_private_folder(&self.0)?;
        File::options()
            .create(true)
            .truncate(false)
            .write(true)
            .open(self.discard_marker())
            .map(drop)
    }

    pub fn unmark_for_discard(&self) -> io::Result<()> {
        match std::fs::remove_file(self.discard_marker()) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
            _ => Ok(()),
        }
    }

    /// Whether the account lost its session file without anyone ending it:
    /// what is left of it still says it was an account.
    pub fn lost_its_session(&self) -> bool {
        !self.has_session()
            && !self.is_marked_for_discard()
            && (self.holds_stores() || self.card().user_id.is_some())
    }

    /// Whether this is an account, as opposed to a directory on its way in or
    /// out.
    pub fn is_signed_in(&self) -> bool {
        !self.is_marked_for_discard() && (self.has_session() || self.lost_its_session())
    }

    fn holds_stores(&self) -> bool {
        self.store().exists() || self.native().exists() || self.replaced_stores().exists()
    }

    fn discard_marker(&self) -> PathBuf {
        self.0.join(DISCARD_MARKER_FILE)
    }

    /// Marks the account as one only a new login can bring back.
    /// Blocks until no process is updating the stored session.
    pub fn lock_session_file(&self) -> io::Result<File> {
        let file = File::options()
            .create(true)
            .truncate(false)
            .write(true)
            .open(self.session_lock_file())?;
        lock_exclusively(&file)?;
        Ok(file)
    }

    /// Marks the account as one whose session the server ended, which no
    /// restore brings back.
    pub fn set_session_ended(&self) -> io::Result<()> {
        self.update_card(|card| {
            card.session_ended = true;
            Ok(())
        })
    }

    pub fn set_needs_sign_in(&self, needs_sign_in: bool) -> io::Result<()> {
        self.update_card(|card| {
            card.needs_sign_in = needs_sign_in;
            Ok(())
        })
    }

    /// Moves the stores of `replaced`, an account this one signed in again
    /// for, into this account, along with those it kept itself. Its own store
    /// moves last, so that `replaced` still has it when this fails. Call under
    /// [`take_layout`].
    pub fn take_stores_of(&self, replaced: &AccountDir) -> io::Result<()> {
        let kept = self.replaced_stores();
        std::fs::create_dir_all(&kept)?;
        match std::fs::read_dir(replaced.replaced_stores()) {
            Ok(earlier) => {
                for store in earlier {
                    let store = store?;
                    std::fs::rename(store.path(), kept.join(store.file_name()))?;
                }
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        if let Some(id) = replaced.id() {
            rename_if_present(&replaced.store(), &kept.join(id))?;
        }
        Ok(())
    }

    /// The app data directory of this account, `None` for a directory outside
    /// the layout, which is what tests pass.
    pub fn app_dir(&self) -> Option<&Path> {
        let accounts = self.0.parent()?;
        let app_dir = accounts.parent()?;
        (accounts == accounts_dir(app_dir)).then_some(app_dir)
    }
}

/// What the account switcher shows of an account that is not running, kept
/// next to its session because nothing else can be read without opening its
/// stores. Written by the running account whenever it learns any of it.
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountCard {
    /// Orders the accounts: seconds since the epoch at the login, moved past
    /// the accounts already there, see [`added_at_for_new_account`].
    #[serde(default)]
    pub added_at: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_url: Option<String>,
    /// The avatar URL the `avatar` file was fetched from, so an avatar
    /// changed elsewhere is not shown from the old file.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_file_url: Option<String>,
    /// The name of the copy of that avatar in the account directory.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_file: Option<String>,
    /// Sync told of a change to the profile that no fetch has brought yet:
    /// what the card holds is shown until one does.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub profile_stale: bool,
    /// The account's user ID and homeserver, for when its session file can't
    /// be read any more.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub homeserver_url: Option<String>,
    /// The account's session failed to start in a way that only a new login
    /// can fix. It is only a hint for the switcher and for choosing what to
    /// start: a restore that succeeds after all clears it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub needs_sign_in: bool,
    /// The server ended the account's session. Unlike `needs_sign_in` this is
    /// no guess: the stored session can't work again, so nothing tries it,
    /// and only a new login or the removal of the account ends this.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub session_ended: bool,
    /// What waited in the account when it last left the front, for a device
    /// that does not keep it running after that.
    #[serde(default, skip_serializing_if = "is_nothing_unread")]
    pub unread: AccountUnreadData,
}

fn is_nothing_unread(unread: &AccountUnreadData) -> bool {
    *unread == AccountUnreadData::default()
}

pub fn now_in_seconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_secs())
}

fn lock_exclusively(file: &File) -> io::Result<()> {
    loop {
        match file.lock() {
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            locked => return locked,
        }
    }
}

/// Readers see the old contents or the new, whoever else writes `path` at the
/// same time: each writer has a temporary file of its own. On Windows only
/// readers that wait in [`while_not_replaced`] for the writer's lock do, and
/// a write can fail with [`io::ErrorKind::PermissionDenied`] while another
/// replaces `path`, so the writers of a file others use hold its lock.
pub fn write_atomically(path: &Path, contents: &[u8]) -> io::Result<()> {
    static WRITES: AtomicU64 = AtomicU64::new(0);
    let write = WRITES.fetch_add(1, Ordering::Relaxed);
    let mut temporary = path.as_os_str().to_owned();
    temporary.push(format!(
        ".{}.{write}{TEMPORARY_FILE_SUFFIX}",
        std::process::id()
    ));
    let temporary = PathBuf::from(temporary);
    let written =
        std::fs::write(&temporary, contents).and_then(|()| std::fs::rename(&temporary, path));
    if written.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    written
}

fn rename_if_present(from: &Path, to: &Path) -> io::Result<()> {
    match std::fs::rename(from, to) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

pub fn accounts_dir(app_dir: &Path) -> PathBuf {
    app_dir.join(ACCOUNTS_DIR)
}

pub fn media_cache_dir(app_dir: &Path) -> PathBuf {
    app_dir.join(MEDIA_CACHE_DIR)
}

/// Takes away what other users may do with the app data directory and the
/// account directories, which may have been made before Meteor made them
/// private, or by Dart, or restored from a backup with the umask's mode.
/// Everything of an account lies inside these, so their files need not be
/// private themselves. Run on every start rather than once, as nothing else
/// keeps them private later on.
pub fn keep_private(app_dir: &Path) {
    let accounts = accounts_dir(app_dir);
    let dirs = [app_dir.to_path_buf(), accounts.clone()]
        .into_iter()
        .chain(account_dirs(app_dir).into_iter().map(|dir| dir.0));
    for dir in dirs {
        match make_private(&dir) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => {
                eprintln!("meteor: making {} private failed: {error}", dir.display());
            }
            _ => {}
        }
    }
}

/// Every account directory, those with a stored session first, then by name
/// so that the choice among several is stable.
pub fn account_dirs(app_dir: &Path) -> Vec<AccountDir> {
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

/// The directory of the account a launch starts: the one last made active
/// while it is still signed in, else the signed-in one added first, else a
/// new one. An account that has to sign in again only counts without another.
pub fn main_account_dir(app_dir: &Path) -> AccountDir {
    let signed_in = signed_in_account_dirs(app_dir);
    // Installs from before the lock have the marker without it.
    let active = while_not_replaced_making_lock(&app_dir.join(ACTIVE_ACCOUNT_LOCK_FILE), || {
        std::fs::read_to_string(app_dir.join(ACTIVE_ACCOUNT_FILE)).ok()
    });
    let mut can_start = signed_in.iter().filter(|(_, card)| !card.needs_sign_in);
    if let Some(active) = active.as_deref().map(str::trim)
        && let Some((dir, _)) = can_start.clone().find(|(dir, _)| dir.id() == Some(active))
    {
        return dir.clone();
    }
    if let Some((dir, _)) = can_start.next() {
        return dir.clone();
    }
    if let Some((dir, _)) = signed_in.into_iter().next() {
        return dir;
    }
    account_dirs(app_dir)
        .into_iter()
        .next()
        .unwrap_or_else(|| new_account_dir(app_dir))
}

fn new_account_dir(app_dir: &Path) -> AccountDir {
    AccountDir(accounts_dir(app_dir).join(new_account_id()))
}

/// A directory for an account whose login is about to start. Marked for
/// discarding until the login is complete, so that a crash leaves nothing
/// behind, and it only joins [`signed_in_account_dirs`] then.
pub fn new_login_dir(app_dir: &Path) -> AccountDir {
    let dir = new_account_dir(app_dir);
    if let Err(error) = dir.mark_for_discard() {
        eprintln!("meteor: marking a new login's directory failed: {error}");
    }
    dir
}

/// Makes `dir` the account [`main_account_dir`] picks from now on.
pub fn set_active_account(app_dir: &Path, dir: &AccountDir) -> io::Result<()> {
    let Some(id) = dir.id() else {
        return Ok(());
    };
    let marker = app_dir.join(ACTIVE_ACCOUNT_FILE);
    create_private_folder(app_dir)?;
    let lock = File::options()
        .create(true)
        .truncate(false)
        .write(true)
        .open(app_dir.join(ACTIVE_ACCOUNT_LOCK_FILE))?;
    lock_exclusively(&lock)?;
    if std::fs::read_to_string(&marker).is_ok_and(|active| active.trim() == id) {
        return Ok(());
    }
    write_atomically(&marker, id.as_bytes())
}

/// Every account, also one that lost its session, in the order they were
/// added.
pub fn signed_in_account_dirs(app_dir: &Path) -> Vec<(AccountDir, AccountCard)> {
    let mut accounts: Vec<(AccountDir, AccountCard)> = account_dirs(app_dir)
        .into_iter()
        .filter(AccountDir::is_signed_in)
        .map(|dir| {
            let card = dir.card();
            (dir, card)
        })
        .collect();
    accounts
        .sort_by(|(a, a_card), (b, b_card)| (a_card.added_at, &a.0).cmp(&(b_card.added_at, &b.0)));
    accounts
}

/// The `added_at` of an account added at `now`, later than that of every
/// other account: logins within a second, or after the clock went back, would
/// otherwise order by their random directory names. Call under the switch lock
/// that serializes logins.
pub fn added_at_for_new_account(app_dir: &Path, now: u64) -> u64 {
    signed_in_account_dirs(app_dir)
        .iter()
        .fold(now, |latest, (_, card)| {
            latest.max(card.added_at.saturating_add(1))
        })
}

/// The account a push for this device belongs to: the one `account_id`
/// names, which must exist, as a push for an account signed out since must
/// not be shown as another's. A push naming none, from a pusher registered
/// before pushes named accounts or a gateway that drops the name, can only be
/// told apart while there is exactly one account signed in.
pub fn account_for_push(app_dir: &Path, account_id: Option<&str>) -> Option<AccountDir> {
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
pub fn hold_layout(app_dir: &Path) -> io::Result<File> {
    let lock = open_layout_lock(app_dir)?;
    lock.lock_shared()?;
    Ok(lock)
}

/// Waits for every holder of [`hold_layout`] and keeps new ones out until
/// dropped, which also means nobody but this process holds a session lock.
pub fn take_layout(app_dir: &Path) -> io::Result<File> {
    let lock = open_layout_lock(app_dir)?;
    lock.lock()?;
    Ok(lock)
}

fn open_layout_lock(app_dir: &Path) -> io::Result<File> {
    create_private_folder(app_dir)?;
    File::options()
        .create(true)
        .truncate(false)
        .write(true)
        .open(app_dir.join(LAYOUT_LOCK_FILE))
}

fn avatar_file_name(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(bytes);
    let hex: String = digest[..16]
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    format!("{AVATAR_FILE_PREFIX}{hex}")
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
/// and what the switcher shows of it are left in. The lock file has to go too,
/// or the next login would reuse the directory and pushes for the signed-out
/// account would find the new one. One being discarded in the app's layout
/// goes with whatever else is still in it, as files of earlier builds would
/// keep it from ever going and every start would wait to settle it again. The
/// discard marker goes last, as it is what gets an interrupted removal
/// finished. Call under [`take_layout`], so that nobody can hold the session
/// lock, and holding the account's `.lock`.
pub fn remove_if_empty(dir: &AccountDir) {
    if dir.has_session()
        || dir.lost_its_session()
        || dir.holds_stores()
        || dir.path().join(DOOMED_DATA_DIR).exists()
        || dir.path().join(DOOMED_NATIVE_DIR).exists()
    {
        return;
    }
    if dir.is_marked_for_discard() && dir.app_dir().is_some() {
        remove_all_but_the_discard_marker(dir);
    } else {
        remove_what_an_account_leaves(dir);
    }
    remove_file_if_present(&dir.discard_marker());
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

fn remove_what_an_account_leaves(dir: &AccountDir) {
    let interrupted_writes = std::fs::read_dir(dir.path())
        .into_iter()
        .flatten()
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| {
            path.as_os_str()
                .as_encoded_bytes()
                .ends_with(TEMPORARY_FILE_SUFFIX.as_bytes())
        });
    let files = interrupted_writes.chain(dir.avatar_copies()).chain([
        dir.card_file(),
        dir.path().join(ACCOUNT_CARD_LOCK_FILE),
        dir.session_lock_file(),
        dir.path().join(REFRESH_FLIGHT_LOCK_FILE),
        dir.path().join(REFRESH_LOCK_FILE),
        dir.path().join(ACCOUNT_LOCK_FILE),
    ]);
    for file in files {
        remove_file_if_present(&file);
    }
}

/// Never follows a link out of the directory: a link goes as a file.
fn remove_all_but_the_discard_marker(dir: &AccountDir) {
    let marker = dir.discard_marker();
    let entries = match std::fs::read_dir(dir.path()) {
        Ok(entries) => entries,
        Err(error) => {
            eprintln!("meteor: listing {} failed: {error}", dir.path().display());
            return;
        }
    };
    for path in entries.filter_map(Result::ok).map(|entry| entry.path()) {
        if path == marker {
            continue;
        }
        let removed = std::fs::symlink_metadata(&path).and_then(|metadata| {
            if metadata.is_dir() {
                std::fs::remove_dir_all(&path)
            } else {
                std::fs::remove_file(&path)
            }
        });
        if let Err(error) = removed
            && error.kind() != io::ErrorKind::NotFound
        {
            eprintln!("meteor: removing {} failed: {error}", path.display());
        }
    }
}

fn remove_file_if_present(file: &Path) {
    if let Err(error) = std::fs::remove_file(file)
        && error.kind() != io::ErrorKind::NotFound
    {
        eprintln!("meteor: removing {} failed: {error}", file.display());
    }
}

#[cfg(test)]
mod tests {
    use super::{
        ACCOUNT_CARD_LOCK_FILE, ACCOUNT_LOCK_FILE, AccountCard, AccountDir, AccountLockError,
        SESSION_FILE, SESSION_LOCK_FILE, account_dirs, account_for_push, added_at_for_new_account,
        keep_private, main_account_dir, remove_if_empty, set_active_account,
        signed_in_account_dirs, write_atomically,
    };
    use crate::testing::scratch_dir;
    use meteor_net::while_not_replaced;
    use std::{
        io,
        path::{Path, PathBuf},
        sync::atomic::{AtomicBool, Ordering},
    };

    fn account_with_session(app: &Path, contents: &str) -> AccountDir {
        let account = AccountDir::at(app.join("accounts").join("a"));
        let written = std::fs::create_dir_all(account.path())
            .and_then(|()| std::fs::write(account.session_file(), contents));
        assert!(written.is_ok(), "{written:?}");
        account
    }

    #[cfg(unix)]
    fn mode_of(path: &Path) -> u32 {
        use std::os::unix::fs::PermissionsExt;
        match std::fs::metadata(path) {
            Ok(metadata) => metadata.permissions().mode() & 0o777,
            Err(error) => panic!("reading the mode of {path:?} failed: {error}"),
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_new_login_makes_only_private_directories() {
        meteor_net::testing::let_others_read_new_files();
        let parent = scratch_dir("private-login");
        let app = parent.join("app");

        let dir = super::new_login_dir(&app);

        assert_eq!(mode_of(&app), 0o700);
        assert_eq!(mode_of(&app.join("accounts")), 0o700);
        assert_eq!(mode_of(dir.path()), 0o700);
    }

    #[cfg(unix)]
    #[test]
    fn a_start_makes_directories_of_earlier_builds_private() {
        use std::os::unix::fs::PermissionsExt;
        let app = scratch_dir("private-start");
        let account = account_with_session(&app, "{}");
        let accounts = app.join("accounts");
        for dir in [&*app, &accounts, account.path()] {
            let widened = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o755));
            assert!(widened.is_ok(), "{widened:?}");
        }

        keep_private(&app);

        assert_eq!(mode_of(&app), 0o700);
        assert_eq!(mode_of(&accounts), 0o700);
        assert_eq!(mode_of(account.path()), 0o700);
    }

    #[test]
    fn a_start_without_any_account_yet_changes_nothing() {
        let parent = scratch_dir("private-nothing");
        let app = parent.join("app");

        keep_private(&app);

        assert!(!app.exists());
    }

    #[test]
    fn a_password_session_tells_who_it_belongs_to() {
        let app = scratch_dir("stored-matrix");
        let stored = serde_json::json!({
            "homeserver_url": "https://example.org/",
            "session": {"Matrix": {
                "user_id": "@a:example.org",
                "device_id": "DEVICE",
                "access_token": "token",
            }},
        });
        let account = account_with_session(&app, &stored.to_string());
        let read = account.session_store().read();
        assert!(read.is_some_and(|read| read.session.meta().user_id == "@a:example.org"));
        assert!(!account.waits_for_sign_in(&AccountCard::default()));
    }

    #[test]
    fn an_oauth_session_tells_who_it_belongs_to() {
        let app = scratch_dir("stored-oauth");
        let stored = serde_json::json!({
            "homeserver_url": "https://example.org/",
            "session": {"OAuth": {
                "client_id": "client",
                "user_session": {
                    "user_id": "@a:example.org",
                    "device_id": "DEVICE",
                    "access_token": "token",
                    "refresh_token": "refresh",
                },
            }},
            "replaced_tokens": {"access_token": "old"},
        });
        let account = account_with_session(&app, &stored.to_string());
        let read = account.session_store().read();
        assert!(read.is_some_and(|read| read.session.meta().user_id == "@a:example.org"));
        assert!(!account.waits_for_sign_in(&AccountCard::default()));
    }

    #[test]
    fn a_session_that_can_never_be_read_waits_for_a_sign_in() {
        let app = scratch_dir("stored-damaged");
        let account = account_with_session(&app, "{\"homeserver_url\":");
        assert!(account.session_store().read().is_none());
        assert!(account.waits_for_sign_in(&AccountCard::default()));
    }

    #[test]
    fn a_session_without_tokens_waits_for_a_sign_in() {
        let app = scratch_dir("stored-no-token");
        let stored = serde_json::json!({
            "homeserver_url": "https://example.org/",
            "session": {"Matrix": {"user_id": "@a:example.org"}},
        });
        let account = account_with_session(&app, &stored.to_string());
        assert!(account.waits_for_sign_in(&AccountCard::default()));
    }

    fn signed_in(dir: &Path) {
        let created = std::fs::create_dir_all(dir)
            .and_then(|()| std::fs::write(dir.join(SESSION_FILE), "{}"));
        assert!(created.is_ok(), "{created:?}");
    }

    #[test]
    fn the_main_account_is_the_signed_in_one_or_a_new_one() {
        let app = scratch_dir("main");
        let fresh = main_account_dir(&app);
        assert_eq!(fresh.path().parent(), Some(app.join("accounts").as_path()));
        assert!(account_dirs(&app).is_empty());

        let leftover = app.join("accounts").join("0-leftover");
        assert!(std::fs::create_dir_all(&leftover).is_ok());
        let account = app.join("accounts").join("1-account");
        signed_in(&account);

        assert_eq!(main_account_dir(&app), AccountDir::at(account));
    }

    #[test]
    fn a_push_finds_the_named_account_or_the_only_signed_in_one() {
        let app = scratch_dir("push");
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
    }

    #[test]
    fn only_a_directory_within_the_layout_knows_its_app_directory() {
        let app = scratch_dir("app-dir");
        let account = AccountDir::at(app.join("accounts").join("a"));
        assert_eq!(account.app_dir(), Some(&*app));
        assert_eq!(AccountDir::at(app.join("bare")).app_dir(), None);
    }

    #[test]
    fn an_account_directory_goes_with_its_session_lock_but_not_with_its_session() {
        let app = scratch_dir("remove");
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
    }

    fn added_at(dir: &Path, added_at: u64) {
        let card = AccountCard {
            added_at,
            ..AccountCard::default()
        };
        let written = AccountDir::at(dir.to_path_buf()).write_card(&card);
        assert!(written.is_ok(), "{written:?}");
    }

    #[test]
    fn the_main_account_is_the_active_one_while_it_is_signed_in() {
        let app = scratch_dir("active");
        let first = app.join("accounts").join("b-first");
        let second = app.join("accounts").join("a-second");
        signed_in(&first);
        added_at(&first, 1);
        signed_in(&second);
        added_at(&second, 2);
        assert_eq!(main_account_dir(&app), AccountDir::at(first.clone()));

        let activated = set_active_account(&app, &AccountDir::at(second.clone()));
        assert!(activated.is_ok(), "{activated:?}");
        assert_eq!(main_account_dir(&app), AccountDir::at(second.clone()));

        assert!(std::fs::remove_file(second.join(SESSION_FILE)).is_ok());
        assert_eq!(main_account_dir(&app), AccountDir::at(first));
    }

    #[test]
    fn an_account_that_must_sign_in_again_is_only_the_main_one_without_another() {
        let app = scratch_dir("needs-sign-in");
        let broken = AccountDir::at(app.join("accounts").join("a-broken"));
        let working = AccountDir::at(app.join("accounts").join("b-working"));
        signed_in(broken.path());
        signed_in(working.path());
        let activated = set_active_account(&app, &broken);
        assert!(activated.is_ok(), "{activated:?}");
        assert_eq!(main_account_dir(&app), broken);

        let marked = broken.set_needs_sign_in(true);
        assert!(marked.is_ok(), "{marked:?}");
        assert_eq!(main_account_dir(&app), working);

        assert!(std::fs::remove_file(working.session_file()).is_ok());
        assert_eq!(main_account_dir(&app), broken);
    }

    #[test]
    fn a_card_from_before_the_marker_reads_as_not_needing_a_sign_in() {
        let card: Result<AccountCard, _> = serde_json::from_str(r#"{"addedAt":7}"#);
        assert!(card.is_ok_and(|card| card.added_at == 7 && !card.needs_sign_in));
    }

    #[test]
    fn a_new_login_takes_the_stores_of_the_account_it_replaces_and_their_predecessors() {
        let app = scratch_dir("take-stores");
        let oldest = AccountDir::at(app.join("accounts").join("oldest"));
        let replaced = AccountDir::at(app.join("accounts").join("replaced"));
        let new = AccountDir::at(app.join("accounts").join("new"));
        let created = std::fs::create_dir_all(oldest.store())
            .and_then(|()| std::fs::write(oldest.store().join("keys"), "oldest"))
            .and_then(|()| std::fs::create_dir_all(replaced.store()))
            .and_then(|()| std::fs::write(replaced.store().join("keys"), "replaced"));
        assert!(created.is_ok(), "{created:?}");

        let taken = replaced
            .take_stores_of(&oldest)
            .and_then(|()| new.take_stores_of(&replaced));

        assert!(taken.is_ok(), "{taken:?}");
        let read =
            |id: &str| std::fs::read_to_string(new.replaced_stores().join(id).join("keys")).ok();
        assert_eq!(read("oldest").as_deref(), Some("oldest"));
        assert_eq!(read("replaced").as_deref(), Some("replaced"));
    }

    #[test]
    fn a_failing_archive_leaves_the_replaced_account_its_store() {
        let app = scratch_dir("take-stores-failing");
        let replaced = AccountDir::at(app.join("accounts").join("replaced"));
        let new = AccountDir::at(app.join("accounts").join("new"));
        let created = std::fs::create_dir_all(replaced.store())
            .and_then(|()| std::fs::write(replaced.replaced_stores(), "not a directory"));
        assert!(created.is_ok(), "{created:?}");

        let taken = new.take_stores_of(&replaced);

        assert!(taken.is_err(), "{taken:?}");
        assert!(replaced.store().is_dir());
    }

    #[test]
    fn signed_in_accounts_come_in_the_order_they_were_added() {
        let app = scratch_dir("order");
        let older = app.join("accounts").join("z-older");
        let newer = app.join("accounts").join("a-newer");
        let unfinished = app.join("accounts").join("m-unfinished");
        signed_in(&newer);
        added_at(&newer, 20);
        signed_in(&older);
        added_at(&older, 10);
        assert!(std::fs::create_dir_all(&unfinished).is_ok());

        let order: Vec<AccountDir> = signed_in_account_dirs(&app)
            .into_iter()
            .map(|(dir, _)| dir)
            .collect();
        assert_eq!(order, [AccountDir::at(older), AccountDir::at(newer)]);
    }

    #[test]
    fn accounts_added_in_the_same_second_come_in_the_order_they_were_added() {
        let app = scratch_dir("same-second");
        let second_of_both_logins = 100;
        let first = app.join("accounts").join("z-first");
        let second = app.join("accounts").join("a-second");
        signed_in(&first);
        added_at(
            &first,
            added_at_for_new_account(&app, second_of_both_logins),
        );
        signed_in(&second);
        added_at(
            &second,
            added_at_for_new_account(&app, second_of_both_logins),
        );

        let order: Vec<AccountDir> = signed_in_account_dirs(&app)
            .into_iter()
            .map(|(dir, _)| dir)
            .collect();
        assert_eq!(order, [AccountDir::at(first), AccountDir::at(second)]);
    }

    #[test]
    fn a_new_account_is_added_at_the_time_of_its_login_when_that_is_the_latest() {
        let app = scratch_dir("added-now");
        let earlier = app.join("accounts").join("earlier");
        signed_in(&earlier);
        added_at(&earlier, 10);

        assert_eq!(added_at_for_new_account(&app, 20), 20);
    }

    #[test]
    fn an_account_cannot_be_locked_twice_until_the_holder_lets_go() {
        let app = scratch_dir("account-lock");
        let account = AccountDir::at(app.join("accounts").join("a"));
        assert!(std::fs::create_dir_all(account.path()).is_ok());

        let held = account.lock();
        assert!(held.is_ok(), "{held:?}");
        assert!(matches!(account.lock(), Err(AccountLockError::Held)));

        drop(held);
        assert!(account.lock().is_ok());
    }

    #[test]
    fn the_account_lock_leaves_with_the_account() {
        let app = scratch_dir("account-lock-removed");
        let account = AccountDir::at(app.join("accounts").join("a"));
        assert!(std::fs::create_dir_all(account.path()).is_ok());
        assert!(account.lock().is_ok());
        assert!(account.path().join(ACCOUNT_LOCK_FILE).exists());

        remove_if_empty(&account);

        assert!(!account.path().exists());
    }

    fn with_avatar_url(account: &AccountDir, url: &str) {
        let updated = account.update_card(|card| {
            card.avatar_url = Some(url.to_owned());
            Ok(())
        });
        assert!(updated.is_ok(), "{updated:?}");
    }

    fn shown_avatar(account: &AccountDir) -> Option<(PathBuf, Vec<u8>)> {
        let file = account.kept_avatar(&account.card())?;
        let bytes = std::fs::read(&file).ok()?;
        Some((file, bytes))
    }

    fn avatar_files(account: &AccountDir) -> usize {
        account.avatar_copies().len()
    }

    #[test]
    fn a_new_avatar_comes_under_a_new_path_and_the_old_copy_goes() {
        let app = scratch_dir("avatar-a-to-b");
        let account = AccountDir::at(app.join("accounts").join("a"));
        signed_in(account.path());
        with_avatar_url(&account, "mxc://x/a");
        assert!(account.keep_avatar("mxc://x/a", b"picture a").is_ok());
        let Some((first, bytes)) = shown_avatar(&account) else {
            panic!("the first avatar is kept");
        };
        assert_eq!(bytes, b"picture a");

        with_avatar_url(&account, "mxc://x/b");
        assert_eq!(
            shown_avatar(&account),
            None,
            "nothing shows of another avatar"
        );
        assert!(account.keep_avatar("mxc://x/b", b"picture b").is_ok());

        let Some((second, bytes)) = shown_avatar(&account) else {
            panic!("the second avatar is kept");
        };
        assert_eq!(bytes, b"picture b");
        assert_ne!(first, second, "a cached picture of the old path would show");
        assert!(!first.exists());
        assert_eq!(avatar_files(&account), 1);
    }

    #[test]
    fn a_larger_copy_of_the_same_avatar_replaces_the_smaller_under_a_new_path() {
        let app = scratch_dir("avatar-larger");
        let account = AccountDir::at(app.join("accounts").join("a"));
        signed_in(account.path());
        with_avatar_url(&account, "mxc://x/a");
        assert!(account.keep_avatar("mxc://x/a", b"large picture").is_ok());
        let kept = shown_avatar(&account);

        assert!(account.keep_avatar("mxc://x/a", b"small").is_ok());
        assert_eq!(shown_avatar(&account), kept);

        assert!(
            account
                .keep_avatar("mxc://x/a", b"even larger picture")
                .is_ok()
        );
        let larger = shown_avatar(&account);
        assert_eq!(
            larger.as_ref().map(|(_, bytes)| bytes.as_slice()),
            Some(b"even larger picture".as_slice())
        );
        assert_ne!(larger.map(|(file, _)| file), kept.map(|(file, _)| file));
        assert_eq!(avatar_files(&account), 1);
    }

    #[test]
    fn the_avatar_copies_leave_with_the_account() {
        let app = scratch_dir("avatar-removed");
        let account = AccountDir::at(app.join("accounts").join("a"));
        assert!(std::fs::create_dir_all(account.path()).is_ok());
        with_avatar_url(&account, "mxc://x/a");
        assert!(account.keep_avatar("mxc://x/a", b"picture").is_ok());
        let left_over = account.path().join("avatar-left-over");
        assert!(std::fs::write(&left_over, "crashed").is_ok());

        remove_if_empty(&account);

        assert!(!account.path().exists());
    }

    #[test]
    fn the_client_store_of_an_account_keeps_its_directory() {
        let app = scratch_dir("native-store");
        let account = AccountDir::at(app.join("accounts").join("a"));
        assert!(std::fs::create_dir_all(account.native()).is_ok());

        remove_if_empty(&account);

        assert!(account.native().exists());
        assert!(account.lost_its_session());
    }

    #[test]
    fn a_push_never_finds_a_directory_without_a_session() {
        let app = scratch_dir("push-signed-out");
        assert!(std::fs::create_dir_all(app.join("accounts").join("a")).is_ok());
        assert_eq!(account_for_push(&app, Some("a")), None);
    }

    #[test]
    fn updates_of_a_card_from_many_threads_all_count_and_readers_never_see_half() {
        let app = scratch_dir("card-updates");
        let account = AccountDir::at(app.join("accounts").join("a"));
        assert!(std::fs::create_dir_all(account.path()).is_ok());
        let updated = account.update_card(|card| {
            card.display_name = Some("x".repeat(64 * 1024));
            Ok(())
        });
        assert!(updated.is_ok(), "{updated:?}");
        let writers_done = AtomicBool::new(false);

        std::thread::scope(|scope| {
            let reader = scope.spawn(|| {
                while !writers_done.load(Ordering::SeqCst) {
                    let contents =
                        while_not_replaced(&account.path().join(ACCOUNT_CARD_LOCK_FILE), || {
                            std::fs::read_to_string(account.card_file())
                        });
                    let card = contents.map(|card| serde_json::from_str::<AccountCard>(&card));
                    assert!(matches!(card, Ok(Ok(_))), "{card:?}");
                }
            });
            let writers: Vec<_> = (0..8)
                .map(|_| {
                    scope.spawn(|| {
                        for _ in 0..50 {
                            let updated = account.update_card(|card| {
                                card.added_at += 1;
                                Ok(())
                            });
                            assert!(updated.is_ok(), "{updated:?}");
                        }
                    })
                })
                .collect();
            for writer in writers {
                assert!(writer.join().is_ok());
            }
            writers_done.store(true, Ordering::SeqCst);
            assert!(reader.join().is_ok());
        });

        assert_eq!(account.card().added_at, 8 * 50);
    }

    #[test]
    fn marking_for_discard_again_keeps_the_marker_and_leaves_nothing_else() {
        let app = scratch_dir("marked-twice");
        let account = AccountDir::at(app.join("accounts").join("a"));

        let marked = account
            .mark_for_discard()
            .and_then(|()| account.mark_for_discard());

        assert!(marked.is_ok(), "{marked:?}");
        assert!(account.is_marked_for_discard());
        assert_eq!(
            std::fs::read_dir(account.path()).map(Iterator::count).ok(),
            Some(1)
        );
    }

    #[test]
    fn the_main_account_is_one_of_those_made_active_while_they_change() {
        let app = scratch_dir("active-changing");
        // What a launch would start without the marker, never made active.
        signed_in(&app.join("accounts").join("0"));
        let first = app.join("accounts").join("a");
        let second = app.join("accounts").join("b");
        signed_in(&first);
        signed_in(&second);
        let (first, second) = (AccountDir::at(first), AccountDir::at(second));
        let activated = set_active_account(&app, &second);
        assert!(activated.is_ok(), "{activated:?}");
        let switched_all = AtomicBool::new(false);

        std::thread::scope(|scope| {
            let reader = scope.spawn(|| {
                while !switched_all.load(Ordering::SeqCst) {
                    let main = main_account_dir(&app);
                    assert!(main == first || main == second, "{main:?}");
                }
            });
            for round in 0..200 {
                let active = if round % 2 == 0 { &first } else { &second };
                let activated = set_active_account(&app, active);
                assert!(activated.is_ok(), "{activated:?}");
            }
            switched_all.store(true, Ordering::SeqCst);
            assert!(reader.join().is_ok());
        });
    }

    #[test]
    fn writers_of_one_file_do_not_share_a_temporary_file() {
        let app = scratch_dir("atomic-writers");
        let path = app.join("file");

        std::thread::scope(|scope| {
            for writer in 0..8u8 {
                let path = &path;
                scope.spawn(move || {
                    for _ in 0..100 {
                        let written = write_atomically(path, &[writer; 4096]);
                        let refused_on_windows = cfg!(windows)
                            && matches!(&written, Err(error) if error.kind() == io::ErrorKind::PermissionDenied);
                        assert!(written.is_ok() || refused_on_windows, "{written:?}");
                    }
                });
            }
        });

        let contents = std::fs::read(&path).unwrap_or_default();
        assert_eq!(contents.len(), 4096);
        assert!(contents.iter().all(|byte| *byte == contents[0]));
        assert_eq!(std::fs::read_dir(&*app).map(Iterator::count).ok(), Some(1));
    }

    #[test]
    fn a_write_cut_short_does_not_keep_an_empty_account_directory() {
        let app = scratch_dir("interrupted-write");
        let account = AccountDir::at(app.join("accounts").join("a"));
        let prepared = std::fs::create_dir_all(account.path())
            .and_then(|()| std::fs::write(account.path().join("meteor_account.json.1.2.tmp"), "{"));
        assert!(prepared.is_ok(), "{prepared:?}");

        remove_if_empty(&account);

        assert!(!account.path().exists());
    }

    #[test]
    fn locking_does_not_bring_back_a_directory_that_is_gone() {
        let app = scratch_dir("lock-gone");
        let account = AccountDir::at(app.join("accounts").join("a"));

        assert!(matches!(account.lock(), Err(AccountLockError::Io(_))));
        assert!(!account.path().exists());
    }
}
