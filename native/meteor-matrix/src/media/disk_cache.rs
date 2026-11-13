//! Files on disk that outgrow a budget: the least recently used go first,
//! except those leased to whoever reads them. A lease is taken before a file
//! is looked for, so eviction either removed it already or leaves it alone.
//!
//! A download under way reserves what it may write before it lands, which
//! counts against the budget like the copies do, and copies go to leave it
//! room. One nobody asked for is turned away when the reservations would add
//! up to more than the budget. One the user asked for never is: the folder
//! outgrows the budget for as long as it runs, and is back within it once it
//! landed. What a failed download left for the next attempt is a file like
//! any other.
//!
//! The copies are decrypted, so only this user may list or read them. Each
//! account has its own, in its own folder, which go when the account does.

use meteor_dto::{ErrorCode, HubError};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fmt::Write as _,
    fs::File,
    io::{self, Write as _},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, MutexGuard, PoisonError,
        atomic::{AtomicU64, Ordering},
    },
    time::SystemTime,
};

/// Starts the part of a file name that marks it as temporary. A copy is
/// named after a hex digest and maybe an alphanumeric extension, so no copy
/// has it in its name, whatever the sender called the file.
const TEMPORARY_MARKER: char = '~';
const PARTIAL_SUFFIX: &str = "part";
const FETCHED_SUFFIX: &str = "fetched";
const DECRYPTED_SUFFIX: &str = "plain";
const WRITER_SUFFIX: &str = "write";

/// What a file in the folder is to eviction.
#[derive(Debug, PartialEq, Eq)]
enum Kind<'a> {
    Copy,
    /// What a download of the copy named got, which the download reserved
    /// for as long as it ran.
    OfDownload(&'a str),
    /// Being written right now by a writer or an attempt of a download,
    /// which removes it itself.
    Working,
}

fn kind_of(file_name: &str) -> Kind<'_> {
    match file_name.split_once(TEMPORARY_MARKER) {
        None => Kind::Copy,
        Some((name, PARTIAL_SUFFIX | FETCHED_SUFFIX | DECRYPTED_SUFFIX)) => Kind::OfDownload(name),
        Some(_) => Kind::Working,
    }
}

#[cfg(test)]
pub(super) const EVICTION_COUNTED: &str = "media.cache.eviction_counted";

/// One folder of copies and what is leased of it.
pub(super) struct DiskCache {
    folder: PathBuf,
    budget: AtomicU64,
    state: Mutex<State>,
    next_writer: AtomicU64,
}

#[derive(Default)]
struct State {
    next_lease: u64,
    held: HashMap<u64, Lease>,
    /// Leases of isolates before this one are void: a hot restart dropped
    /// their players along with everything that would release them.
    port_generation: u32,
    /// What eviction may remove, `None` until the folder was looked at
    /// since a download last left something there.
    used: Option<u64>,
    /// Counts what came into the folder other than by eviction, so that an
    /// eviction that counted the folder before can tell its count is old.
    arrivals: u64,
    /// What the downloads under way may still write, by the copy they are
    /// of.
    reserved: HashMap<String, u64>,
}

struct Lease {
    path: PathBuf,
    /// The port generation of the isolate that took it, `None` outside
    /// commands.
    port: Option<u32>,
}

impl State {
    /// A lease of a newer isolate says that a hot restart happened. Nothing
    /// is evicted before a lease was taken, so the void ones can wait for it.
    fn enter_port_generation(&mut self, port: Option<u32>) -> Result<(), HubError> {
        let Some(port) = port else { return Ok(()) };
        if port < self.port_generation {
            return Err(HubError::new(
                ErrorCode::SessionEnded,
                "The isolate that asked has been replaced",
            ));
        }
        if port > self.port_generation {
            self.port_generation = port;
            self.held
                .retain(|_, lease| lease.port.is_none_or(|held| held >= port));
        }
        Ok(())
    }

    fn is_leased(&self, path: &Path) -> bool {
        self.held.values().any(|lease| lease.path == path)
    }

    fn reserved_total(&self) -> u64 {
        self.reserved.values().sum()
    }

