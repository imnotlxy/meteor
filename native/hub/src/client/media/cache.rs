//! Plain copies of message videos and audio for the platform players, which
//! play files: downloaded, and decrypted if the room is encrypted, once per
//! file, then read from disk. Each signed-in device has its own folder of
//! copies in the store folder, so signing out removes them with it and a
//! download that outlives its session cannot leave a file for the next one.
//! The least recently used copies go once the cache outgrows its budget,
//! except those leased to a player: a lease is taken before a copy is looked
//! for and lasts until Dart releases it, the isolate that took it is
//! replaced by a hot restart, or its session ends.

use crate::client::rooms::lookup::known_room;
use crate::client::{
    media::download::{self, DownloadError},
    media::transfers::{Step, TransferError},
    session::lifecycle::{check_session, current_client, issuing_session, media_cache_dir},
};
use crate::dto::MediaFileLease;
use crate::error::{ErrorCode, HubError, HubResult};
use crate::ffi::{events, runtime};
use futures_util::future::{BoxFuture, FutureExt, Shared};
use matrix_sdk::{Client, ruma::events::room::MediaSource};
use once_cell::sync::Lazy;
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fmt::Write,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant, SystemTime},
};

/// Process-wide like the cache directory it guards: a file is shared by
/// content, and each lease records the session that took it.
static LEASES: Lazy<Mutex<Leases>> = Lazy::new(Mutex::default);

fn leases() -> std::sync::MutexGuard<'static, Leases> {
    LEASES
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

struct Lease {
    path: PathBuf,
    session: Option<u64>,
    /// The port generation of the isolate that took it, `None` outside
    /// commands.
    port: Option<u32>,
}

/// Copies handed out for playing, which eviction leaves alone until they
/// are released.
#[derive(Default)]
struct Leases {
    next_id: u64,
    held: HashMap<u64, Lease>,
    /// Leases of isolates before this one are void: a hot restart dropped
    /// their players along with everything that would release them.
    port_generation: u32,
}

impl Leases {
    /// Fails, taking none, once the session or isolate asking has been
    /// replaced, which voids its leases; checked under the lock that voiding
    /// takes, so no lease of theirs can slip in after it.
    fn take(&mut self, path: &Path, session: Option<u64>, port: Option<u32>) -> HubResult<u64> {
        check_session(session)?;
        if port.is_some_and(|port| port < self.port_generation) {
            return Err(HubError::new(
                ErrorCode::SessionEnded,
                "The isolate that asked has been replaced",
            ));
        }
        self.next_id += 1;
        self.held.insert(
            self.next_id,
            Lease {
                path: path.to_path_buf(),
                session,
                port,
            },
        );
        Ok(self.next_id)
    }

    fn release(&mut self, id: u64) {
        self.held.remove(&id);
    }

    fn is_leased(&self, path: &Path) -> bool {
        self.held.values().any(|lease| lease.path == path)
    }

    fn start_port_generation(&mut self, generation: u32) {
        self.port_generation = generation;
        self.held
            .retain(|_, lease| lease.port.is_none_or(|port| port >= generation));
    }

    fn end_sessions_before(&mut self, current: u64) {
        self.held
            .retain(|_, lease| lease.session.is_none_or(|session| session >= current));
    }
}

/// Releases a copy [`media_file`] handed out; releasing twice is harmless.
pub fn release_media_file(lease: u64) {
    leases().release(lease);
}

/// Called as an isolate registers its port with `generation`.
pub fn void_media_leases_of_earlier_isolates(generation: u32) {
    leases().start_port_generation(generation);
}

/// Called once `current` replaced the session.
pub(in crate::client) fn void_media_leases_of_ended_sessions(current: u64) {
    leases().end_sessions_before(current);
}

/// A copy handed out under a lease the caller releases.
#[derive(Debug, PartialEq, Eq)]
pub(in crate::client) struct CachedFile {
    pub path: PathBuf,
    pub lease: u64,
}

const MAX_CACHE_BYTES: u64 = 1024 * 1024 * 1024;
/// Progress reaches Dart this often at most, which is plenty for a ring.
const PROGRESS_INTERVAL: Duration = Duration::from_millis(100);
const PARTIAL_MARKER: &str = ".part";

type Pending = Shared<BoxFuture<'static, Result<PathBuf, HubError>>>;
type PendingKey = (Option<u64>, PathBuf, Option<u64>);

