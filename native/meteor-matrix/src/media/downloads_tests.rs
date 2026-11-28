//! Saving a file against a media repository that behaves, and one that
//! doesn't: resuming, cancelling and what either leaves on disk.

use super::super::replace::{
    NOTING_A_STAGED_FILE, OPENING_THE_DESTINATION, RENAMING_ACROSS_VOLUMES,
    REPLACED_THE_DESTINATION, ReplacementFolderStandIn, STAGING_BESIDE, SYNCING_THE_FOLDER,
    SaveChunkPause, WRITING_A_SAVED_CHUNK, WROTE_A_SAVED_CHUNK, WROTE_THE_SAVED_FILE,
};
use super::{
    super::{
        fetch::{OPENED_THE_DOWNLOAD, OPENING_THE_DOWNLOAD},
        test_server::{BodyEnd, Content, HeldBody, Rig, file_sha256, write_pattern_file},
    },
    *,
};
use crate::crypto::pause;
use matrix_sdk_crypto::AttachmentEncryptor;
use meteor_dto::ErrorCode;
use meteor_dto::{TransferData, TransferFailure};
use ruma::{OwnedMxcUri, events::room::EncryptedFile, owned_room_id};
use serde_json::json;
use std::io::Read;

const SIZE: usize = 300_000;

fn body() -> Vec<u8> {
    (0..SIZE).map(|index| (index % 251) as u8).collect()
}

fn plain(id: &str) -> MediaSource {
    MediaSource::Plain(OwnedMxcUri::from(format!("mxc://localhost/{id}")))
}

fn encrypted(id: &str, bytes: &[u8]) -> (MediaSource, Vec<u8>) {
    let mut reader = bytes;
    let mut encryptor = AttachmentEncryptor::new(&mut reader);
    let mut ciphertext = Vec::new();
    if let Err(error) = encryptor.read_to_end(&mut ciphertext) {
        panic!("{error}");
    }
    let keys = encryptor.finish();
    let uri = OwnedMxcUri::from(format!("mxc://localhost/{id}"));
    let file = EncryptedFile::new(uri, keys.encryption_info, keys.hashes);
    (MediaSource::Encrypted(Box::new(file)), ciphertext)
}

fn save(rig: &Rig, source: MediaSource, name: &str) -> String {
    rig.media.start_file_download(SaveRequest {
        room_id: owned_room_id!("!room:localhost"),
        media_source: serde_json::to_string(&source).unwrap_or_default(),
        source,
        destination: rig.path(name),
        file_name: name.to_owned(),
        declared_size: None,
    })
}

async fn until_ended(rig: &Rig, id: &str) -> TransferData {
    rig.until(id, |data| {
        data.phase.is_final() || data.phase == TransferPhase::Failed
    })
    .await
}

fn read(path: &Path) -> Vec<u8> {
    match std::fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) => panic!("{path:?}: {error}"),
    }
}

