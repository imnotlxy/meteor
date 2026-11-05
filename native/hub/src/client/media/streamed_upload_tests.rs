//! Large uploads against a local server that hashes them as they arrive.

use super::*;
use crate::client::{
    media::transfers::{cancel_transfer, history, retry_transfer, snapshot},
    messages::actions::{send_test_large_file, send_test_large_video},
    session::lifecycle::MAIN_SESSION_TESTS,
    testing::{
        ScratchDir,
        homeserver::{Requests, Route, UploadSink, routed_client},
        scratch_dir,
    },
    timeline::{snapshot as timeline_snapshot, track_live_timeline_for_test},
};
use crate::dto::TransferData;
use crate::error::ErrorCode;
use matrix_sdk::config::SyncSettings;
use matrix_sdk_crypto::AttachmentDecryptor;
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{
    fs::OpenOptions,
    io::{Seek, SeekFrom, Write},
    sync::atomic::{AtomicUsize, Ordering},
};
use tokio::time::{Instant, sleep};

/// What the room's encryption state answers on the test's server.
#[derive(Clone, Default)]
struct RoomEncryption(Arc<std::sync::atomic::AtomicBool>);

impl RoomEncryption {
    fn enable(&self) {
        self.0.store(true, Ordering::SeqCst);
    }

    fn route(&self, request_line: &str) -> Option<Route> {
        let enabled = self.0.load(Ordering::SeqCst);
        if request_line.contains("/state/m.room.encryption") {
            return Some(if enabled {
                Route::ok(json!({ "algorithm": "m.megolm.v1.aes-sha2" }))
            } else {
                Route {
                    status: "404 Not Found",
                    body: json!({ "errcode": "M_NOT_FOUND", "error": "none" }).to_string(),
                    delay: Duration::ZERO,
                }
            });
        }
        if !enabled {
            return None;
        }
        if request_line.contains("/keys/upload") {
            return Some(Route::ok(json!({ "one_time_key_counts": {} })));
        }
        if request_line.contains("/keys/query") {
            return Some(Route::ok(json!({ "device_keys": {} })));
        }
        if request_line.contains("/members") {
            return Some(Route::ok(json!({ "chunk": [] })));
        }
        if request_line.contains("/send/m.room.encrypted/") {
            return Some(Route::ok(json!({ "event_id": "$sent" })));
        }
        request_line.contains("/sync").then(|| {
            Route::ok(json!({
                "next_batch": "encrypted",
                "rooms": { "join": { ROOM: {
                    "timeline": { "events": [{
                        "type": "m.room.encryption",
                        "state_key": "",
                        "sender": "@other:localhost",
                        "event_id": "$encryption",
                        "origin_server_ts": 3,
                        "content": { "algorithm": "m.megolm.v1.aes-sha2" },
                    }] },
                } } },
            }))
        })
    }
}

const ROOM: &str = "!large:localhost";
const LARGE: u64 = 256 << 20;
/// The whole file is many times this, so reading it into memory cannot pass.
const MAX_MEMORY_GROWTH: u64 = 48 << 20;
/// What `RequestConfig::short_retry` sends before it reports a failure.
const THUMBNAIL_TRIES: usize = 3;

/// A sparse file of `size` bytes, with content at both ends and the middle
/// so that bytes lost, repeated or reordered change its hash.
fn sparse_file(dir: &ScratchDir, size: u64) -> PathBuf {
    let path = dir.join("large.bin");
    let write = || -> io::Result<()> {
        let mut file = File::create(&path)?;
        file.set_len(size)?;
        for offset in [0, size / 2, size - 4] {
            file.seek(SeekFrom::Start(offset))?;
            file.write_all(&offset.to_be_bytes()[4..])?;
        }
        Ok(())
    };
    if let Err(error) = write() {
        panic!("creating the file failed: {error:?}");
    }
    path
}

