//! `meteor_session.json`: the session of one account, and every process's way
//! of telling the others what became of its tokens.
//!
//! The file is the single source of truth for the tokens. Each process that
//! refreshes writes here while it holds the refresh lock, and whoever finds
//! its own tokens rejected looks here first. Its format is the one builds
//! before the SDK's removal wrote, which the golden files in
//! `tests/fixtures` hold on to.

use crate::private_files::create_private_file;
use crate::replaced_files::while_not_replaced;
use meteor_faults::crash_point;
use ruma::{OwnedDeviceId, OwnedUserId};
use serde::{Deserialize, Serialize};
use std::{
    fmt,
    fs::{self, File, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

pub const SESSION_FILE: &str = "meteor_session.json";
pub const SESSION_LOCK_FILE: &str = "meteor_session.lock";
pub const REFRESH_FLIGHT_LOCK_FILE: &str = "meteor_session.flight.lock";
pub const REFRESH_LOCK_FILE: &str = "meteor_session.refresh.lock";

static SESSION_TEMPORARY_FILES: AtomicU64 = AtomicU64::new(0);
static REFRESH_FLIGHTS: AtomicU64 = AtomicU64::new(0);

/// Who a session belongs to, which no token change touches.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionMeta {
    pub user_id: OwnedUserId,
    pub device_id: OwnedDeviceId,
}

/// What a session authenticates with.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionTokens {
    pub access_token: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub refresh_token: Option<String>,
    /// How long the server said the access token lasts, if it did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub access_token_expiry: Option<TokenExpiry>,
}

impl fmt::Debug for SessionTokens {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("SessionTokens")
            .field("refresh_token", &self.refresh_token.is_some())
            .field("access_token_expiry", &self.access_token_expiry)
            .finish_non_exhaustive()
    }
}

/// The lifetime the server gave an access token, counted from when its answer
/// came in, by the clock of the device: the session file is read by other
/// processes, which only share that clock.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TokenExpiry {
    issued_at_ms: u64,
    lifetime_ms: u64,
}

impl TokenExpiry {
    /// For a token whose answer just came in, given `lifetime` there.
    pub fn starting_now(lifetime: Duration) -> Self {
        Self::starting_at(SystemTime::now(), lifetime)
    }

    pub fn starting_at(issued_at: SystemTime, lifetime: Duration) -> Self {
        let since_epoch = issued_at.duration_since(UNIX_EPOCH).unwrap_or_default();
        Self {
            issued_at_ms: millis(since_epoch),
            lifetime_ms: millis(lifetime),
        }
    }

    pub fn lifetime(&self) -> Duration {
        Duration::from_millis(self.lifetime_ms)
    }

    /// Whether the token is due to be replaced ahead of its end. That is at
    /// half its lifetime, where DHCP renews a lease (RFC 2131) for the same
    /// reason: whatever lifetime the server picks, a token the app leaves
    /// behind has at least half of it left for the processes the system cuts
    /// short, like the notification service extension, while the app refreshes
    /// at most twice as often as the server makes it. A clock set back or
    /// forth only moves the refresh, which a rejected token still brings on.
    pub fn is_past_half_life(&self, now: SystemTime) -> bool {
        let now_ms = millis(now.duration_since(UNIX_EPOCH).unwrap_or_default());
        now_ms.saturating_sub(self.issued_at_ms) >= self.lifetime_ms / 2
    }
}

fn millis(duration: Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

/// A signed-in device and its tokens.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct UserSession {
    #[serde(flatten)]
    pub meta: SessionMeta,
    #[serde(flatten)]
    pub tokens: SessionTokens,
}

/// How a session was signed in, which decides how it refreshes.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum StoredAuthSession {
    Matrix(UserSession),
    OAuth {
        client_id: String,
        user_session: UserSession,
    },
}

impl StoredAuthSession {
    pub fn user_session(&self) -> &UserSession {
        match self {
            Self::Matrix(session) => session,
            Self::OAuth { user_session, .. } => user_session,
        }
    }

    pub fn meta(&self) -> &SessionMeta {
        &self.user_session().meta
    }

    pub fn tokens(&self) -> &SessionTokens {
        &self.user_session().tokens
    }

    pub fn set_tokens(&mut self, tokens: SessionTokens) {
        match self {
            Self::Matrix(session) => session.tokens = tokens,
            Self::OAuth { user_session, .. } => user_session.tokens = tokens,
        }
    }
}