    /// Whether nothing holds on to the file at `path`.
    fn may_remove(&self, path: &Path) -> bool {
        if self.is_leased(path) {
            return false;
        }
        let name = path.file_name().unwrap_or_default().to_string_lossy();
        match kind_of(&name) {
            Kind::Copy => true,
            Kind::OfDownload(name) => !self.reserved.contains_key(name),
            Kind::Working => false,
        }
    }

    fn arrived(&mut self) {
        self.arrivals += 1;
    }
}

impl DiskCache {
    pub(super) fn new(folder: PathBuf, budget: u64) -> Self {
        Self {
            folder,
            budget: AtomicU64::new(budget),
            state: Mutex::default(),
            next_writer: AtomicU64::new(0),
        }
    }

    pub(super) fn budget(&self) -> u64 {
        self.budget.load(Ordering::Relaxed)
    }

    #[cfg(test)]
    pub(super) fn set_budget(&self, budget: u64) {
        self.budget.store(budget, Ordering::Relaxed);
    }

    pub(super) fn path_of(&self, name: &str) -> PathBuf {
        self.folder.join(name)
    }

    /// Stable, as resuming finds what an earlier attempt got.
    pub(super) fn partial_path_of(&self, name: &str) -> PathBuf {
        self.folder
            .join(format!("{name}{TEMPORARY_MARKER}{PARTIAL_SUFFIX}"))
    }

    pub(super) fn fetched_path_of(&self, name: &str) -> PathBuf {
        self.folder
            .join(format!("{name}{TEMPORARY_MARKER}{FETCHED_SUFFIX}"))
    }

    pub(super) fn decrypted_path_of(&self, name: &str) -> PathBuf {
        self.folder
            .join(format!("{name}{TEMPORARY_MARKER}{DECRYPTED_SUFFIX}"))
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(super) fn lease(&self, path: &Path, port: Option<u32>) -> Result<u64, HubError> {
        let mut state = self.state();
        state.enter_port_generation(port)?;
        state.next_lease += 1;
        let id = state.next_lease;
        state.held.insert(
            id,
            Lease {
                path: path.to_path_buf(),
                port,
            },
        );
        Ok(id)
    }

    /// Releasing twice is harmless.
    pub(super) fn release(&self, lease: u64) {
        self.state().held.remove(&lease);
    }

    /// Sets `bytes` of the budget aside for the download of the copy `name`,
    /// of which only one runs at a time. `None` if nobody asked for it and
    /// the downloads under way leave the budget no room for it.
    pub(super) fn reserve(
        self: &Arc<Self>,
        name: &str,
        bytes: u64,
        wanted: Wanted,
    ) -> Option<Reserved> {
        let mut reserved = Reserved {
            cache: self.clone(),
            name: name.to_owned(),
            wanted,
        };
        self.state().reserved.insert(name.to_owned(), 0);
        (reserved.cover(bytes) != Cover::Refused).then_some(reserved)
    }

    /// Removes copies until what is reserved fits beside them.
    pub(super) fn make_room(&self) {
        if self.lacks_room() {
            self.evict();
        }
    }

    pub(super) fn lacks_room(&self) -> bool {
        let state = self.state();
        state
            .used
            .is_none_or(|used| used.saturating_add(state.reserved_total()) > self.budget())
    }

    #[cfg(test)]
    pub(super) fn is_leased(&self, path: &Path) -> bool {
        self.state().is_leased(path)
    }

    pub(super) fn prepare(&self) -> io::Result<()> {
        create_private_folder(&self.folder)
    }

    /// What is stored under `name`, read under a lease so that eviction
    /// cannot take it away halfway.
    pub(super) fn read(&self, name: &str) -> Option<Vec<u8>> {
        let path = self.path_of(name);
        let lease = self.lease(&path, None).ok()?;
        let bytes = std::fs::read(&path).ok();
        if bytes.is_some() {
            touch(&path);
        }
        self.release(lease);
        bytes
    }

    pub(super) fn remove(&self, name: &str) {
        let path = self.path_of(name);
        let Ok(metadata) = std::fs::metadata(&path) else {
            return;
        };
        if std::fs::remove_file(&path).is_ok()
            && let Some(used) = &mut self.state().used
        {
            *used = used.saturating_sub(metadata.len());
        }
    }

    /// A crash leaves no half a file under `name`: the bytes land under it
    /// complete, or not at all.
    pub(super) fn store(&self, name: &str, bytes: &[u8]) -> io::Result<()> {
        let mut writer = self.writer(name)?;
        writer.write(bytes)?;
        writer.publish()
    }

    /// A file of its own for one writer, as others may be storing `name`
    /// right now and only what is finished may land under it. A crash may
    /// have left the number taken.
    fn writer(&self, name: &str) -> io::Result<Writer<'_>> {
        self.prepare()?;
        loop {
            let number = self.next_writer.fetch_add(1, Ordering::Relaxed);
            let path = self
                .folder
                .join(format!("{name}{TEMPORARY_MARKER}{WRITER_SUFFIX}.{number}"));
            match create_private_file(&path) {
                Ok(file) => {
                    return Ok(Writer {
                        cache: self,
                        name: name.to_owned(),
                        path,
                        file,
                        written: 0,
                        published: false,
                    });
                }
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(error),
            }
        }
    }