fn sha256_of(reader: &mut impl Read) -> Vec<u8> {
    let mut hash = Sha256::new();
    let mut chunk = vec![0u8; 1 << 20];
    loop {
        match reader.read(&mut chunk) {
            Ok(0) => return hash.finalize().to_vec(),
            Ok(read) => hash.update(&chunk[..read]),
            Err(error) => panic!("reading failed: {error:?}"),
        }
    }
}

fn file_sha256(path: &Path) -> Vec<u8> {
    match File::open(path) {
        Ok(mut file) => sha256_of(&mut file),
        Err(error) => panic!("opening failed: {error:?}"),
    }
}

/// Starts counting peak memory from now on.
fn reset_peak_memory() {
    if let Err(error) = std::fs::write("/proc/self/clear_refs", "5") {
        panic!("resetting the peak failed: {error:?}");
    }
}

fn memory_status(field: &str) -> u64 {
    let status = match std::fs::read_to_string("/proc/self/status") {
        Ok(status) => status,
        Err(error) => panic!("reading the status failed: {error:?}"),
    };
    let kilobytes = status
        .lines()
        .find_map(|line| line.strip_prefix(field))
        .and_then(|rest| rest.trim_start_matches(':').split_whitespace().next())
        .and_then(|value| value.parse::<u64>().ok());
    match kilobytes {
        Some(kilobytes) => kilobytes * 1024,
        None => panic!("{field} is missing from {status}"),
    }
}

async fn wait_for(id: &str, done: impl Fn(&TransferData) -> bool) -> TransferData {
    let deadline = Instant::now() + Duration::from_secs(25);
    loop {
        if let Some(data) = snapshot(id)
            && done(&data)
        {
            return data;
        }
        if Instant::now() > deadline {
            panic!("transfer {id} did not get there: {:?}", snapshot(id));
        }
        sleep(Duration::from_millis(5)).await;
    }
}

async fn wait_for_phase(id: &str, phase: TransferPhase) -> TransferData {
    wait_for(id, |data| data.phase == phase).await
}

fn sent_messages(requests: &Requests) -> Vec<String> {
    requests
        .beyond_sync()
        .into_iter()
        .filter(|line| line.contains("/send/m.room.message/"))
        .collect()
}

fn refused(status: &'static str) -> Route {
    Route {
        status,
        body: json!({ "errcode": "M_UNKNOWN", "error": "no" }).to_string(),
        delay: Duration::ZERO,
    }
}

/// A homeserver that answers the first `refusals` uploads with `refusal`.
async fn server(refusals: usize, refusal: &'static str) -> (Client, Requests, Room) {
    server_refusing(move |upload| (upload < refusals).then_some(refusal)).await
}

/// A homeserver that answers the uploads it counts from zero as `refusal`
/// says, accepting those it has no status for.
async fn server_refusing(
    refusal: impl Fn(usize) -> Option<&'static str> + Send + Sync + 'static,
) -> (Client, Requests, Room) {
    server_with_encryption(RoomEncryption::default(), refusal).await
}

async fn server_with_encryption(
    encryption: RoomEncryption,
    refusal: impl Fn(usize) -> Option<&'static str> + Send + Sync + 'static,
) -> (Client, Requests, Room) {
    let uploads = AtomicUsize::new(0);
    let (client, requests) = routed_client(ROOM, move |request_line| {
        if let Some(route) = encryption.route(request_line) {
            return Some(route);
        }
        if request_line.contains("/media/v3/upload") {
            let upload = uploads.fetch_add(1, Ordering::SeqCst);
            return Some(match refusal(upload) {
                Some(status) => refused(status),
                None => Route::ok(json!({ "content_uri": "mxc://localhost/large" })),
            });
        }
        if request_line.contains("/send/m.room.message/") {
            return Some(Route::ok(json!({ "event_id": "$sent" })));
        }
        None
    })
    .await;
    let Some(room) = client.rooms().into_iter().next() else {
        panic!("the room is missing");
    };
    (client, requests, room)
}