/// What downloads keep between attempts, as file names.
fn temporary_files(rig: &Rig) -> Vec<String> {
    let entries = std::fs::read_dir(rig.path("media/transfers"));
    let names = entries.into_iter().flatten().flatten();
    names
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_download_goes_through_the_authenticated_endpoint_and_saves_the_file() {
    let rig = Rig::start("save").await;
    rig.server.serve("file", Content::bytes(body()));

    let id = save(&rig, plain("file"), "saved.bin");
    let ended = until_ended(&rig, &id).await;

    assert_eq!(ended.phase, TransferPhase::Completed);
    assert_eq!(ended.transferred_bytes, SIZE as u64);
    assert_eq!(read(&rig.path("saved.bin")), body());
    let lines = rig.server.lines();
    assert!(
        lines
            .iter()
            .any(|line| line.contains("/_matrix/client/v1/media/download/localhost/file")),
        "{lines:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_without_authenticated_media_gets_the_old_endpoint() {
    let rig = Rig::start("save-legacy").await;
    rig.server.speak_only_legacy_media();
    rig.server.serve("file", Content::bytes(body()));

    let id = save(&rig, plain("file"), "saved.bin");
    until_ended(&rig, &id).await;

    assert_eq!(read(&rig.path("saved.bin")), body());
    let lines = rig.server.lines();
    assert!(
        lines
            .iter()
            .any(|line| line.contains("/_matrix/media/v3/download/localhost/file")),
        "{lines:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn without_a_length_the_size_the_message_declares_is_the_total() {
    let rig = Rig::start("save-unsized").await;
    rig.server.send_no_length();
    rig.server.serve("file", Content::bytes(body()));
    let held = Arc::new(HeldBody::default());
    rig.server
        .end_next_body("file", BodyEnd::HoldAt(1000, held.clone()));

    let source = plain("file");
    let id = rig.media.start_file_download(SaveRequest {
        room_id: owned_room_id!("!room:localhost"),
        media_source: String::new(),
        source,
        destination: rig.path("saved.bin"),
        file_name: "saved.bin".to_owned(),
        declared_size: Some(SIZE as u64),
    });
    let running = rig.until(&id, |data| data.transferred_bytes > 0).await;

    assert_eq!(running.total_bytes, Some(SIZE as u64));
    assert!(rig.media.cancel_download(&id));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_download_is_decrypted_before_it_is_saved() {
    let rig = Rig::start("save-encrypted").await;
    let (source, ciphertext) = encrypted("file", &body());
    assert_ne!(ciphertext, body());
    rig.server.serve("file", Content::bytes(ciphertext));

    let id = save(&rig, source, "saved.bin");
    let ended = until_ended(&rig, &id).await;

    assert_eq!(ended.phase, TransferPhase::Completed, "{ended:?}");
    assert_eq!(read(&rig.path("saved.bin")), body());
    assert!(temporary_files(&rig).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_tampered_download_fails_and_what_it_got_is_not_resumed() {
    let rig = Rig::start("save-tampered").await;
    let (source, mut ciphertext) = encrypted("file", &body());
    ciphertext[SIZE / 2] ^= 1;
    rig.server.serve("file", Content::bytes(ciphertext.clone()));

    let id = save(&rig, source, "saved.bin");
    let ended = until_ended(&rig, &id).await;

    assert_eq!(ended.failure, Some(TransferFailure::Decryption));
    assert!(ended.can_retry);
    assert!(!rig.path("saved.bin").exists());

    ciphertext[SIZE / 2] ^= 1;
    rig.server.serve("file", Content::bytes(ciphertext));
    if let Err(error) = rig.media.retry_download(&id) {
        panic!("{error:?}");
    }
    let ended = rig.until_phase(&id, TransferPhase::Completed).await;

    assert_eq!(ended.failure, None);
    assert_eq!(
        rig.server.ranges(),
        [None, None],
        "nothing bad is built upon"
    );
    assert_eq!(read(&rig.path("saved.bin")), body());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_broken_connection_fails_and_a_retry_fetches_only_the_rest() {
    let rig = Rig::start("save-resume").await;
    rig.server.serve("file", Content::bytes(body()));
    let got = 100_000;
    rig.server.end_next_body("file", BodyEnd::CutAt(got));

    let id = save(&rig, plain("file"), "saved.bin");
    let ended = until_ended(&rig, &id).await;
    assert_eq!(ended.failure, Some(TransferFailure::Network), "{ended:?}");
    assert!(!rig.path("saved.bin").exists());

    if let Err(error) = rig.media.retry_download(&id) {
        panic!("{error:?}");
    }
    let ended = rig.until_phase(&id, TransferPhase::Completed).await;

    assert_eq!(ended.transferred_bytes, SIZE as u64);
    assert_eq!(read(&rig.path("saved.bin")), body());
    assert_eq!(rig.server.ranges(), [None, Some(format!("bytes={got}-"))]);
    assert_eq!(rig.server.bytes_served(), SIZE as u64, "no byte came twice");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_download_resumes_and_still_passes_its_hash() {
    let rig = Rig::start("save-resume-encrypted").await;
    let (source, ciphertext) = encrypted("file", &body());
    rig.server.serve("file", Content::bytes(ciphertext));
    rig.server.end_next_body("file", BodyEnd::CutAt(70_000));

    let id = save(&rig, source, "saved.bin");
    until_ended(&rig, &id).await;
    if let Err(error) = rig.media.retry_download(&id) {
        panic!("{error:?}");
    }
    rig.until_phase(&id, TransferPhase::Completed).await;

    assert_eq!(read(&rig.path("saved.bin")), body());
    assert_eq!(rig.server.bytes_served(), SIZE as u64);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_that_ignores_ranges_replaces_what_was_there() {
    let rig = Rig::start("save-no-ranges").await;
    rig.server.ignore_ranges();
    rig.server.serve("file", Content::bytes(body()));
    rig.server.end_next_body("file", BodyEnd::CutAt(100_000));

    let id = save(&rig, plain("file"), "saved.bin");
    until_ended(&rig, &id).await;
    if let Err(error) = rig.media.retry_download(&id) {
        panic!("{error:?}");
    }
    rig.until_phase(&id, TransferPhase::Completed).await;

    assert_eq!(read(&rig.path("saved.bin")), body());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_range_the_server_refuses_starts_over() {
    let rig = Rig::start("save-refused-range").await;
    rig.server.serve("file", Content::bytes(body()));
    rig.server.end_next_body("file", BodyEnd::CutAt(100_000));

    let id = save(&rig, plain("file"), "saved.bin");
    until_ended(&rig, &id).await;
    rig.server.reject_ranges();
    if let Err(error) = rig.media.retry_download(&id) {
        panic!("{error:?}");
    }
    rig.until_phase(&id, TransferPhase::Completed).await;

    assert_eq!(read(&rig.path("saved.bin")), body());
    assert_eq!(rig.server.ranges().last(), Some(&None));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn cancelling_stops_the_download_and_removes_what_it_got() {
    let rig = Rig::start("save-cancel").await;
    rig.server.serve("file", Content::bytes(body()));
    let held = Arc::new(HeldBody::default());
    rig.server
        .end_next_body("file", BodyEnd::HoldAt(100_000, held.clone()));

    let id = save(&rig, plain("file"), "saved.bin");
    rig.until(&id, |data| data.transferred_bytes > 0).await;

    assert!(rig.media.cancel_download(&id));

    held.until_hung_up().await;
    let ended = rig.until_phase(&id, TransferPhase::Cancelled).await;
    assert!(ended.can_retry);
    assert!(!rig.path("saved.bin").exists());
    assert!(
        temporary_files(&rig).is_empty(),
        "{:?}",
        temporary_files(&rig)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_cancelled_download_can_be_retried_from_the_start() {
    let rig = Rig::start("save-cancel-retry").await;
    rig.server.serve("file", Content::bytes(body()));
    let held = Arc::new(HeldBody::default());
    rig.server
        .end_next_body("file", BodyEnd::HoldAt(100_000, held.clone()));
    let id = save(&rig, plain("file"), "saved.bin");
    rig.until(&id, |data| data.transferred_bytes > 0).await;
    assert!(rig.media.cancel_download(&id));
    held.until_hung_up().await;

    if let Err(error) = rig.media.retry_download(&id) {
        panic!("{error:?}");
    }
    rig.until_phase(&id, TransferPhase::Completed).await;

    assert_eq!(read(&rig.path("saved.bin")), body());
    assert_eq!(rig.server.ranges(), [None, None]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_attempt_cancelled_before_opening_its_file_leaves_the_retry_alone() {
    let rig = Rig::start("save-cancel-unopened").await;
    rig.server.serve("file", Content::bytes(body()));
    let opening = pause::arm(OPENING_THE_DOWNLOAD);
    let id = save(&rig, plain("file"), "saved.bin");
    opening.until_arrived().await;
    assert!(rig.media.cancel_download(&id));

    let held = Arc::new(HeldBody::default());
    rig.server
        .end_next_body("file", BodyEnd::Pause(100_000, held.clone()));
    if let Err(error) = rig.media.retry_download(&id) {
        panic!("{error:?}");
    }
    rig.until(&id, |data| data.transferred_bytes > 0).await;

    let opened = pause::arm(OPENED_THE_DOWNLOAD);
    opening.release();
    opened.until_arrived().await;
    opened.release();
    held.release();
    rig.until_phase(&id, TransferPhase::Completed).await;

    assert_eq!(read(&rig.path("saved.bin")), body());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_attempt_leaves_only_what_the_retry_resumes() {
    let rig = Rig::start("save-failed-leftovers").await;
    rig.server.serve("file", Content::bytes(body()));
    rig.server.end_next_body("file", BodyEnd::CutAt(100_000));
    let id = save(&rig, plain("file"), "saved.bin");
    until_ended(&rig, &id).await;

    let left = temporary_files(&rig);
    assert_eq!(left.len(), 1, "{left:?}");
    assert!(left[0].ends_with(".partial"), "{left:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_retry_right_after_cancelling_a_save_keeps_its_file() {
    let rig = Rig::start("save-race").await;
    let path = rig.path("big");
    write_pattern_file(&path, 8 * 1024 * 1024);
    rig.server.serve("file", Content::File(path.clone()));
    SaveChunkPause::set(5);

    let id = save(&rig, plain("file"), "saved.bin");
    rig.until_phase(&id, TransferPhase::Saving).await;
    assert!(rig.media.cancel_download(&id));
    SaveChunkPause::set(0);
    if let Err(error) = rig.media.retry_download(&id) {
        panic!("{error:?}");
    }
    rig.until_phase(&id, TransferPhase::Completed).await;

    assert_eq!(file_sha256(&rig.path("saved.bin")), file_sha256(&path));
}

/// Waits until no save to `name` holds on to it, as one that was stopped
/// winds down on its own.
async fn until_saves_end(rig: &Rig, name: &str) {
    drop(
        destination_lock(&followed_link(rig.path(name)))
            .lock()
            .await,
    );
}

fn write(path: &Path, bytes: &[u8]) {
    let folder = path.parent().unwrap_or(Path::new("."));
    if let Err(error) = std::fs::create_dir_all(folder).and_then(|()| std::fs::write(path, bytes)) {
        panic!("{path:?}: {error}");
    }
}

#[cfg(unix)]
fn link(path: &Path, to: &str) {
    if let Err(error) = std::os::unix::fs::symlink(to, path) {
        panic!("{path:?}: {error}");
    }
}

#[cfg(unix)]
fn is_link(path: &Path) -> bool {
    path.symlink_metadata()
        .is_ok_and(|metadata| metadata.file_type().is_symlink())
}

/// Takes away what may be done in a folder until dropped, so that the
/// test's scratch directory can be removed.
#[cfg(unix)]
struct FolderMode(PathBuf);

#[cfg(unix)]
impl FolderMode {
    fn set(folder: &Path, mode: u32) -> Self {
        use std::os::unix::fs::PermissionsExt;
        if let Err(error) = std::fs::set_permissions(folder, std::fs::Permissions::from_mode(mode))
        {
            panic!("{folder:?}: {error}");
        }
        Self(folder.to_owned())
    }
}

#[cfg(unix)]
impl Drop for FolderMode {
    fn drop(&mut self) {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&self.0, std::fs::Permissions::from_mode(0o755));
    }
}

/// What is in the folder the file is saved to, as file names.
fn saved_folder(rig: &Rig, name: &str) -> Vec<String> {
    let folder = match rig.path(name).parent() {
        Some(folder) => folder.to_owned(),
        None => panic!("{name} has no folder"),
    };
    let entries = std::fs::read_dir(folder).into_iter().flatten().flatten();
    let mut names: Vec<_> = entries
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn cancelling_a_save_over_a_file_keeps_the_file() {
    let rig = Rig::start("save-over-cancel").await;
    rig.server.serve("file", Content::bytes(body()));
    std::fs::create_dir_all(rig.path("chosen")).ok();
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    let wrote = pause::arm(WROTE_A_SAVED_CHUNK);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    wrote.until_arrived().await;
    assert!(rig.media.cancel_download(&id));
    wrote.release();
    rig.until_phase(&id, TransferPhase::Cancelled).await;
    until_saves_end(&rig, "chosen/saved.bin").await;

    assert_eq!(read(&rig.path("chosen/saved.bin")), b"what the user had");
    assert_eq!(saved_folder(&rig, "chosen/saved.bin"), ["saved.bin"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_save_over_a_file_keeps_the_file() {
    let rig = Rig::start("save-over-fail").await;
    rig.server.serve("file", Content::bytes(body()));
    std::fs::create_dir_all(rig.path("chosen")).ok();
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    pause::fail_next(WRITING_A_SAVED_CHUNK);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    let ended = until_ended(&rig, &id).await;
    until_saves_end(&rig, "chosen/saved.bin").await;

    assert_eq!(ended.phase, TransferPhase::Failed, "{ended:?}");
    assert_eq!(read(&rig.path("chosen/saved.bin")), b"what the user had");
    assert_eq!(saved_folder(&rig, "chosen/saved.bin"), ["saved.bin"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_save_over_a_file_replaces_it() {
    let rig = Rig::start("save-over").await;
    rig.server.serve("file", Content::bytes(body()));
    std::fs::create_dir_all(rig.path("chosen")).ok();
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    #[cfg(unix)]
    let mode = || {
        use std::os::unix::fs::PermissionsExt;
        std::fs::metadata(rig.path("chosen/saved.bin"))
            .map(|metadata| metadata.permissions().mode())
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let shared = std::fs::Permissions::from_mode(0o640);
        if let Err(error) = std::fs::set_permissions(rig.path("chosen/saved.bin"), shared) {
            panic!("{error}");
        }
    }

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    rig.until_phase(&id, TransferPhase::Completed).await;
    until_saves_end(&rig, "chosen/saved.bin").await;

    assert_eq!(read(&rig.path("chosen/saved.bin")), body());
    assert_eq!(saved_folder(&rig, "chosen/saved.bin"), ["saved.bin"]);
    #[cfg(unix)]
    assert_eq!(mode().ok().map(|mode| mode & 0o777), Some(0o640));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_save_cancelled_once_it_replaced_a_file_keeps_the_new_one() {
    let rig = Rig::start("save-over-cancel-late").await;
    rig.server.serve("file", Content::bytes(body()));
    std::fs::create_dir_all(rig.path("chosen")).ok();
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    let replaced = pause::arm(REPLACED_THE_DESTINATION);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    replaced.until_arrived().await;
    assert!(rig.media.cancel_download(&id));
    replaced.release();
    rig.until_phase(&id, TransferPhase::Cancelled).await;
    until_saves_end(&rig, "chosen/saved.bin").await;

    assert_eq!(read(&rig.path("chosen/saved.bin")), body());
}

#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_folder_that_takes_no_new_files_has_the_file_written_in_place() {
    use std::os::unix::fs::PermissionsExt;
    let rig = Rig::start("save-over-in-place").await;
    rig.server.serve("file", Content::bytes(body()));
    let folder = rig.path("chosen");
    std::fs::create_dir_all(&folder).ok();
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    let set_mode = |mode| std::fs::set_permissions(&folder, std::fs::Permissions::from_mode(mode));
    if let Err(error) = set_mode(0o555) {
        panic!("{error}");
    }

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    let ended = until_ended(&rig, &id).await;
    until_saves_end(&rig, "chosen/saved.bin").await;
    let _ = set_mode(0o755);

    assert_eq!(ended.phase, TransferPhase::Completed, "{ended:?}");
    assert_eq!(read(&rig.path("chosen/saved.bin")), body());
    assert_eq!(saved_folder(&rig, "chosen/saved.bin"), ["saved.bin"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_save_cancelled_while_its_file_is_synced_keeps_the_file() {
    let rig = Rig::start("save-over-cancel-sync").await;
    rig.server.serve("file", Content::bytes(body()));
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    let synced = pause::arm(WROTE_THE_SAVED_FILE);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    synced.until_arrived().await;
    assert!(rig.media.cancel_download(&id));
    synced.release();
    rig.until_phase(&id, TransferPhase::Cancelled).await;
    until_saves_end(&rig, "chosen/saved.bin").await;

    assert_eq!(read(&rig.path("chosen/saved.bin")), b"what the user had");
    assert_eq!(saved_folder(&rig, "chosen/saved.bin"), ["saved.bin"]);
}

#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_write_in_place_that_cannot_open_the_file_keeps_it() {
    let rig = Rig::start("save-in-place-unopened").await;
    rig.server.serve("file", Content::bytes(body()));
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    let folder = FolderMode::set(&rig.path("chosen"), 0o555);
    pause::fail_next(OPENING_THE_DESTINATION);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    let ended = until_ended(&rig, &id).await;
    until_saves_end(&rig, "chosen/saved.bin").await;
    drop(folder);

    assert_eq!(ended.phase, TransferPhase::Failed, "{ended:?}");
    assert_eq!(read(&rig.path("chosen/saved.bin")), b"what the user had");
    assert_eq!(saved_folder(&rig, "chosen/saved.bin"), ["saved.bin"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_write_in_place_across_volumes_that_cannot_open_the_file_keeps_it() {
    let rig = Rig::start("save-across-volumes-unopened").await;
    rig.server.serve("file", Content::bytes(body()));
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    pause::fail_next(STAGING_BESIDE);
    pause::fail_next(RENAMING_ACROSS_VOLUMES);
    pause::fail_next(OPENING_THE_DESTINATION);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    let ended = until_ended(&rig, &id).await;
    until_saves_end(&rig, "chosen/saved.bin").await;

    assert_eq!(ended.phase, TransferPhase::Failed, "{ended:?}");
    assert_eq!(read(&rig.path("chosen/saved.bin")), b"what the user had");
    assert_eq!(saved_folder(&rig, "chosen/saved.bin"), ["saved.bin"]);
}

#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped")]
async fn saving_a_new_file_into_a_folder_that_takes_none_fails_and_leaves_nothing() {
    let rig = Rig::start("save-new-in-place").await;
    rig.server.serve("file", Content::bytes(body()));
    std::fs::create_dir_all(rig.path("chosen")).ok();
    let folder = FolderMode::set(&rig.path("chosen"), 0o555);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    let ended = until_ended(&rig, &id).await;
    until_saves_end(&rig, "chosen/saved.bin").await;
    drop(folder);

    assert_eq!(
        ended.failure,
        Some(TransferFailure::SaveDenied),
        "{ended:?}"
    );
    assert!(saved_folder(&rig, "chosen/saved.bin").is_empty());
}

#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_save_over_a_read_only_file_is_denied() {
    use std::os::unix::fs::PermissionsExt;
    let rig = Rig::start("save-over-read-only").await;
    rig.server.serve("file", Content::bytes(body()));
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    let read_only = std::fs::Permissions::from_mode(0o444);
    if let Err(error) = std::fs::set_permissions(rig.path("chosen/saved.bin"), read_only) {
        panic!("{error}");
    }

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    let ended = until_ended(&rig, &id).await;
    until_saves_end(&rig, "chosen/saved.bin").await;

    assert_eq!(
        ended.failure,
        Some(TransferFailure::SaveDenied),
        "{ended:?}"
    );
    assert_eq!(read(&rig.path("chosen/saved.bin")), b"what the user had");
    assert_eq!(saved_folder(&rig, "chosen/saved.bin"), ["saved.bin"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_save_that_cannot_note_its_file_fails_and_keeps_the_file() {
    let rig = Rig::start("save-unnoted").await;
    rig.server.serve("file", Content::bytes(body()));
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    pause::fail_next(NOTING_A_STAGED_FILE);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    let ended = until_ended(&rig, &id).await;
    until_saves_end(&rig, "chosen/saved.bin").await;

    assert_eq!(ended.phase, TransferPhase::Failed, "{ended:?}");
    assert_eq!(read(&rig.path("chosen/saved.bin")), b"what the user had");
    assert_eq!(saved_folder(&rig, "chosen/saved.bin"), ["saved.bin"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn where_the_folder_takes_no_new_file_the_replacement_folder_holds_it() {
    let rig = Rig::start("save-replacement-folder").await;
    rig.server.serve("file", Content::bytes(body()));
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    ReplacementFolderStandIn::set(rig.path("replacing"));
    pause::fail_next(STAGING_BESIDE);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    let ended = until_ended(&rig, &id).await;
    until_saves_end(&rig, "chosen/saved.bin").await;

    assert_eq!(ended.phase, TransferPhase::Completed, "{ended:?}");
    assert_eq!(read(&rig.path("chosen/saved.bin")), body());
    assert_eq!(saved_folder(&rig, "chosen/saved.bin"), ["saved.bin"]);
    let handed_out = ReplacementFolderStandIn::handed_out();
    assert_eq!(handed_out.len(), 1);
    assert!(!handed_out[0].exists(), "{handed_out:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn cancelling_a_save_in_the_replacement_folder_keeps_the_file() {
    let rig = Rig::start("save-replacement-folder-cancel").await;
    rig.server.serve("file", Content::bytes(body()));
    write(&rig.path("chosen/saved.bin"), b"what the user had");
    ReplacementFolderStandIn::set(rig.path("replacing"));
    pause::fail_next(STAGING_BESIDE);
    let wrote = pause::arm(WROTE_A_SAVED_CHUNK);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    wrote.until_arrived().await;
    assert!(rig.media.cancel_download(&id));
    wrote.release();
    rig.until_phase(&id, TransferPhase::Cancelled).await;
    until_saves_end(&rig, "chosen/saved.bin").await;

    assert_eq!(read(&rig.path("chosen/saved.bin")), b"what the user had");
    assert_eq!(saved_folder(&rig, "chosen/saved.bin"), ["saved.bin"]);
    let handed_out = ReplacementFolderStandIn::handed_out();
    assert_eq!(handed_out.len(), 1);
    assert!(!handed_out[0].exists(), "{handed_out:?}");
}

#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_save_to_a_link_replaces_the_file_it_points_to() {
    let rig = Rig::start("save-link").await;
    rig.server.serve("file", Content::bytes(body()));
    write(&rig.path("chosen/real.bin"), b"what the user had");
    link(&rig.path("chosen/link.bin"), "real.bin");

    let id = save(&rig, plain("file"), "chosen/link.bin");
    let ended = until_ended(&rig, &id).await;
    until_saves_end(&rig, "chosen/link.bin").await;

    assert_eq!(ended.phase, TransferPhase::Completed, "{ended:?}");
    assert!(is_link(&rig.path("chosen/link.bin")));
    assert_eq!(read(&rig.path("chosen/real.bin")), body());
    assert_eq!(
        saved_folder(&rig, "chosen/real.bin"),
        ["link.bin", "real.bin"]
    );
}

#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped")]
async fn cancelling_a_save_to_a_link_keeps_the_file_it_points_to() {
    let rig = Rig::start("save-link-cancel").await;
    rig.server.serve("file", Content::bytes(body()));
    write(&rig.path("chosen/real.bin"), b"what the user had");
    link(&rig.path("chosen/link.bin"), "real.bin");
    let wrote = pause::arm(WROTE_A_SAVED_CHUNK);

    let id = save(&rig, plain("file"), "chosen/link.bin");
    wrote.until_arrived().await;
    assert!(rig.media.cancel_download(&id));
    wrote.release();
    rig.until_phase(&id, TransferPhase::Cancelled).await;
    until_saves_end(&rig, "chosen/link.bin").await;

    assert!(is_link(&rig.path("chosen/link.bin")));
    assert_eq!(read(&rig.path("chosen/real.bin")), b"what the user had");
    assert_eq!(
        saved_folder(&rig, "chosen/real.bin"),
        ["link.bin", "real.bin"]
    );
}

#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_save_to_a_link_to_no_file_makes_that_file() {
    let rig = Rig::start("save-dangling-link").await;
    rig.server.serve("file", Content::bytes(body()));
    std::fs::create_dir_all(rig.path("chosen")).ok();
    link(&rig.path("chosen/link.bin"), "real.bin");

    let id = save(&rig, plain("file"), "chosen/link.bin");
    let ended = until_ended(&rig, &id).await;
    until_saves_end(&rig, "chosen/link.bin").await;

    assert_eq!(ended.phase, TransferPhase::Completed, "{ended:?}");
    assert!(is_link(&rig.path("chosen/link.bin")));
    assert_eq!(read(&rig.path("chosen/real.bin")), body());
}

#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_save_through_a_link_waits_its_turn_with_saves_to_the_file() {
    let rig = Rig::start("save-link-turn").await;
    rig.server.serve("file", Content::bytes(body()));
    write(&rig.path("chosen/real.bin"), b"what the user had");
    link(&rig.path("chosen/link.bin"), "real.bin");
    let turn = destination_lock(&followed_link(rig.path("chosen/link.bin")));
    let taken = turn.clone().lock_owned().await;

    let id = save(&rig, plain("file"), "chosen/link.bin");
    let waiting = async {
        // The map, this test, its guard and the waiting save hold it.
        while Arc::strong_count(&turn) < 4 {
            tokio::task::yield_now().await;
        }
    };
    tokio::select! {
        () = waiting => {}
        ended = until_ended(&rig, &id) => panic!("saved without waiting its turn: {ended:?}"),
    }
    drop(taken);
    rig.until_phase(&id, TransferPhase::Completed).await;

    assert_eq!(read(&rig.path("chosen/real.bin")), body());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rename_that_may_not_be_on_disk_stays_noted_until_the_next_start() {
    let rig = Rig::start("save-unsynced-folder").await;
    rig.server.serve("file", Content::bytes(body()));
    std::fs::create_dir_all(rig.path("chosen")).ok();
    pause::fail_next(SYNCING_THE_FOLDER);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    rig.until_phase(&id, TransferPhase::Completed).await;
    until_saves_end(&rig, "chosen/saved.bin").await;
    assert_eq!(saved_folder(&rig, "media/saving/entry").len(), 1);

    rig.media.recover_from_last_run().await;

    assert_eq!(read(&rig.path("chosen/saved.bin")), body());
    assert!(saved_folder(&rig, "media/saving/entry").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn saving_bytes_replaces_the_file() {
    let rig = Rig::start("save-bytes").await;
    write(&rig.path("chosen/saved.png"), b"what the user had");

    let saved = rig
        .media
        .save_file(rig.path("chosen/saved.png"), body())
        .await;

    assert!(saved.is_ok(), "{saved:?}");
    assert_eq!(read(&rig.path("chosen/saved.png")), body());
    assert_eq!(saved_folder(&rig, "chosen/saved.png"), ["saved.png"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_save_of_bytes_keeps_the_file() {
    let rig = Rig::start("save-bytes-fail").await;
    write(&rig.path("chosen/saved.png"), b"what the user had");
    pause::fail_next(WRITING_A_SAVED_CHUNK);

    let saved = rig
        .media
        .save_file(rig.path("chosen/saved.png"), body())
        .await;

    assert_eq!(
        saved.map_err(|error| error.code),
        Err(ErrorCode::StorageFull)
    );
    assert_eq!(read(&rig.path("chosen/saved.png")), b"what the user had");
    assert_eq!(saved_folder(&rig, "chosen/saved.png"), ["saved.png"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_save_to_a_new_file_leaves_nothing() {
    let rig = Rig::start("save-new-fail").await;
    rig.server.serve("file", Content::bytes(body()));
    std::fs::create_dir_all(rig.path("chosen")).ok();
    pause::fail_next(WRITING_A_SAVED_CHUNK);

    let id = save(&rig, plain("file"), "chosen/saved.bin");
    let ended = until_ended(&rig, &id).await;
    until_saves_end(&rig, "chosen/saved.bin").await;

    assert_eq!(ended.phase, TransferPhase::Failed, "{ended:?}");
    assert!(saved_folder(&rig, "chosen/saved.bin").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn saving_into_a_missing_folder_fails_as_denied() {
    let rig = Rig::start("save-denied").await;
    rig.server.serve("file", Content::bytes(body()));

    let id = save(&rig, plain("file"), "missing/saved.bin");
    let ended = until_ended(&rig, &id).await;

    assert_eq!(ended.failure, Some(TransferFailure::SaveDenied));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limited_download_fails_with_a_way_to_try_again() {
    let rig = Rig::start("save-limited").await;
    rig.server.serve("file", Content::bytes(body()));
    rig.server.fail_next(
        "/download/",
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow down" }),
    );

    let id = save(&rig, plain("file"), "saved.bin");
    let ended = until_ended(&rig, &id).await;

    assert_eq!(
        ended.failure,
        Some(TransferFailure::RateLimited),
        "{ended:?}"
    );
    assert!(ended.can_retry);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_missing_token_fails_as_signed_out_without_a_refresh() {
    let rig = Rig::start("save-missing-token").await;
    rig.server.serve("file", Content::bytes(body()));
    rig.server.fail_next(
        "/download/",
        "401 Unauthorized",
        json!({ "errcode": "M_MISSING_TOKEN", "error": "no token" }),
    );

    let id = save(&rig, plain("file"), "saved.bin");
    let ended = until_ended(&rig, &id).await;

    assert_eq!(ended.failure, Some(TransferFailure::SignedOut), "{ended:?}");
    assert_eq!(rig.server.count("/refresh"), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rejected_refresh_fails_the_download_as_signed_out() {
    let rig = Rig::start("save-refresh-rejected").await;
    rig.server.serve("file", Content::bytes(body()));
    let unknown_token = json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "gone" });
    rig.server
        .fail_next("/download/", "401 Unauthorized", unknown_token);

    let id = save(&rig, plain("file"), "saved.bin");
    let ended = until_ended(&rig, &id).await;

    assert_eq!(ended.failure, Some(TransferFailure::SignedOut), "{ended:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_download_left_behind_by_the_last_run_is_cleared() {
    let rig = Rig::start("save-leftovers").await;
    let folder = rig.path("media/transfers");
    if let Err(error) = std::fs::create_dir_all(&folder) {
        panic!("{error}");
    }
    let left = folder.join("download-1");
    if let Err(error) = std::fs::write(&left, b"partial") {
        panic!("{error}");
    }

    rig.media.recover_from_last_run().await;

    assert!(!left.exists());
}

/// Measures the heap, so what it shows is what the download holds on to. A held
/// file would show as all of its bytes, and chunks in flight as a few of them.
#[cfg(target_os = "linux")]
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_large_encrypted_download_passes_through_memory_a_chunk_at_a_time() {
    use super::super::heap_peak::{peak_growth, start_measuring};
    const LARGE: usize = 64 * 1024 * 1024;
    const MOST_IT_MAY_ADD: usize = LARGE / 8;

    let rig = Rig::start("save-large").await;
    let original = rig.path("original");
    write_pattern_file(&original, LARGE);
    let source = encrypt_file(&original, &rig.path("ciphertext"));
    rig.server
        .serve("file", Content::File(rig.path("ciphertext")));

    let start = start_measuring();
    let id = save(&rig, source, "saved.bin");
    let ended = until_ended(&rig, &id).await;
    let added = peak_growth(start);

    assert_eq!(ended.phase, TransferPhase::Completed, "{ended:?}");
    assert_eq!(file_sha256(&rig.path("saved.bin")), file_sha256(&original));
    assert!(added < MOST_IT_MAY_ADD, "the heap grew by {added} bytes");
    println!("the heap grew by {added} bytes for a {LARGE} byte file");
}

#[cfg(target_os = "linux")]
fn encrypt_file(input: &Path, output: &Path) -> MediaSource {
    let opened = File::open(input);
    let Ok(file) = opened else {
        panic!("{input:?}");
    };
    let mut reader = std::io::BufReader::new(file);
    let mut encryptor = AttachmentEncryptor::new(&mut reader);
    let created = File::create(output);
    let Ok(mut writer) = created else {
        panic!("{output:?}");
    };
    let copied = std::io::copy(&mut encryptor, &mut writer);
    assert!(copied.is_ok(), "{copied:?}");
    let keys = encryptor.finish();
    let uri = OwnedMxcUri::from("mxc://localhost/file");
    let file = EncryptedFile::new(uri, keys.encryption_info, keys.hashes);
    MediaSource::Encrypted(Box::new(file))
}