    /// Accounts for a file that just landed in the folder, and makes room
    /// once that took the folder over its budget.
    pub(super) fn grew_by(&self, size: u64) {
        let looked_at = {
            let mut state = self.state();
            state.arrived();
            match &mut state.used {
                Some(used) => {
                    *used += size;
                    Some(*used)
                }
                None => None,
            }
        };
        if looked_at.is_none() {
            self.evict();
        } else {
            self.make_room();
        }
    }

    /// Removes the least recently used files until the cache and what is
    /// reserved fit the budget, never one under a lease, which includes the
    /// one just fetched, nor what a download under way works on.
    fn evict(&self) {
        // A count of the folder taken before something else came into it
        // would leave that out, so it is taken again.
        loop {
            let arrivals = self.state().arrivals;
            let Some(total) = self.evict_counting() else {
                return;
            };
            #[cfg(test)]
            crate::crypto::pause::at_while_blocking(EVICTION_COUNTED);
            let mut state = self.state();
            if state.arrivals == arrivals {
                state.used = Some(total);
                return;
            }
        }
    }

    /// What is left after removing files, `None` if the folder cannot be
    /// read.
    fn evict_counting(&self) -> Option<u64> {
        let entries = std::fs::read_dir(&self.folder).ok()?;
        let mut files: Vec<(SystemTime, u64, PathBuf)> = entries
            .flatten()
            .filter_map(|entry| {
                let metadata = entry.metadata().ok()?;
                metadata.is_file().then(|| {
                    (
                        metadata.modified().unwrap_or(SystemTime::UNIX_EPOCH),
                        metadata.len(),
                        entry.path(),
                    )
                })
            })
            .collect();
        let room = {
            let state = self.state();
            // What a download under way works on is part of what it reserved.
            files.retain(|(_, _, path)| state.may_remove(path) || state.is_leased(path));
            self.budget().saturating_sub(state.reserved_total())
        };
        let mut total: u64 = files.iter().map(|(_, size, _)| size).sum();
        files.sort();
        for (_, size, path) in files {
            if total <= room {
                break;
            }
            // Holding the lock while removing keeps a lease or a reservation
            // from being taken between the check and the removal.
            let state = self.state();
            if state.may_remove(&path) && std::fs::remove_file(&path).is_ok() {
                total = total.saturating_sub(size);
            }
        }
        Some(total)
    }

    /// Leftovers of downloads that were running when the app last quit.
    pub(super) fn remove_partial_files(&self) {
        self.remove_leftovers_of_earlier_builds();
        let Ok(entries) = std::fs::read_dir(&self.folder) else {
            return;
        };
        for entry in entries.flatten() {
            if entry
                .file_name()
                .to_string_lossy()
                .contains(TEMPORARY_MARKER)
            {
                let _ = std::fs::remove_file(entry.path());
            }
        }
    }
}

/// Temporary, until the official release (tracked in #314): builds before
/// #792 marked temporary files with `.part`, which an extension the sender
/// chose can also be. Their leftovers go once, on the first start of this
/// build, which leaves a mark beside the folder so that later copies with
/// such an extension stay.
const OLD_PARTIAL_MARKER: &str = ".part";
const OLD_LEFTOVERS_GONE_SUFFIX: &str = "old-leftovers-gone";