/// Downloads in flight by session, file and size limit, so a file asked for
/// twice is fetched once, never for a later session by an earlier one, and
/// never cut short for a request without a limit by one with it. Keyed by
/// session already, so it stays process-wide with the cache it fills.
static PENDING: Lazy<Mutex<HashMap<PendingKey, Pending>>> = Lazy::new(Mutex::default);

/// Returns a playable copy of the message's media, fetching it first unless
/// it is cached, leased until [`release_media_file`]. `file_name` and
/// `mime_type` give the copy its extension, which some players go by. A
/// download that turns out larger than `max_bytes`, whatever the sender
/// declared, stops with [`ErrorCode::TooLarge`].
pub async fn media_file(
    room_id: &str,
    media_source: String,
    file_name: Option<String>,
    mime_type: Option<String>,
    declared_size: Option<u64>,
    max_bytes: Option<u64>,
) -> HubResult<MediaFileLease> {
    let client = current_client().await?;
    known_room(&client, room_id)?;
    let source = serde_json::from_str::<MediaSource>(&media_source)
        .map_err(|error| HubError::invalid(format!("Invalid media source: {error}")))?;
    let file = cached_file(
        client,
        CacheRequest {
            source,
            declared_size: declared_size.filter(|size| *size > 0),
            root: media_cache_dir(),
            file_name: file_name.as_deref(),
            mime_type: mime_type.as_deref(),
            session: issuing_session(),
            port: runtime::issuing_port_generation(),
            budget: MAX_CACHE_BYTES,
            size_limit: max_bytes,
        },
        move |transferred, total| events::media_file_progress(&media_source, transferred, total),
    )
    .await?;
    Ok(MediaFileLease {
        path: file.path.to_string_lossy().into_owned(),
        lease: file.lease,
    })
}

pub(in crate::client) struct CacheRequest<'a> {
    pub source: MediaSource,
    pub declared_size: Option<u64>,
    /// Holds a folder per signed-in device.
    pub root: PathBuf,
    pub file_name: Option<&'a str>,
    pub mime_type: Option<&'a str>,
    /// The session the copy is for; once it ends, so does the download.
    pub session: Option<u64>,
    /// The port generation of the isolate asking, which the lease ends with.
    pub port: Option<u32>,
    /// Larger files are not cached at all, as no budget could hold them.
    pub budget: u64,
    /// Larger files are not fetched for this request, such as media that
    /// would download only because it scrolled into view.
    pub size_limit: Option<u64>,
}

impl CacheRequest<'_> {
    fn max_bytes(&self) -> u64 {
        self.size_limit
            .map_or(self.budget, |limit| limit.min(self.budget))
    }
}

pub(in crate::client) async fn cached_file(
    client: Arc<Client>,
    request: CacheRequest<'_>,
    on_progress: impl Fn(u64, Option<u64>) + Send + Sync + 'static,
) -> HubResult<CachedFile> {
    check_session(request.session)?;
    let folder = request.root.join(device_folder(&client)?);
    let name = cache_name(&request.source, request.file_name, request.mime_type)
        .ok_or_else(|| HubError::invalid("Invalid media address"))?;
    if request
        .declared_size
        .is_some_and(|size| size > request.max_bytes())
    {
        return Err(too_large());
    }
    let path = folder.join(name);
    // Taken before looking, so eviction either removed the copy already or
    // leaves it alone from now on.
    let lease = leases().take(&path, request.session, request.port)?;
    let fetched = fetch_unless_cached(client, request, path, on_progress).await;
    match fetched {
        Ok(path) => Ok(CachedFile { path, lease }),
        Err(error) => {
            release_media_file(lease);
            Err(error)
        }
    }
}

async fn fetch_unless_cached(
    client: Arc<Client>,
    request: CacheRequest<'_>,
    path: PathBuf,
    on_progress: impl Fn(u64, Option<u64>) + Send + Sync + 'static,
) -> HubResult<PathBuf> {
    if path.is_file() {
        touch(&path);
        return Ok(path);
    }
    let key = (request.session, path.clone(), request.size_limit);
    let pending = {
        let mut pending = PENDING
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        pending
            .entry(key.clone())
            .or_insert_with(|| {
                download(
                    client,
                    Download {
                        max_bytes: request.max_bytes(),
                        source: request.source,
                        declared_size: request.declared_size,
                        path,
                        session: request.session,
                        budget: request.budget,
                    },
                    Arc::new(on_progress),
                )
                .boxed()
                .shared()
            })
            .clone()
    };
    let result = pending.clone().await;
    let mut pending_files = PENDING
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    // A later request for the same file may already have started its own.
    if pending_files
        .get(&key)
        .is_some_and(|current| current.ptr_eq(&pending))
    {
        pending_files.remove(&key);
    }
    result
}

