//! Files on disk that outgrow a budget: the least recently used go first,
//! except those leased to whoever reads them. A lease is taken before a file
//! is looked for, so eviction either removed it already or leaves it alone.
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
        Mutex, MutexGuard, PoisonError,
        atomic::{AtomicU64, Ordering},
    },
    time::SystemTime,
};

const PARTIAL_MARKER: &str = ".part";

/// One folder of copies and what is leased of it.
pub(super) struct DiskCache {
    folder: PathBuf,
    budget: u64,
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
    /// `None` until the folder was looked at.
    used: Option<u64>,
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
}

impl DiskCache {
    pub(super) fn new(folder: PathBuf, budget: u64) -> Self {
        Self {
            folder,
            budget,
            state: Mutex::default(),
            next_writer: AtomicU64::new(0),
        }
    }

    pub(super) fn budget(&self) -> u64 {
        self.budget
    }

    pub(super) fn path_of(&self, name: &str) -> PathBuf {
        self.folder.join(name)
    }

    /// Stable, as resuming finds what an earlier attempt got.
    pub(super) fn partial_path_of(&self, name: &str) -> PathBuf {
        self.folder.join(format!("{name}{PARTIAL_MARKER}"))
    }

    pub(super) fn fetched_path_of(&self, name: &str) -> PathBuf {
        self.folder.join(format!("{name}{PARTIAL_MARKER}.fetched"))
    }

    pub(super) fn decrypted_path_of(&self, name: &str) -> PathBuf {
        self.folder.join(format!("{name}{PARTIAL_MARKER}.plain"))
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
            let path = self.folder.join(format!("{name}{PARTIAL_MARKER}.{number}"));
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
            match &mut state.used {
                Some(used) => {
                    *used += size;
                    Some(*used)
                }
                None => None,
            }
        };
        if looked_at.is_none_or(|used| used > self.budget) {
            self.evict();
        }
    }

    /// Removes the least recently used files until the cache fits its budget,
    /// never one under a lease, which includes the one just fetched.
    fn evict(&self) {
        let Ok(entries) = std::fs::read_dir(&self.folder) else {
            return;
        };
        let mut files: Vec<(SystemTime, u64, PathBuf)> = entries
            .flatten()
            .filter(|entry| !entry.file_name().to_string_lossy().contains(PARTIAL_MARKER))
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
        let mut total: u64 = files.iter().map(|(_, size, _)| size).sum();
        files.sort();
        for (_, size, path) in files {
            if total <= self.budget {
                break;
            }
            // Holding the lock while removing keeps a lease from being taken
            // between the check and the removal.
            let state = self.state();
            if !state.is_leased(&path) && std::fs::remove_file(&path).is_ok() {
                total = total.saturating_sub(size);
            }
        }
        self.state().used = Some(total);
    }

    /// Leftovers of downloads that were running when the app last quit.
    pub(super) fn remove_partial_files(&self) {
        let Ok(entries) = std::fs::read_dir(&self.folder) else {
            return;
        };
        for entry in entries.flatten() {
            if entry.file_name().to_string_lossy().contains(PARTIAL_MARKER) {
                let _ = std::fs::remove_file(entry.path());
            }
        }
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
