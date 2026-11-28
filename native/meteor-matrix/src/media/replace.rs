//! Replaces a file the user chose to save to with a complete one, so a save
//! that is cancelled or fails leaves a file the user had there as it was.
//!
//! The new file is written next to the destination and renamed onto it,
//! which the XDG document portal allows in the folder of a file it handed
//! out. The macOS sandbox grants the chosen file alone, so there it is
//! written in the folder macOS hands out for replacing items on the
//! destination's volume. Where neither is possible it is renamed from a
//! private folder of the app, and where that crosses file systems or is
//! refused too, the destination is written in place from the finished copy,
//! in one go that a cancel no longer stops: only an error writing it then
//! loses what was there.
//!
//! A rename puts a new file in the old one's place rather than new contents
//! into the old file. The new file takes over the old one's permission bits,
//! but not its owner, ACLs or extended attributes (macOS tags, SELinux
//! labels), nor on Windows its alternate data streams, and other hard links
//! to the old file keep the old contents. That is the price of never leaving
//! the user half a file.

use super::{
    disk_cache::{create_private_file, create_private_folder},
    fetch::COPY_CHUNK_SIZE,
};
use crate::crypto::pause;
use std::{
    fs::File,
    io::{self, ErrorKind, Read, Write},
    path::{Path, PathBuf},
};

/// Slows down writing the destination, so a test can act while it runs.
#[cfg(test)]
#[derive(Default)]
pub(super) struct SaveChunkPause(std::sync::atomic::AtomicU64);

#[cfg(test)]
impl SaveChunkPause {
    pub(super) fn set(millis: u64) {
        crate::testing::scope::part::<Self>()
            .0
            .store(millis, std::sync::atomic::Ordering::Relaxed);
    }

    fn millis() -> u64 {
        crate::testing::scope::part::<Self>()
            .0
            .load(std::sync::atomic::Ordering::Relaxed)
    }
}

/// Stands in for the folder macOS hands out for replacing a file, so tests
/// elsewhere go the way the sandbox makes saves go.
#[cfg(test)]
#[derive(Default)]
pub(super) struct ReplacementFolderStandIn(std::sync::Mutex<StandInFolders>);

#[cfg(test)]
#[derive(Default)]
struct StandInFolders {
    base: Option<PathBuf>,
    handed_out: Vec<PathBuf>,
}

#[cfg(test)]
impl ReplacementFolderStandIn {
    fn with<R>(use_folders: impl FnOnce(&mut StandInFolders) -> R) -> R {
        let part = crate::testing::scope::part::<Self>();
        let mut folders = part
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        use_folders(&mut folders)
    }

    /// Hands out new folders under `base` from now on.
    pub(super) fn set(base: PathBuf) {
        Self::with(|folders| folders.base = Some(base));
    }

    pub(super) fn handed_out() -> Vec<PathBuf> {
        Self::with(|folders| folders.handed_out.clone())
    }

    fn folder() -> Option<PathBuf> {
        Self::with(|folders| {
            let folder = folders.base.as_ref()?.join(random_hex().ok()?);
            std::fs::create_dir_all(&folder).ok()?;
            folders.handed_out.push(folder.clone());
            Some(folder)
        })
    }
}

pub(super) const WRITING_A_SAVED_CHUNK: &str = "media.save.write";
pub(super) const WROTE_A_SAVED_CHUNK: &str = "media.save.wrote";
pub(super) const WROTE_THE_SAVED_FILE: &str = "media.save.synced";
pub(super) const STAGING_BESIDE: &str = "media.save.beside";
pub(super) const NOTING_A_STAGED_FILE: &str = "media.save.note";
pub(super) const RENAMING_ACROSS_VOLUMES: &str = "media.save.rename";
pub(super) const OPENING_THE_DESTINATION: &str = "media.save.open";
pub(super) const SYNCING_THE_FOLDER: &str = "media.save.sync-folder";
pub(super) const REPLACED_THE_DESTINATION: &str = "media.save.replaced";

/// Ends the name of a file a save writes next to the destination, so what a
/// crash left there is told apart from the user's own files.
const STAGED_SUFFIX: &str = ".meteor-saving";