/// Named after the device rather than the account, as every sign-in gets a
/// new one: signing out and back in starts with an empty folder.
fn device_folder(client: &Client) -> HubResult<String> {
    let meta = client
        .session_meta()
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))?;
    let digest = Sha256::new()
        .chain_update(meta.user_id.as_bytes())
        .chain_update([0])
        .chain_update(meta.device_id.as_bytes())
        .finalize();
    Ok(hex(&digest[..16]))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().fold(String::new(), |mut text, byte| {
        let _ = write!(text, "{byte:02x}");
        text
    })
}

fn too_large() -> HubError {
    HubError::new(
        ErrorCode::TooLarge,
        "The file is larger than the media cache",
    )
}

struct Download {
    source: MediaSource,
    declared_size: Option<u64>,
    path: PathBuf,
    session: Option<u64>,
    budget: u64,
    max_bytes: u64,
}

async fn download(
    client: Arc<Client>,
    download: Download,
    on_progress: Arc<dyn Fn(u64, Option<u64>) + Send + Sync>,
) -> HubResult<PathBuf> {
    let Download {
        source,
        declared_size,
        path,
        session,
        budget,
        max_bytes,
    } = download;
    let folder = path
        .parent()
        .map(Path::to_path_buf)
        .ok_or_else(|| HubError::invalid("Invalid cache location"))?;
    create_private_folder(&folder)
        .map_err(|error| HubError::sdk("Could not prepare the media cache", &error))?;
    let partial = PartialFiles::new(&path);
    let mut stopped_by = None::<HubError>;
    let mut last_report = None::<Instant>;
    let fetched = download::fetch(&client, &source, declared_size, &partial.downloaded, {
        let stopped_by = &mut stopped_by;
        move |step| {
            let Step::Progress {
                transferred, total, ..
            } = step
            else {
                return Ok(());
            };
            if let Err(error) = check_session(session) {
                *stopped_by = Some(error);
                return Err(DownloadError::Stopped);
            }
            if transferred > max_bytes || total.is_some_and(|total| total > max_bytes) {
                *stopped_by = Some(too_large());
                return Err(DownloadError::Stopped);
            }
            if last_report.is_none_or(|at: Instant| at.elapsed() >= PROGRESS_INTERVAL) {
                last_report = Some(Instant::now());
                on_progress(transferred, total);
            }
            Ok(())
        }
    })
    .await;
    if let Some(error) = stopped_by {
        return Err(error);
    }
    fetched.map_err(hub_error)?;
    check_session(session)?;

    let plain = match &source {
        MediaSource::Plain(_) => partial.downloaded.clone(),
        MediaSource::Encrypted(file) => {
            let info = file.as_ref().clone().into();
            let (input, output) = (partial.downloaded.clone(), partial.decrypted.clone());
            let decrypted = tokio::task::spawn_blocking(move || {
                download::decrypt(&input, &output, info, |_| {
                    check_session(session).map_err(|_| DownloadError::Stopped)
                })
            })
            .await
            .map_err(|error| HubError::sdk("The download stopped unexpectedly", &error))?;
            check_session(session)?;
            decrypted.map_err(hub_error)?;
            partial.decrypted.clone()
        }
    };
    std::fs::rename(&plain, &path)
        .map_err(|error| HubError::sdk("Could not store the media", &error))?;
    drop(partial);
    // The session may have ended between the check and the rename.
    if let Err(error) = check_session(session) {
        let _ = std::fs::remove_file(&path);
        let _ = std::fs::remove_dir(&folder);
        return Err(error);
    }
    let _ = tokio::task::spawn_blocking(move || evict(&folder, budget, &LEASES)).await;
    Ok(path)
}

/// Only this user may list or read the copies, which are decrypted.
fn create_private_folder(folder: &Path) -> std::io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
        builder.mode(0o700);
        builder.create(folder)?;
        // Tightens a folder made before, as `mode` only applies to new ones.
        let root = folder.parent().unwrap_or(folder);
        for path in [root, folder] {
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))?;
        }
        Ok(())
    }
    #[cfg(not(unix))]
    builder.create(folder)
}