impl DiskCache {
    fn remove_leftovers_of_earlier_builds(&self) {
        let mut mark = self.folder.clone().into_os_string();
        mark.push(format!(".{OLD_LEFTOVERS_GONE_SUFFIX}"));
        let mark = PathBuf::from(mark);
        if mark.exists() {
            return;
        }
        if let Ok(entries) = std::fs::read_dir(&self.folder) {
            for entry in entries.flatten() {
                let path = entry.path();
                let old = entry
                    .file_name()
                    .to_string_lossy()
                    .contains(OLD_PARTIAL_MARKER);
                let state = self.state();
                if old && !state.is_leased(&path) {
                    let _ = std::fs::remove_file(&path);
                }
            }
        }
        let _ = create_private_file(&mark);
    }
}

/// Whether the user waits for a download, which the budget then does not
/// stand in the way of.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Wanted {
    ByTheUser,
    ByNobody,
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Cover {
    Held,
    /// Copies may have to go for it, see [`DiskCache::make_room`].
    Raised,
    Refused,
}

/// A share of the budget that a download holds until it ends, however it
/// ends.
pub(super) struct Reserved {
    cache: Arc<DiskCache>,
    name: String,
    wanted: Wanted,
}

impl Reserved {
    /// Raises the share to `bytes` if it is less, unless nobody asked for
    /// the download and the budget does not hold that beside the others.
    pub(super) fn cover(&mut self, bytes: u64) -> Cover {
        let mut state = self.cache.state();
        let held = state.reserved.get(&self.name).copied().unwrap_or(0);
        if bytes <= held {
            return Cover::Held;
        }
        let others = state.reserved_total() - held;
        if self.wanted == Wanted::ByNobody && others.saturating_add(bytes) > self.cache.budget() {
            return Cover::Refused;
        }
        state.reserved.insert(self.name.clone(), bytes);
        Cover::Raised
    }
}

impl Drop for Reserved {
    fn drop(&mut self) {
        let mut state = self.cache.state();
        state.reserved.remove(&self.name);
        // What the download left is a file of the folder from here on.
        state.used = None;
        state.arrived();
    }
}

/// One writer's way to a stored copy. What it doesn't publish goes with it.
struct Writer<'a> {
    cache: &'a DiskCache,
    name: String,
    path: PathBuf,
    file: File,
    written: u64,
    published: bool,
}

impl Writer<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<()> {
        self.file.write_all(bytes)?;
        self.written += bytes.len() as u64;
        Ok(())
    }

    fn publish(mut self) -> io::Result<()> {
        std::fs::rename(&self.path, self.cache.path_of(&self.name))?;
        self.published = true;
        self.cache.grew_by(self.written);
        Ok(())
    }
}

impl Drop for Writer<'_> {
    fn drop(&mut self) {
        if !self.published {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

/// Marks a file as just handed out, so eviction keeps it longest.
pub(super) fn touch(path: &Path) {
    if let Ok(file) = File::options().append(true).open(path) {
        let _ = file.set_modified(SystemTime::now());
    }
}

pub(super) fn hex(bytes: &[u8]) -> String {
    bytes.iter().fold(String::new(), |mut text, byte| {
        let _ = write!(text, "{byte:02x}");
        text
    })
}

/// A digest of `canonical`, which names a stored copy.
pub(super) fn digest_name(canonical: &[u8]) -> String {
    hex(&Sha256::digest(canonical)[..20])
}

/// Only this user may list or read the copies, which are decrypted.
pub(super) fn create_private_folder(folder: &Path) -> io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
        builder.mode(0o700);
        builder.create(folder)?;
        // Tightens a folder made before, as `mode` only applies to new ones.
        std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o700))
    }
    #[cfg(not(unix))]
    builder.create(folder)
}

/// Creates a file only this user can read, failing if `path` exists. Even a
/// symbolic link there stops it, so nothing planted can redirect the write.
pub(super) fn create_private_file(path: &Path) -> io::Result<File> {
    let mut options = File::options();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)
}

#[cfg(test)]
#[path = "disk_cache_tests.rs"]
mod tests;