/// The contents of `meteor_session.json`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredSession {
    pub homeserver_url: String,
    pub session: StoredAuthSession,
    /// The last tokens of this session that a write replaced with others.
    /// Every process that may refresh writes here, and a refresh lock can fail
    /// to exclude a process that was suspended mid-refresh: it can resume
    /// after another process refreshed the same token and overwrite the
    /// tokens that one obtained with ones the server has since revoked.
    /// Keeping the overwritten tokens lets
    /// [`SessionStore::adopt_other_tokens`] fall back to them instead of
    /// losing the session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replaced_tokens: Option<SessionTokens>,
    /// The refresh token of this session went out and no answer was stored.
    /// Whether the server took it is unknown, see [`SessionStore::begin_refresh`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub refresh_in_flight: Option<RefreshFlight>,
}

/// One attempt to spend a refresh token.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RefreshFlight {
    id: String,
}

/// What came of asking to spend the stored refresh token.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FlightStart {
    Started(RefreshFlight),
    /// Other tokens are stored by now: there is nothing to refresh.
    TokensMoved,
    /// This device's session is no longer stored.
    SignedOut,
}

/// What came of storing the answer to a [`RefreshFlight`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FlightEnd {
    Stored,
    /// The session file moved on without this flight, and stays as it is.
    Superseded,
}

/// What became of the stored session after the server rejected its tokens.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TokenAdoption {
    /// Nothing else is stored, so the session is really over.
    NoOtherTokens,
    /// The stored session now holds tokens that may still be valid.
    Adopted,
    /// The stored session could not be read or changed, which says nothing
    /// about the session itself.
    StorageFailed,
}

/// The session file of one account directory. All of it blocks on the file
/// system and on other processes, so async code runs it off the runtime
/// thread.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionStore {
    dir: PathBuf,
}