fn hub_error(error: DownloadError) -> HubError {
    match error {
        DownloadError::Stopped => HubError::new(ErrorCode::Unknown, "The download stopped"),
        DownloadError::Failed(TransferError { failure, message }) => {
            HubError::new(failure.into(), message)
        }
    }
}

/// The files of one download before it lands under its final name, removed
/// unless renamed away.
struct PartialFiles {
    downloaded: PathBuf,
    decrypted: PathBuf,
}

impl PartialFiles {
    fn new(path: &Path) -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let attempt = NEXT.fetch_add(1, Ordering::Relaxed);
        let with_suffix = |suffix: &str| {
            let mut name = path.file_name().unwrap_or_default().to_os_string();
            name.push(format!("{PARTIAL_MARKER}{attempt}{suffix}"));
            path.with_file_name(name)
        };
        Self {
            downloaded: with_suffix(""),
            decrypted: with_suffix(".plain"),
        }
    }
}

impl Drop for PartialFiles {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.downloaded);
        let _ = std::fs::remove_file(&self.decrypted);
    }
}

/// Leftovers of downloads that were running when the app last quit.
pub(in crate::client) fn remove_partial_files() {
    let Ok(folders) = std::fs::read_dir(media_cache_dir()) else {
        return;
    };
    for folder in folders.flatten() {
        let Ok(entries) = std::fs::read_dir(folder.path()) else {
            continue;
        };
        for entry in entries.flatten() {
            if entry.file_name().to_string_lossy().contains(PARTIAL_MARKER) {
                let _ = std::fs::remove_file(entry.path());
            }
        }
    }
}

/// Named after a digest of the whole source, which never changes for its
/// content: the address alone would give an encrypted file and a plain one,
/// or two encryptions of it, the same copy. The extension is the one of the
/// file it was sent as.
fn cache_name(
    source: &MediaSource,
    file_name: Option<&str>,
    mime_type: Option<&str>,
) -> Option<String> {
    let uri = match source {
        MediaSource::Plain(uri) => uri,
        MediaSource::Encrypted(file) => &file.url,
    };
    uri.parts().ok()?;
    let canonical = serde_json::to_vec(source).ok()?;
    let mut name = hex(&Sha256::digest(canonical)[..20]);
    if let Some(extension) = file_name
        .and_then(|name| Path::new(name).extension())
        .and_then(|extension| extension.to_str())
        .filter(|extension| {
            extension.len() <= 8 && extension.chars().all(|c| c.is_ascii_alphanumeric())
        })
        .map(str::to_ascii_lowercase)
        .or_else(|| mime_type.and_then(extension_for_mime).map(str::to_owned))
    {
        name.push('.');
        name.push_str(&extension);
    }
    Some(name)
}

fn extension_for_mime(mime_type: &str) -> Option<&'static str> {
    let essence = mime_type.split(';').next()?.trim().to_ascii_lowercase();
    Some(match essence.as_str() {
        "video/mp4" => "mp4",
        "video/webm" | "audio/webm" => "webm",
        "video/quicktime" => "mov",
        "video/x-matroska" => "mkv",
        "video/ogg" => "ogv",
        "audio/ogg" => "ogg",
        "audio/opus" => "opus",
        "audio/mpeg" => "mp3",
        "audio/mp4" | "audio/x-m4a" => "m4a",
        "audio/aac" => "aac",
        "audio/wav" | "audio/x-wav" => "wav",
        "audio/flac" => "flac",
        _ => return None,
    })
}

/// Marks a file as just handed out, so eviction keeps it longest.
fn touch(path: &Path) {
    if let Ok(file) = std::fs::File::options().append(true).open(path) {
        let _ = file.set_modified(SystemTime::now());
    }
}