fn uploads(requests: &Requests) -> usize {
    requests
        .beyond_sync()
        .iter()
        .filter(|line| line.contains("/media/v3/upload"))
        .count()
}

async fn wait_for_message(requests: &Requests) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while sent_messages(requests).is_empty() && Instant::now() < deadline {
        sleep(Duration::from_millis(5)).await;
    }
}

async fn start(room: &Room, path: &Path, size: u64) -> String {
    match send_test_large_file(room, path.to_owned(), size).await {
        Ok(id) => id,
        Err(error) => panic!("starting failed: {error:?}"),
    }
}

#[tokio::test]
async fn a_large_file_reaches_the_server_whole_without_being_held_in_memory() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload");
    let path = sparse_file(&dir, LARGE);
    let expected = file_sha256(&path);
    let sink = UploadSink::install();
    let (_client, requests, room) = server(0, "").await;

    reset_peak_memory();
    let before = memory_status("VmRSS");
    let id = start(&room, &path, LARGE).await;
    wait_for_phase(&id, TransferPhase::Completed).await;
    let growth = memory_status("VmHWM").saturating_sub(before);

    assert!(growth < MAX_MEMORY_GROWTH, "memory grew by {growth} bytes");
    assert_eq!(sink.received(), LARGE);
    assert_eq!(sink.sha256(), expected);
    let reported: Vec<u64> = history(&id)
        .iter()
        .map(|data| data.transferred_bytes)
        .collect();
    assert!(reported.is_sorted(), "{reported:?}");
    assert!(reported.len() > 2, "{reported:?}");

    let deadline = Instant::now() + Duration::from_secs(10);
    while sent_messages(&requests).is_empty() && Instant::now() < deadline {
        sleep(Duration::from_millis(5)).await;
    }
    let Some(message) = requests.json_body("/send/m.room.message/") else {
        panic!("no message was sent");
    };
    assert_eq!(message["msgtype"], "m.file");
    assert_eq!(message["url"], "mxc://localhost/large");
    assert_eq!(message["filename"], "large.bin");
    assert_eq!(message["info"]["size"], LARGE);
}

#[tokio::test]
async fn an_encrypted_upload_decrypts_to_the_file_without_being_held_in_memory() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-encrypted");
    let size = 128 << 20;
    let path = sparse_file(&dir, size);
    let expected = file_sha256(&path);
    let ciphertext_path = dir.join("ciphertext");
    let sink = UploadSink::install();
    match File::create(&ciphertext_path) {
        Ok(file) => sink.copy_to(file),
        Err(error) => panic!("creating the copy failed: {error:?}"),
    }
    let (client, _requests, _room) = server(0, "").await;
    let source = match SourceFile::inspect(&path, size) {
        Ok(source) => source,
        Err(error) => panic!("inspecting failed: {error:?}"),
    };
    let report: Arc<dyn Fn(u64) + Send + Sync> = Arc::new(|_| {});

    reset_peak_memory();
    let before = memory_status("VmRSS");
    let uploaded = upload_file(
        &client,
        &source,
        &mime::APPLICATION_OCTET_STREAM,
        true,
        &report,
    )
    .await;
    let growth = memory_status("VmHWM").saturating_sub(before);
    assert!(growth < MAX_MEMORY_GROWTH, "memory grew by {growth} bytes");

    let Ok(MediaSource::Encrypted(file)) = uploaded else {
        panic!("the upload is not encrypted: {uploaded:?}");
    };
    assert_eq!(sink.received(), size);
    let mut ciphertext = match File::open(&ciphertext_path) {
        Ok(file) => file,
        Err(error) => panic!("opening failed: {error:?}"),
    };
    assert_ne!(sha256_of(&mut ciphertext), expected);
    if let Err(error) = ciphertext.seek(SeekFrom::Start(0)) {
        panic!("rewinding failed: {error:?}");
    }
    let mut decryptor = match AttachmentDecryptor::new(&mut ciphertext, (*file).into()) {
        Ok(decryptor) => decryptor,
        Err(error) => panic!("the keys are unusable: {error:?}"),
    };
    assert_eq!(sha256_of(&mut decryptor), expected);
}