pub(super) struct ReplacePlaces<'a> {
    /// Names the files saves write outside the app's own folders until they
    /// are gone.
    pub journal: &'a Path,
    /// Of this save alone, for when the destination's folder takes no new
    /// file.
    pub private_folder: &'a Path,
}

#[derive(Debug)]
pub(super) enum ReplaceError<E> {
    /// Reading what to save.
    Input(io::Error),
    /// Writing where the user chose to save.
    Destination(io::Error),
    /// Writing the app's own files.
    Local(io::Error),
    /// Whoever heard of the progress said to stop.
    Stopped(E),
}

/// Where a save goes when the user chose a link: renaming onto the link
/// would replace the link rather than the file it points to.
pub(super) fn followed_link(destination: PathBuf) -> PathBuf {
    match destination.symlink_metadata() {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            match std::fs::canonicalize(&destination) {
                Ok(target) => target,
                // A link to a file that is not there yet: the save makes it,
                // as writing through the link would.
                Err(_) => match std::fs::read_link(&destination) {
                    Ok(link) => match destination.parent() {
                        Some(folder) => folder.join(link),
                        None => link,
                    },
                    Err(_) => destination,
                },
            }
        }
        _ => destination,
    }
}

/// Replaces `target`, which [`followed_link`] gave, with what `input` holds.
/// `written` hears how much is written and can stop it until the target is
/// replaced. Tells whether there was a file it replaced.
pub(super) fn replace_file<E>(
    target: &Path,
    input: &mut impl Read,
    places: &ReplacePlaces,
    mut written: impl FnMut(u64) -> Result<(), E>,
) -> Result<bool, ReplaceError<E>> {
    refuse_unwritable(target).map_err(ReplaceError::Destination)?;
    let mut staged = StagedFile::create(target, places).map_err(|error| match error {
        Unstaged::Journal(error) => ReplaceError::Local(error),
        Unstaged::Folder(error) => ReplaceError::Destination(error),
    })?;
    let mut buffer = vec![0u8; COPY_CHUNK_SIZE];
    let mut transferred = 0u64;
    loop {
        let read = input.read(&mut buffer).map_err(ReplaceError::Input)?;
        if read == 0 {
            break;
        }
        staged
            .write_all(&buffer[..read])
            .map_err(ReplaceError::Destination)?;
        transferred += read as u64;
        #[cfg(test)]
        std::thread::sleep(std::time::Duration::from_millis(SaveChunkPause::millis()));
        pause::at_while_blocking(WROTE_A_SAVED_CHUNK);
        written(transferred).map_err(ReplaceError::Stopped)?;
    }
    staged.sync_all().map_err(ReplaceError::Destination)?;
    pause::at_while_blocking(WROTE_THE_SAVED_FILE);
    // Syncing a large file to a slow disk takes a while, and a cancel meanwhile
    // still keeps what was there.
    written(transferred).map_err(ReplaceError::Stopped)?;

    let existed = target.symlink_metadata().is_ok();
    let Err(unreplaced) = staged.replace(target) else {
        pause::at_while_blocking(REPLACED_THE_DESTINATION);
        return Ok(existed);
    };
    let Unreplaced { staged, error } = *unreplaced;
    let may_write_in_place = !staged.is_beside
        && matches!(
            error.kind(),
            ErrorKind::CrossesDevices | ErrorKind::PermissionDenied
        );
    if !may_write_in_place {
        return Err(ReplaceError::Destination(error));
    }
    written(transferred).map_err(ReplaceError::Stopped)?;
    write_in_place(&staged.path, target).map_err(ReplaceError::Destination)?;
    Ok(existed)
}