/// Removes the least recently used files until the cache fits `budget`,
/// never one under a lease, which includes the one just fetched.
fn evict(folder: &Path, budget: u64, leases: &Mutex<Leases>) {
    let Ok(entries) = std::fs::read_dir(folder) else {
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
        if total <= budget {
            break;
        }
        // Holding the lock while removing keeps a lease from being taken
        // between the check and the removal.
        let leases = leases
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if leases.is_leased(&path) {
            continue;
        }
        if std::fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(size);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::events::room::EncryptedFile;
    use serde_json::json;

    const KEY_ONE: &str = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE";
    const KEY_TWO: &str = "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI";
    const IV_ONE: &str = "AQEBAQEBAQEBAQEBAQEBAQ";
    const IV_TWO: &str = "AgICAgICAgICAgICAgICAg";

    fn encrypted_source(url: &str, key: &str, iv: &str) -> MediaSource {
        let file = json!({
            "url": url,
            "key": {
                "kty": "oct",
                "key_ops": ["encrypt", "decrypt"],
                "alg": "A256CTR",
                "k": key,
                "ext": true,
            },
            "iv": iv,
            "hashes": { "sha256": "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU" },
            "v": "v2",
        });
        match serde_json::from_value::<EncryptedFile>(file) {
            Ok(file) => MediaSource::Encrypted(Box::new(file)),
            Err(error) => panic!("building the encrypted source failed: {error}"),
        }
    }

    fn name_of(source: &MediaSource) -> String {
        match cache_name(source, None, None) {
            Some(name) => name,
            None => panic!("no cache name for {source:?}"),
        }
    }

    #[test]
    fn the_name_keeps_the_sent_extension() {
        let source = MediaSource::Plain("mxc://example.org:8448/AbC-d_e".into());
        let base = name_of(&source);
        assert_eq!(
            cache_name(&source, Some("Clip.MP4"), Some("video/webm")),
            Some(format!("{base}.mp4"))
        );
        assert_eq!(
            cache_name(
                &source,
                Some("no extension"),
                Some("audio/ogg; codecs=opus")
            ),
            Some(format!("{base}.ogg"))
        );
        assert_eq!(cache_name(&source, Some("weird.$$$"), None), Some(base));
        let invalid = MediaSource::Plain("https://example.org/file".into());
        assert_eq!(cache_name(&invalid, None, None), None);
    }

    #[test]
    fn every_distinct_source_gets_its_own_name() {
        let names = [
            name_of(&MediaSource::Plain("mxc://a.b/c_d".into())),
            name_of(&MediaSource::Plain("mxc://a.b.c/d".into())),
            name_of(&MediaSource::Plain("mxc://a.b/c-d".into())),
            name_of(&encrypted_source("mxc://a.b/c_d", KEY_ONE, IV_ONE)),
            name_of(&encrypted_source("mxc://a.b/c_d", KEY_TWO, IV_ONE)),
            name_of(&encrypted_source("mxc://a.b/c_d", KEY_ONE, IV_TWO)),
        ];
        for (index, name) in names.iter().enumerate() {
            assert!(
                !names[index + 1..].contains(name),
                "{name} is shared by two sources"
            );
        }
        let reparsed =
            match serde_json::to_string(&encrypted_source("mxc://a.b/c_d", KEY_ONE, IV_ONE))
                .ok()
                .and_then(|json| serde_json::from_str::<MediaSource>(&json).ok())
            {
                Some(source) => source,
                None => panic!("the source did not round-trip"),
            };
        assert_eq!(
            name_of(&reparsed),
            name_of(&encrypted_source("mxc://a.b/c_d", KEY_ONE, IV_ONE))
        );
    }

    fn scratch_folder(name: &str) -> PathBuf {
        let folder =
            std::env::temp_dir().join(format!("meteor-media-cache-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        if let Err(error) = std::fs::create_dir_all(&folder) {
            panic!("creating {folder:?} failed: {error:?}");
        }
        folder
    }

    fn write_used_at(path: &Path, size: usize, used: SystemTime) {
        if let Err(error) = std::fs::write(path, vec![0u8; size]) {
            panic!("writing {path:?} failed: {error:?}");
        }
        if let Ok(file) = std::fs::File::options().append(true).open(path) {
            let _ = file.set_modified(used);
        }
    }

    #[test]
    fn eviction_removes_the_least_recently_used_first() {
        let folder = scratch_folder("evict");
        let now = SystemTime::now();
        for (index, name) in ["old", "middle", "new"].into_iter().enumerate() {
            let used = now - Duration::from_secs(100 - index as u64 * 10);
            write_used_at(&folder.join(name), 10, used);
        }
        if let Err(error) = std::fs::write(folder.join(format!("x{PARTIAL_MARKER}0")), [0u8; 50]) {
            panic!("writing the partial file failed: {error:?}");
        }
        let leases = Mutex::new(Leases::default());
        lease(&leases, &folder.join("old"), None);
        evict(&folder, 20, &leases);
        let exists = |name: &str| folder.join(name).exists();
        assert!(exists("old"), "the leased file is kept");
        assert!(!exists("middle"));
        assert!(exists("new"));
        assert!(
            exists(&format!("x{PARTIAL_MARKER}0")),
            "partial files are not counted"
        );
        let _ = std::fs::remove_dir_all(&folder);
    }

    fn lease(leases: &Mutex<Leases>, path: &Path, port: Option<u32>) -> u64 {
        match leases
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take(path, None, port)
        {
            Ok(id) => id,
            Err(error) => panic!("leasing {path:?} failed: {error:?}"),
        }
    }

    fn with_leases(leases: &Mutex<Leases>, change: impl FnOnce(&mut Leases)) {
        change(
            &mut leases
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()),
        );
    }

    #[test]
    fn a_leased_copy_outlasts_eviction_until_it_is_released() {
        let folder = scratch_folder("evict-leased");
        let now = SystemTime::now();
        write_used_at(&folder.join("playing"), 10, now - Duration::from_secs(3600));
        write_used_at(&folder.join("fetched"), 10, now);
        let leases = Mutex::new(Leases::default());
        let playing = lease(&leases, &folder.join("playing"), None);
        lease(&leases, &folder.join("fetched"), None);

        evict(&folder, 10, &leases);
        assert!(
            folder.join("playing").exists(),
            "a player may not have opened it yet"
        );

        with_leases(&leases, |leases| leases.release(playing));
        evict(&folder, 10, &leases);
        assert!(!folder.join("playing").exists());
        assert!(folder.join("fetched").exists());
        let _ = std::fs::remove_dir_all(&folder);
    }

    #[test]
    fn a_new_isolate_voids_the_leases_of_the_one_before() {
        let folder = scratch_folder("evict-isolate");
        let now = SystemTime::now();
        write_used_at(&folder.join("before"), 10, now - Duration::from_secs(60));
        write_used_at(&folder.join("now"), 10, now);
        let leases = Mutex::new(Leases::default());
        with_leases(&leases, |leases| leases.start_port_generation(1));
        lease(&leases, &folder.join("before"), Some(1));

        with_leases(&leases, |leases| leases.start_port_generation(2));
        lease(&leases, &folder.join("now"), Some(2));
        evict(&folder, 10, &leases);
        assert!(
            !folder.join("before").exists(),
            "nothing is left to release the old isolate's lease"
        );
        assert!(folder.join("now").exists());

        let late = leases
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take(&folder.join("now"), None, Some(1));
        assert!(
            late.is_err(),
            "a command of the old isolate finishing late takes no lease"
        );
        let _ = std::fs::remove_dir_all(&folder);
    }

    #[test]
    fn an_ended_session_voids_its_leases() {
        let folder = scratch_folder("evict-session");
        write_used_at(&folder.join("ended"), 10, SystemTime::now());
        let leases = Mutex::new(Leases::default());
        with_leases(&leases, |leases| {
            leases.held.insert(
                1,
                Lease {
                    path: folder.join("ended"),
                    session: Some(7),
                    port: None,
                },
            );
            leases.end_sessions_before(8);
        });
        evict(&folder, 0, &leases);
        assert!(!folder.join("ended").exists());
        let _ = std::fs::remove_dir_all(&folder);
    }

    #[cfg(unix)]
    #[test]
    fn the_cache_is_private_to_the_user() {
        use std::os::unix::fs::PermissionsExt;
        let root = scratch_folder("private");
        let folder = root.join("device");
        if let Err(error) = std::fs::create_dir(&folder) {
            panic!("creating {folder:?} failed: {error:?}");
        }
        for path in [&root, &folder] {
            let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755));
        }
        if let Err(error) = create_private_folder(&folder) {
            panic!("preparing the cache failed: {error:?}");
        }
        let mode = |path: &Path| {
            std::fs::metadata(path)
                .map(|metadata| metadata.permissions().mode() & 0o777)
                .unwrap_or_default()
        };
        assert_eq!(mode(&root), 0o700);
        assert_eq!(mode(&folder), 0o700);

        let file = folder.join("copy");
        if let Err(error) = download::create_private_file(&file) {
            panic!("creating the copy failed: {error:?}");
        }
        assert_eq!(mode(&file), 0o600);
        let target = root.join("elsewhere");
        let link = folder.join("planted");
        if let Err(error) = std::os::unix::fs::symlink(&target, &link) {
            panic!("planting the link failed: {error:?}");
        }
        assert!(download::create_private_file(&link).is_err());
        assert!(!target.exists(), "the write followed a planted link");
        let _ = std::fs::remove_dir_all(&root);
    }
}