#[tokio::test]
async fn a_cancelled_upload_stops_reading_and_sends_nothing() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-cancel");
    let path = sparse_file(&dir, LARGE);
    let sink = UploadSink::install();
    sink.hold_at(1 << 20);
    let (_client, requests, room) = server(0, "").await;
    let id = start(&room, &path, LARGE).await;
    wait_for(&id, |data| data.transferred_bytes > 0).await;

    assert!(matches!(cancel_transfer(&id).await, Ok(true)));
    assert_eq!(
        snapshot(&id).map(|data| data.phase),
        Some(TransferPhase::Cancelled)
    );
    sink.resume();
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut read = BYTES_READ.load(Ordering::SeqCst);
    while Instant::now() < deadline {
        sleep(Duration::from_millis(100)).await;
        let now = BYTES_READ.load(Ordering::SeqCst);
        if now == read {
            break;
        }
        read = now;
    }
    assert!(read < LARGE / 2, "read {read} of {LARGE} bytes");
    assert!(sent_messages(&requests).is_empty());
}

#[tokio::test]
async fn a_recoverable_failure_reads_the_file_again_and_sends_one_message() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-retry");
    let size = 4 << 20;
    let path = sparse_file(&dir, size);
    UploadSink::install();
    let (_client, requests, room) = server(1, "500 Internal Server Error").await;
    let id = start(&room, &path, size).await;

    let failed = wait_for_phase(&id, TransferPhase::Failed).await;
    assert_eq!(failed.failure, Some(TransferFailure::Server));
    assert!(failed.retries_automatically);
    wait_for_phase(&id, TransferPhase::Completed).await;

    assert!(BYTES_READ.load(Ordering::SeqCst) >= size * 2);
    let deadline = Instant::now() + Duration::from_secs(10);
    while sent_messages(&requests).is_empty() && Instant::now() < deadline {
        sleep(Duration::from_millis(5)).await;
    }
    assert_eq!(sent_messages(&requests).len(), 1);
}

#[tokio::test]
async fn a_file_deleted_before_a_retry_fails_as_changed() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-deleted");
    let size = 1 << 20;
    let path = sparse_file(&dir, size);
    UploadSink::install();
    let (_client, requests, room) = server(1, "403 Forbidden").await;
    let id = start(&room, &path, size).await;
    let failed = wait_for_phase(&id, TransferPhase::Failed).await;
    assert_eq!(failed.failure, Some(TransferFailure::Forbidden));
    assert!(!failed.retries_automatically);

    if let Err(error) = std::fs::remove_file(&path) {
        panic!("deleting failed: {error:?}");
    }
    let retried = retry_transfer(&id).await;
    assert!(retried.is_ok(), "{retried:?}");
    let failed = wait_for(&id, |data| {
        data.failure == Some(TransferFailure::FileChanged)
    })
    .await;
    assert_eq!(failed.phase, TransferPhase::Failed);
    assert!(sent_messages(&requests).is_empty());
}

#[tokio::test]
async fn a_file_cut_short_while_uploading_fails_as_changed() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-truncated");
    let size = 64 << 20;
    let path = sparse_file(&dir, size);
    let sink = UploadSink::install();
    sink.hold_at(1 << 20);
    let (_client, requests, room) = server(0, "").await;
    let id = start(&room, &path, size).await;
    wait_for(&id, |data| data.transferred_bytes > 0).await;

    let truncated = OpenOptions::new()
        .write(true)
        .open(&path)
        .and_then(|file| file.set_len(size / 2));
    assert!(truncated.is_ok(), "{truncated:?}");
    sink.resume();

    let failed = wait_for_phase(&id, TransferPhase::Failed).await;
    assert_eq!(failed.failure, Some(TransferFailure::FileChanged));
    assert!(!failed.retries_automatically);
    assert!(sent_messages(&requests).is_empty());
}