impl SessionStore {
    pub fn at(dir: impl Into<PathBuf>) -> Self {
        Self { dir: dir.into() }
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// The session, if it can be read and parsed.
    pub fn read(&self) -> Option<StoredSession> {
        self.parse().ok()?.ok()
    }

    /// The outer error is the file not being readable, which may pass; the
    /// inner one its contents, invalid encoding included, which can never be
    /// parsed.
    pub fn parse(&self) -> io::Result<Result<StoredSession, serde_json::Error>> {
        while_not_replaced(&self.dir.join(SESSION_LOCK_FILE), || self.parse_held())
    }

    /// Unlike [`Self::read`], tells a session that is not there or can never
    /// be parsed from a file that could not be read right now.
    pub fn load(&self) -> io::Result<Option<StoredSession>> {
        loaded(self.parse())
    }

    /// Whether a session file is there, whatever it holds.
    pub fn exists(&self) -> bool {
        while_not_replaced(&self.dir.join(SESSION_LOCK_FILE), || {
            self.dir.join(SESSION_FILE).is_file()
        })
    }

    /// [`Self::parse`] for the holder of [`Self::lock`], whom nobody can
    /// replace the file under, and who would wait for itself.
    fn parse_held(&self) -> io::Result<Result<StoredSession, serde_json::Error>> {
        let contents = fs::read(self.dir.join(SESSION_FILE))?;
        Ok(serde_json::from_slice(&contents))
    }

    fn read_held(&self) -> Option<StoredSession> {
        self.parse_held().ok()?.ok()
    }

    fn load_held(&self) -> io::Result<Option<StoredSession>> {
        loaded(self.parse_held())
    }

    /// Stores `session` and remembers which tokens that replaces.
    pub fn save(&self, homeserver_url: &str, session: StoredAuthSession) -> io::Result<()> {
        let _lock = self.lock()?;
        let previous = self.read_held();
        let refresh_in_flight = previous
            .as_ref()
            .filter(|previous| previous.session == session)
            .and_then(|previous| previous.refresh_in_flight.clone());
        let replaced_tokens = replaced_tokens_after_writing(previous, &session);
        self.write(&StoredSession {
            homeserver_url: homeserver_url.to_owned(),
            session,
            replaced_tokens,
            refresh_in_flight,
        })
    }

    /// Waits until no process is spending this session's refresh token, which
    /// is over when it stored what came of that or when it died: the kernel
    /// takes the lock from a process that is gone, and only from that. A
    /// suspended process keeps it, as it can still wake up and send its
    /// request, and the lease can't tell that from a dead one.
    ///
    /// Held from before [`Self::begin_refresh`] until the answer is stored.
    /// This only opens the file, which is all of it that touches the account's
    /// directory: [`hold_lock`] then does the waiting, which can take as long
    /// as a request of another process.
    pub fn flight_lock_file(&self) -> io::Result<File> {
        open_lock_file(&self.dir, REFRESH_FLIGHT_LOCK_FILE)
    }

    /// Records that `spent` is about to go to the server, unless the stored
    /// session no longer has those tokens. The caller holds
    /// [`Self::flight_lock_file`].
    ///
    /// A flight still on record then is one its process did not finish, whose
    /// process is gone or gave up on the answer. Going on replaces it: the
    /// token is the only way to learn what the server made of it, and tokens
    /// are only used once stored, so nothing can have used what that flight
    /// may have been issued, which is what servers treat a repeated token as
    /// theft for.
    pub fn begin_refresh(
        &self,
        meta: &SessionMeta,
        spent: &SessionTokens,
    ) -> io::Result<FlightStart> {
        let _lock = self.lock()?;
        let Some(mut stored) = self.load_held()?.filter(|s| s.session.meta() == meta) else {
            return Ok(FlightStart::SignedOut);
        };
        if stored.session.tokens() != spent {
            return Ok(FlightStart::TokensMoved);
        }
        let flight = RefreshFlight {
            id: format!(
                "{}-{}",
                std::process::id(),
                REFRESH_FLIGHTS.fetch_add(1, Ordering::Relaxed)
            ),
        };
        stored.refresh_in_flight = Some(flight.clone());
        self.write(&stored)?;
        Ok(FlightStart::Started(flight))
    }

    /// Stores what the server answered `flight` with. This is the fence on
    /// the answer: only the flight on record gets through, in one write with
    /// the end of the record.
    pub fn finish_refresh(
        &self,
        flight: &RefreshFlight,
        tokens: SessionTokens,
    ) -> io::Result<FlightEnd> {
        let _lock = self.lock()?;
        let Some(mut stored) = self
            .load_held()?
            .filter(|stored| stored.refresh_in_flight.as_ref() == Some(flight))
        else {
            return Ok(FlightEnd::Superseded);
        };
        let mut session = stored.session.clone();
        session.set_tokens(tokens);
        stored.replaced_tokens = replaced_tokens_after_writing(Some(stored.clone()), &session);
        stored.session = session;
        stored.refresh_in_flight = None;
        self.write(&stored)?;
        Ok(FlightEnd::Stored)
    }

    /// After the server rejected `rejected`, makes the stored session hold
    /// tokens that may still be valid: tokens another process stored since,
    /// or the ones a write of `rejected` replaced (see
    /// [`StoredSession::replaced_tokens`]). Adopting replaced tokens consumes
    /// them, so a session that is really revoked still ends.
    pub fn adopt_other_tokens(&self, rejected: &SessionTokens) -> TokenAdoption {
        let adopted = self.lock().and_then(|_lock| {
            let Some(mut stored) = self.load_held()? else {
                return Ok(TokenAdoption::NoOtherTokens);
            };
            if stored.session.tokens() != rejected {
                return Ok(TokenAdoption::Adopted);
            }
            let Some(replaced) = stored.replaced_tokens.take().filter(|t| t != rejected) else {
                return Ok(TokenAdoption::NoOtherTokens);
            };
            stored.session.set_tokens(replaced);
            stored.refresh_in_flight = None;
            self.write(&stored)?;
            Ok(TokenAdoption::Adopted)
        });
        adopted.unwrap_or_else(|error| {
            eprintln!("meteor: adopting the other stored session tokens failed: {error}");
            TokenAdoption::StorageFailed
        })
    }

    /// Every process that shares the session file holds this across its whole
    /// read, decision and write, until the returned file is dropped, or one
    /// process could commit a decision made on tokens another one has just
    /// replaced. The kernel releases it when its holder dies. It is only held
    /// for this local file access, never across a request, so nobody waits
    /// on it for long. The lock file only goes with its account, as a process
    /// could otherwise hold a lock on a file that the others no longer see.
    pub fn lock(&self) -> io::Result<File> {
        lock_file(&self.dir, SESSION_LOCK_FILE)
    }

    /// The caller holds [`Self::lock`]. Once this returns, the session is
    /// safe from a power cut too, so its tokens may be used.
    pub fn write(&self, stored: &StoredSession) -> io::Result<()> {
        let json = serde_json::to_string(stored).map_err(io::Error::other)?;
        let path = self.dir.join(SESSION_FILE);
        let tmp_path = path.with_extension(format!(
            "json.{}-{}.tmp",
            std::process::id(),
            SESSION_TEMPORARY_FILES.fetch_add(1, Ordering::Relaxed)
        ));
        replace_durably(&DiskFiles, &self.dir, &tmp_path, &path, json.as_bytes())
    }
}

fn loaded(
    parsed: io::Result<Result<StoredSession, serde_json::Error>>,
) -> io::Result<Option<StoredSession>> {
    match parsed {
        Ok(parsed) => Ok(parsed.ok()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// What replacing the session file does to the disk.
pub(crate) trait SessionFiles {
    fn write_new(&self, path: &Path, contents: &[u8]) -> io::Result<File>;
    fn sync_file(&self, file: &File) -> io::Result<()>;
    fn rename(&self, from: &Path, to: &Path) -> io::Result<()>;
    fn sync_dir(&self, dir: &Path) -> io::Result<()>;
}

pub(crate) struct DiskFiles;

impl SessionFiles for DiskFiles {
    /// Only this user may read the tokens, also after a refresh replaced a
    /// file someone made private by hand. The name is this process's, and it
    /// writes under the session lock, so a file already there was left by an
    /// earlier process of the same id that died before renaming it.
    fn write_new(&self, path: &Path, contents: &[u8]) -> io::Result<File> {
        let mut file = match create_private_file(path) {
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
                fs::remove_file(path)?;
                create_private_file(path)?
            }
            created => created?,
        };
        file.write_all(contents)?;
        Ok(file)
    }

    fn sync_file(&self, file: &File) -> io::Result<()> {
        file.sync_all()
    }

    fn rename(&self, from: &Path, to: &Path) -> io::Result<()> {
        fs::rename(from, to)
    }

    #[cfg(unix)]
    fn sync_dir(&self, dir: &Path) -> io::Result<()> {
        File::open(dir)?.sync_all()
    }

    /// Windows can't open a directory as a file, and its renames are journaled.
    #[cfg(not(unix))]
    fn sync_dir(&self, _dir: &Path) -> io::Result<()> {
        Ok(())
    }
}

/// A rename makes the new file visible whole, so a killed process never leaves
/// a truncated session behind. A power cut needs more: the contents have to be
/// on the disk before the rename, or the rename can survive without them, and
/// the rename after it, or tokens the server already moved on from come back.
pub(crate) fn replace_durably(
    files: &impl SessionFiles,
    dir: &Path,
    temporary: &Path,
    path: &Path,
    contents: &[u8],
) -> io::Result<()> {
    let renamed = files
        .write_new(temporary, contents)
        .and_then(|file| files.sync_file(&file))
        .and_then(|()| {
            crash_point!("net.session.write.before");
            files.rename(temporary, path)
        });
    if renamed.is_err() {
        let _ = fs::remove_file(temporary);
    }
    renamed?;
    files.sync_dir(dir)?;
    crash_point!("net.session.write.after");
    Ok(())
}

/// Writing the tokens already stored replaces nothing, so what they replaced
/// stays a valid fallback. A session of another account or device never
/// inherits tokens.
pub(crate) fn replaced_tokens_after_writing(
    previous: Option<StoredSession>,
    next: &StoredAuthSession,
) -> Option<SessionTokens> {
    let previous = previous.filter(|previous| previous.session.meta() == next.meta())?;
    if previous.session.tokens() == next.tokens() {
        previous.replaced_tokens
    } else {
        Some(previous.session.tokens().clone())
    }
}

/// Blocks until the kernel grants the lock on `name` in `dir`.
pub(crate) fn lock_file(dir: &Path, name: &str) -> io::Result<File> {
    hold_lock(open_lock_file(dir, name)?)
}

/// Fails with [`io::ErrorKind::NotFound`] without `dir`. Logging in makes that
/// directory, and from then on its absence means that the account is gone,
/// which a late write must not undo.
fn open_lock_file(dir: &Path, name: &str) -> io::Result<File> {
    OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(name))
}

/// Blocks until the kernel grants the lock on `file`.
pub(crate) fn hold_lock(file: File) -> io::Result<File> {
    loop {
        match file.lock() {
            Ok(()) => return Ok(file),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
}

#[cfg(test)]
#[path = "session_tests.rs"]
mod tests;