/// A file the user may not write is not replaced, as it was not when saves
/// wrote it in place, even where its folder lets a rename replace it.
fn refuse_unwritable(target: &Path) -> io::Result<()> {
    match File::options().write(true).open(target) {
        Ok(_) => Ok(()),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

/// Overwrites `target` with what `staged` holds, for when it cannot be
/// renamed onto it. A failure removes the target only once this truncated or
/// made it: until then it is the user's file as it was.
fn write_in_place(staged: &Path, target: &Path) -> io::Result<()> {
    let mut reader = File::open(staged)?;
    if pause::fails(OPENING_THE_DESTINATION) {
        return Err(ErrorKind::PermissionDenied.into());
    }
    let mut writer = File::create(target)?;
    let written = io::copy(&mut reader, &mut writer).and_then(|_| writer.sync_all());
    if written.is_err() {
        drop(writer);
        let _ = std::fs::remove_file(target);
    }
    written
}

/// The complete file being written before it replaces the destination,
/// removed on drop unless it did.
struct StagedFile {
    path: PathBuf,
    file: Option<File>,
    /// Names `path` for [`remove_staged_leftovers`] until the file is gone.
    journal_entry: Option<PathBuf>,
    /// The folder macOS made for it, which goes with it.
    own_folder: Option<PathBuf>,
    /// In the destination's folder, where nothing but a rename is needed.
    is_beside: bool,
}

enum Unstaged {
    Journal(io::Error),
    Folder(io::Error),
}

struct Unreplaced {
    staged: StagedFile,
    error: io::Error,
}

impl StagedFile {
    fn create(target: &Path, places: &ReplacePlaces) -> Result<Self, Unstaged> {
        let Some(name) = target.file_name() else {
            return Err(Unstaged::Folder(ErrorKind::InvalidInput.into()));
        };
        let name = name.to_string_lossy();
        let folder = match target.parent() {
            Some(folder) if !folder.as_os_str().is_empty() => folder,
            _ => Path::new("."),
        };
        let beside = if pause::fails(STAGING_BESIDE) {
            Err(Unstaged::Folder(ErrorKind::PermissionDenied.into()))
        } else {
            Self::in_folder(folder, &name, places.journal)
        };
        let staged = match beside {
            Ok(mut staged) => {
                staged.is_beside = true;
                Ok(staged)
            }
            Err(Unstaged::Folder(error)) if error.kind() == ErrorKind::PermissionDenied => {
                match Self::in_replacement_folder(target, &name, places.journal) {
                    Some(staged) => staged,
                    None => Self::private(places.private_folder),
                }
            }
            Err(error) => Err(error),
        }?;
        // Replacing a file keeps who may read it.
        #[cfg(unix)]
        if let (Ok(metadata), Some(file)) = (std::fs::metadata(target), &staged.file) {
            let _ = file.set_permissions(metadata.permissions());
        }
        Ok(staged)
    }

    fn in_folder(folder: &Path, name: &str, journal: &Path) -> Result<Self, Unstaged> {
        create_private_folder(journal).map_err(Unstaged::Journal)?;
        loop {
            let path = folder.join(staged_name(name).map_err(Unstaged::Journal)?);
            let journal_entry = record_staged(journal, &path).map_err(Unstaged::Journal)?;
            match create_hidden(&path) {
                Ok(file) => {
                    return Ok(Self {
                        path,
                        file: Some(file),
                        journal_entry: Some(journal_entry),
                        own_folder: None,
                        is_beside: false,
                    });
                }
                Err(error) => {
                    let _ = std::fs::remove_file(journal_entry);
                    if error.kind() != ErrorKind::AlreadyExists {
                        return Err(Unstaged::Folder(error));
                    }
                }
            }
        }
    }

    /// `None` when there is no such folder or it takes no file either.
    fn in_replacement_folder(
        target: &Path,
        name: &str,
        journal: &Path,
    ) -> Option<Result<Self, Unstaged>> {
        let folder = replacement_folder(target)?;
        match Self::in_folder(&folder, name, journal) {
            Ok(mut staged) => {
                staged.own_folder = Some(folder);
                Some(Ok(staged))
            }
            Err(error) => {
                let _ = std::fs::remove_dir(&folder);
                match error {
                    Unstaged::Journal(_) => Some(Err(error)),
                    Unstaged::Folder(_) => None,
                }
            }
        }
    }

    fn private(folder: &Path) -> Result<Self, Unstaged> {
        let path = folder.join("staged");
        Ok(Self {
            file: Some(File::create(&path).map_err(Unstaged::Journal)?),
            path,
            journal_entry: None,
            own_folder: None,
            is_beside: false,
        })
    }

    fn write_all(&mut self, bytes: &[u8]) -> io::Result<()> {
        if pause::fails(WRITING_A_SAVED_CHUNK) {
            return Err(ErrorKind::StorageFull.into());
        }
        match &mut self.file {
            Some(file) => file.write_all(bytes),
            None => Err(ErrorKind::BrokenPipe.into()),
        }
    }

    fn sync_all(&self) -> io::Result<()> {
        match &self.file {
            Some(file) => file.sync_all(),
            None => Err(ErrorKind::BrokenPipe.into()),
        }
    }

    fn replace(mut self, target: &Path) -> Result<(), Box<Unreplaced>> {
        // Windows renames no file that is still open.
        self.file = None;
        #[cfg(windows)]
        unhide(&self.path, target);
        let renamed = if pause::fails(RENAMING_ACROSS_VOLUMES) {
            Err(ErrorKind::CrossesDevices.into())
        } else {
            std::fs::rename(&self.path, target)
        };
        match renamed {
            Ok(()) => {
                self.path = PathBuf::new();
                // Until the folder is on disk, a crash can undo the rename
                // and leave the staged file, which the entry still names for
                // the next start.
                if self.journal_entry.is_some()
                    && (pause::fails(SYNCING_THE_FOLDER) || sync_folder_of(target).is_err())
                {
                    self.journal_entry = None;
                }
                Ok(())
            }
            Err(error) => Err(Box::new(Unreplaced {
                staged: self,
                error,
            })),
        }
    }
}

impl Drop for StagedFile {
    fn drop(&mut self) {
        self.file = None;
        if !self.path.as_os_str().is_empty() {
            let _ = std::fs::remove_file(&self.path);
        }
        if let Some(entry) = self.journal_entry.take() {
            let _ = std::fs::remove_file(entry);
        }
        if let Some(folder) = self.own_folder.take() {
            let _ = std::fs::remove_dir(folder);
        }
    }
}

/// Explorer shows files whose names start with a dot; this one stays out of
/// sight while it is written.
#[cfg(windows)]
fn create_hidden(path: &Path) -> io::Result<File> {
    use std::os::windows::fs::OpenOptionsExt;
    File::options()
        .write(true)
        .create_new(true)
        .attributes(windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_HIDDEN)
        .open(path)
}

#[cfg(not(windows))]
fn create_hidden(path: &Path) -> io::Result<File> {
    File::options().write(true).create_new(true).open(path)
}

/// Gives the staged file the attributes of the file it replaces, or of a new
/// one, so that it does not stay hidden.
#[cfg(windows)]
fn unhide(staged: &Path, target: &Path) {
    use std::os::windows::{ffi::OsStrExt, fs::MetadataExt};
    use windows_sys::Win32::Storage::FileSystem::{
        FILE_ATTRIBUTE_ARCHIVE, FILE_ATTRIBUTE_HIDDEN, SetFileAttributesW,
    };
    let attributes = match std::fs::metadata(target) {
        Ok(metadata) => metadata.file_attributes(),
        Err(_) => FILE_ATTRIBUTE_ARCHIVE,
    };
    let wide: Vec<u16> = staged.as_os_str().encode_wide().chain([0]).collect();
    // SAFETY: `wide` is a NUL-terminated path that outlives the call.
    unsafe { SetFileAttributesW(wide.as_ptr(), attributes & !FILE_ATTRIBUTE_HIDDEN) };
}

#[cfg(unix)]
fn sync_folder_of(target: &Path) -> io::Result<()> {
    let folder = match target.parent() {
        Some(folder) if !folder.as_os_str().is_empty() => folder,
        _ => Path::new("."),
    };
    File::open(folder)?.sync_all()
}

/// NTFS journals the rename itself.
#[cfg(not(unix))]
fn sync_folder_of(_target: &Path) -> io::Result<()> {
    Ok(())
}

/// The folder macOS hands out for replacing `target`, on its volume and one
/// the sandbox lets the app write, as documents being saved use.
fn replacement_folder(target: &Path) -> Option<PathBuf> {
    #[cfg(test)]
    if let Some(folder) = ReplacementFolderStandIn::folder() {
        return Some(folder);
    }
    platform_replacement_folder(target)
}

#[cfg(target_os = "macos")]
fn platform_replacement_folder(target: &Path) -> Option<PathBuf> {
    use objc2_foundation::{NSFileManager, NSSearchPathDirectory, NSSearchPathDomainMask, NSURL};
    // Only the volume of the URL counts, and a new file has none yet.
    let on_volume = if target.exists() {
        target
    } else {
        target.parent()?
    };
    let url = NSURL::from_file_path(on_volume)?;
    let manager = NSFileManager::defaultManager();
    let folder = manager.URLForDirectory_inDomain_appropriateForURL_create_error(
        NSSearchPathDirectory::ItemReplacementDirectory,
        NSSearchPathDomainMask::UserDomainMask,
        Some(&url),
        true,
    );
    folder.ok()?.to_file_path()
}

#[cfg(not(target_os = "macos"))]
fn platform_replacement_folder(_target: &Path) -> Option<PathBuf> {
    None
}

fn random_hex() -> io::Result<String> {
    let mut random = [0u8; 8];
    getrandom::fill(&mut random).map_err(io::Error::other)?;
    Ok(random.iter().map(|byte| format!("{byte:02x}")).collect())
}

/// A hidden name that no file in its folder has yet, starting like the
/// destination's so the user can tell what it belongs to.
fn staged_name(destination_name: &str) -> io::Result<String> {
    let start: String = destination_name.chars().take(32).collect();
    Ok(format!(".{start}.{}{STAGED_SUFFIX}", random_hex()?))
}

/// Notes `staged` in the account's journal before it is created, so a crash
/// that leaves it in the user's folder does not leave it for good.
fn record_staged(journal: &Path, staged: &Path) -> io::Result<PathBuf> {
    if pause::fails(NOTING_A_STAGED_FILE) {
        return Err(ErrorKind::PermissionDenied.into());
    }
    let entry = journal.join(random_hex()?);
    let mut file = create_private_file(&entry)?;
    let written = file
        .write_all(&path_bytes(staged))
        .and_then(|()| file.sync_all());
    if let Err(error) = written {
        let _ = std::fs::remove_file(&entry);
        return Err(error);
    }
    Ok(entry)
}

/// Removes what saves that were cut short left outside the app's folders.
pub(super) fn remove_staged_leftovers(journal: &Path) {
    let entries = std::fs::read_dir(journal).into_iter().flatten().flatten();
    for entry in entries {
        let entry = entry.path();
        if let Ok(bytes) = std::fs::read(&entry) {
            let staged = path_of_bytes(bytes);
            if is_staged_file(&staged) {
                let _ = std::fs::remove_file(staged);
            }
        }
        let _ = std::fs::remove_file(entry);
    }
}

/// Only what a save names as it does, so an entry that names anything else
/// removes nothing.
fn is_staged_file(path: &Path) -> bool {
    let named_so = path.file_name().is_some_and(|name| {
        let name = name.to_string_lossy();
        name.starts_with('.') && name.ends_with(STAGED_SUFFIX)
    });
    named_so
        && path
            .symlink_metadata()
            .is_ok_and(|metadata| metadata.is_file())
}

#[cfg(unix)]
fn path_bytes(path: &Path) -> Vec<u8> {
    std::os::unix::ffi::OsStrExt::as_bytes(path.as_os_str()).to_vec()
}

#[cfg(unix)]
fn path_of_bytes(bytes: Vec<u8>) -> PathBuf {
    PathBuf::from(<std::ffi::OsString as std::os::unix::ffi::OsStringExt>::from_vec(bytes))
}

#[cfg(windows)]
fn path_bytes(path: &Path) -> Vec<u8> {
    std::os::windows::ffi::OsStrExt::encode_wide(path.as_os_str())
        .flat_map(u16::to_le_bytes)
        .collect()
}

#[cfg(windows)]
fn path_of_bytes(bytes: Vec<u8>) -> PathBuf {
    let wide: Vec<u16> = bytes
        .as_chunks::<2>()
        .0
        .iter()
        .map(|pair| u16::from_le_bytes(*pair))
        .collect();
    PathBuf::from(<std::ffi::OsString as std::os::windows::ffi::OsStringExt>::from_wide(&wide))
}

#[cfg(test)]
#[path = "replace_tests.rs"]
mod tests;