#[tokio::test]
async fn a_timeline_shows_the_upload_below_its_messages_until_it_is_queued() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-echo");
    let size = 8 << 20;
    let path = sparse_file(&dir, size);
    let sink = UploadSink::install();
    sink.hold_at(1 << 20);
    let (_client, _requests, room) = server(0, "").await;
    let _timeline = track_live_timeline_for_test(&room).await;
    let id = start(&room, &path, size).await;
    let pending_id = |transfer: &TransferData| {
        format!(
            "pending-upload-{}",
            transfer.transaction_id.clone().unwrap_or_default()
        )
    };
    let transfer = wait_for(&id, |data| data.transferred_bytes > 0).await;
    let shows_echo = || {
        timeline_snapshot::current(room.room_id().as_str())
            .is_some_and(|shown| shown.has_message(&pending_id(&transfer)))
    };
    let deadline = Instant::now() + Duration::from_secs(10);
    while !shows_echo() && Instant::now() < deadline {
        sleep(Duration::from_millis(5)).await;
    }
    assert!(shows_echo(), "the upload has no echo");

    sink.resume();
    wait_for_phase(&id, TransferPhase::Completed).await;
    let deadline = Instant::now() + Duration::from_secs(10);
    while shows_echo() && Instant::now() < deadline {
        sleep(Duration::from_millis(5)).await;
    }
    assert!(!shows_echo(), "the echo outlived the upload");
}

#[tokio::test]
async fn an_unknown_encryption_state_uploads_nothing() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-encryption-state");
    let size = 1 << 20;
    let path = sparse_file(&dir, size);
    UploadSink::install();
    let (client, requests) = routed_client(ROOM, |request_line| {
        request_line
            .contains("/state/m.room.encryption")
            .then(|| refused("403 Forbidden"))
    })
    .await;
    let Some(room) = client.rooms().into_iter().next() else {
        panic!("the room is missing");
    };

    let started = send_test_large_file(&room, path, size).await;

    let Err(error) = started else {
        panic!("the upload started: {started:?}");
    };
    assert_eq!(error.code, ErrorCode::Forbidden);
    assert_eq!(uploads(&requests), 0);
    assert_eq!(BYTES_READ.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn only_so_many_uploads_run_and_a_waiting_one_cancels_at_once() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-slots");
    let size = 8 << 20;
    let path = sparse_file(&dir, size);
    let sink = UploadSink::install();
    sink.hold_at(1 << 20);
    let (_client, _requests, room) = server(0, "").await;
    let mut ids = Vec::new();
    for _ in 0..MAX_CONCURRENT_UPLOADS + 2 {
        ids.push(start(&room, &path, size).await);
    }
    let (running, waiting) = ids.split_at(MAX_CONCURRENT_UPLOADS);
    for id in running {
        wait_for(id, |data| data.transferred_bytes > 0).await;
    }
    for id in waiting {
        let data = snapshot(id);
        assert_eq!(data.map(|data| data.phase), Some(TransferPhase::Preparing));
    }

    let (cancelled, next) = (&waiting[0], &waiting[1]);
    assert!(matches!(cancel_transfer(cancelled).await, Ok(true)));
    assert_eq!(
        snapshot(cancelled).map(|data| data.phase),
        Some(TransferPhase::Cancelled)
    );
    sink.resume();

    for id in running.iter().chain([next]) {
        wait_for_phase(id, TransferPhase::Completed).await;
    }
    let peak = history(next)
        .iter()
        .map(|data| data.transferred_bytes)
        .max();
    assert_eq!(peak, Some(size));
    assert_eq!(sink.received(), size * 3);
    assert_eq!(BYTES_READ.load(Ordering::SeqCst), size * 3);
}

