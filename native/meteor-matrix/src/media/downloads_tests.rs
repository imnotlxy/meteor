//! Saving a file against a media repository that behaves, and one that
//! doesn't: resuming, cancelling and what either leaves on disk.

use super::{
    super::{
        fetch::{OPENED_THE_DOWNLOAD, OPENING_THE_DOWNLOAD},
        test_server::{BodyEnd, Content, HeldBody, Rig, file_sha256, write_pattern_file},
    },
    *,
};
use crate::crypto::pause;
use matrix_sdk_crypto::AttachmentEncryptor;
use meteor_dto::{TransferData, TransferFailure};
use ruma::{OwnedMxcUri, events::room::EncryptedFile, owned_room_id};
use serde_json::json;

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