#[tokio::test]
async fn a_thumbnail_the_server_could_not_take_is_retried_without_the_file() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-thumbnail-retry");
    let size = 4 << 20;
    let path = sparse_file(&dir, size);
    UploadSink::install();
    let (_client, requests, room) = server_refusing(|upload| {
        (1..=THUMBNAIL_TRIES)
            .contains(&upload)
            .then_some("500 Internal Server Error")
    })
    .await;
    let id = match send_test_large_video(&room, path, size).await {
        Ok(id) => id,
        Err(error) => panic!("starting failed: {error:?}"),
    };

    let failed = wait_for_phase(&id, TransferPhase::Failed).await;
    assert_eq!(failed.failure, Some(TransferFailure::Server));
    assert!(failed.retries_automatically);
    wait_for_phase(&id, TransferPhase::Completed).await;
    wait_for_message(&requests).await;

    assert_eq!(BYTES_READ.load(Ordering::SeqCst), size);
    assert_eq!(uploads(&requests), THUMBNAIL_TRIES + 2);
    let Some(message) = requests.json_body("/send/m.room.message/") else {
        panic!("no message was sent");
    };
    assert_eq!(message["info"]["thumbnail_url"], "mxc://localhost/large");
}

#[tokio::test]
async fn a_thumbnail_the_server_refused_waits_for_the_user_and_keeps_the_file() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-thumbnail-refused");
    let size = 4 << 20;
    let path = sparse_file(&dir, size);
    UploadSink::install();
    let (_client, requests, room) =
        server_refusing(|upload| (upload == 1).then_some("403 Forbidden")).await;
    let id = match send_test_large_video(&room, path, size).await {
        Ok(id) => id,
        Err(error) => panic!("starting failed: {error:?}"),
    };

    let failed = wait_for_phase(&id, TransferPhase::Failed).await;
    assert_eq!(failed.failure, Some(TransferFailure::Forbidden));
    assert!(!failed.retries_automatically);
    assert_eq!(uploads(&requests), 2);

    let retried = retry_transfer(&id).await;
    assert!(retried.is_ok(), "{retried:?}");
    wait_for_phase(&id, TransferPhase::Completed).await;
    wait_for_message(&requests).await;

    assert_eq!(BYTES_READ.load(Ordering::SeqCst), size);
    assert_eq!(uploads(&requests), 3);
    assert_eq!(sent_messages(&requests).len(), 1);
}

#[tokio::test]
async fn a_room_encrypted_while_waiting_for_a_slot_gets_ciphertext_and_no_keys_in_the_clear() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-encrypted-while-waiting");
    let size = 4 << 20;
    let path = sparse_file(&dir, size);
    let expected = file_sha256(&path);
    let sink = UploadSink::install();
    let encryption = RoomEncryption::default();
    let (client, requests, room) = server_with_encryption(encryption.clone(), |_| None).await;
    let slots = UPLOAD_SLOTS.current();
    let taken = match slots.acquire_many(MAX_CONCURRENT_UPLOADS as u32).await {
        Ok(taken) => taken,
        Err(error) => panic!("taking the slots failed: {error:?}"),
    };
    let id = start(&room, &path, size).await;
    assert!(!room.encryption_state().is_encrypted());
    assert_eq!(
        snapshot(&id).map(|data| data.phase),
        Some(TransferPhase::Preparing)
    );

    encryption.enable();
    drop(taken);
    wait_for(&id, |data| data.transferred_bytes == size).await;
    let deadline = Instant::now() + Duration::from_secs(10);
    while sink.received() < size && Instant::now() < deadline {
        sleep(Duration::from_millis(5)).await;
    }

    assert_eq!(sink.received(), size);
    assert_ne!(sink.sha256(), expected);
    assert_eq!(
        snapshot(&id).map(|data| data.phase),
        Some(TransferPhase::Uploading),
        "the message must wait until the client knows the room is encrypted"
    );

    let synced = client.sync_once(SyncSettings::new()).await;
    assert!(synced.is_ok(), "{synced:?}");
    assert!(room.encryption_state().is_encrypted());
    wait_for_phase(&id, TransferPhase::Completed).await;
    let deadline = Instant::now() + Duration::from_secs(10);
    while !requests.has("/send/m.room.encrypted/") && Instant::now() < deadline {
        sleep(Duration::from_millis(5)).await;
    }
    assert!(requests.has("/send/m.room.encrypted/"));
    assert!(sent_messages(&requests).is_empty());
}

#[tokio::test]
async fn a_file_sent_in_the_clear_goes_again_encrypted_once_the_room_is() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-encrypted-before-retry");
    let size = 4 << 20;
    let path = sparse_file(&dir, size);
    let expected = file_sha256(&path);
    UploadSink::install();
    let encryption = RoomEncryption::default();
    let (_client, _requests, room) = server_with_encryption(encryption.clone(), |upload| {
        (upload == 1).then_some("403 Forbidden")
    })
    .await;
    let id = match send_test_large_video(&room, path, size).await {
        Ok(id) => id,
        Err(error) => panic!("starting failed: {error:?}"),
    };
    wait_for_phase(&id, TransferPhase::Failed).await;
    assert_eq!(BYTES_READ.load(Ordering::SeqCst), size);

    let retry_sink = UploadSink::install();
    let received_path = dir.join("received");
    match File::create(&received_path) {
        Ok(file) => retry_sink.copy_to(file),
        Err(error) => panic!("creating the copy failed: {error:?}"),
    }
    encryption.enable();
    let retried = retry_transfer(&id).await;
    assert!(retried.is_ok(), "{retried:?}");
    let deadline = Instant::now() + Duration::from_secs(10);
    while retry_sink.received() <= size && Instant::now() < deadline {
        sleep(Duration::from_millis(5)).await;
    }

    assert_eq!(BYTES_READ.load(Ordering::SeqCst), size * 2);
    let received = match File::open(&received_path) {
        Ok(file) => file,
        Err(error) => panic!("opening failed: {error:?}"),
    };
    assert_ne!(sha256_of(&mut received.take(size)), expected);
}

#[tokio::test]
async fn a_room_that_cannot_say_whether_it_is_encrypted_gets_nothing_when_a_slot_frees_up() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let dir = scratch_dir("streamed-upload-unknown-encryption");
    let size = 1 << 20;
    let path = sparse_file(&dir, size);
    let sink = UploadSink::install();
    let refuses = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let refusing = refuses.clone();
    let (client, requests) = routed_client(ROOM, move |request_line| {
        if !request_line.contains("/state/m.room.encryption") {
            return None;
        }
        Some(if refusing.load(Ordering::SeqCst) {
            refused("403 Forbidden")
        } else {
            Route {
                status: "404 Not Found",
                body: json!({ "errcode": "M_NOT_FOUND", "error": "none" }).to_string(),
                delay: Duration::ZERO,
            }
        })
    })
    .await;
    let Some(room) = client.rooms().into_iter().next() else {
        panic!("the room is missing");
    };
    let slots = UPLOAD_SLOTS.current();
    let taken = match slots.acquire_many(MAX_CONCURRENT_UPLOADS as u32).await {
        Ok(taken) => taken,
        Err(error) => panic!("taking the slots failed: {error:?}"),
    };
    let id = start(&room, &path, size).await;

    refuses.store(true, Ordering::SeqCst);
    drop(taken);
    let failed = wait_for_phase(&id, TransferPhase::Failed).await;

    assert_eq!(failed.failure, Some(TransferFailure::Forbidden));
    assert!(!failed.retries_automatically);
    assert_eq!(sink.received(), 0);
    assert_eq!(uploads(&requests), 0);
}
