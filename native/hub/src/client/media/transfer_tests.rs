//! Uploads and downloads against local servers: progress, cancellation with
//! its cleanup, retries, and encrypted files.

use crate::client::{
    media::cache::{CacheRequest, CachedFile, cached_file, release_media_file},
    media::download::{DownloadError, DownloadRequest, SAVE_CHUNK_PAUSE_MS, fetch},
    media::images::first_usable_copy,
    media::transfers::{
        cancel_transfer, history, holds_recipe, retry_transfer, snapshot, track_download,
        trim_retry_copies_to, upload_id,
    },
    messages::actions::{send_test_image, send_test_photo, send_test_voice},
    session::lifecycle::{MAIN_SESSION_TESTS, current_session, replace_session_for_tests},
    testing::{
        ScratchDir,
        homeserver::{Requests, Route, refreshing_client, routed_client},
        scratch_dir,
    },
};
use crate::dto::{TransferData, TransferFailure, TransferPhase};
use crate::error::ErrorCode;
use image::{ImageFormat, Rgb, RgbImage};
use matrix_sdk::{
    Client, Room, SessionMeta, SessionTokens,
    authentication::matrix::MatrixSession,
    media::{MediaFormat, MediaRequestParameters},
    ruma::{
        OwnedRoomId, OwnedTransactionId, events::room::MediaSource, owned_room_id, owned_user_id,
    },
};
use matrix_sdk_crypto::AttachmentEncryptor;
use serde_json::json;
use std::{
    io::{Cursor, Read},
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicU64, AtomicUsize, Ordering},
    },
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    time::{Duration, Instant, sleep},
};

/// How the media server sends a file's body.
#[derive(Clone, Copy)]
enum Body {
    /// In chunks of `chunk` bytes with `pause` between them.
    Paced { chunk: usize, pause: Duration },
    /// Like [`Body::Paced`], without a length, as chunked responses come.
    Unsized { chunk: usize, pause: Duration },
    /// Half of it, then nothing until the connection is dropped.
    Stall,
}

/// Serves `/versions` and `content` as every media download.
async fn media_client(content: Vec<u8>, body: Body) -> Client {
    counted_media_client(content, body, "DEVICE").await.0
}

/// Like [`media_client`] for the given device, also counting the media
/// downloads the server answered.
async fn counted_media_client(
    content: Vec<u8>,
    body: Body,
    device_id: &str,
) -> (Client, Arc<AtomicUsize>) {
    let media_requests = Arc::new(AtomicUsize::new(0));
    let listener = match TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("binding failed: {error:?}"),
    };
    let address = match listener.local_addr() {
        Ok(address) => address,
        Err(error) => panic!("reading the address failed: {error:?}"),
    };
    let content = Arc::new(content);
    let counted = media_requests.clone();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let content = content.clone();
            let counted = counted.clone();
            tokio::spawn(async move {
                let mut request = Vec::new();
                let mut buffer = [0u8; 4096];
                while !request.windows(4).any(|window| window == b"\r\n\r\n") {
                    match stream.read(&mut buffer).await {
                        Ok(0) | Err(_) => return,
                        Ok(read) => request.extend_from_slice(&buffer[..read]),
                    }
                }
                let request = String::from_utf8_lossy(&request).to_string();
                if request.contains("/versions") {
                    let body = json!({ "versions": ["v1.11"] }).to_string();
                    let _ = stream
                        .write_all(
                            format!(
                                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                                body.len()
                            )
                            .as_bytes(),
                        )
                        .await;
                    return;
                }
                if request.contains("/download/") {
                    counted.fetch_add(1, Ordering::SeqCst);
                }
                let length = match body {
                    Body::Unsized { .. } => String::new(),
                    _ => format!("content-length: {}\r\n", content.len()),
                };
                let header = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/octet-stream\r\n{length}connection: close\r\n\r\n"
                );
                if stream.write_all(header.as_bytes()).await.is_err() {
                    return;
                }
                match body {
                    Body::Paced { chunk, pause } | Body::Unsized { chunk, pause } => {
                        for part in content.chunks(chunk) {
                            if stream.write_all(part).await.is_err() {
                                return;
                            }
                            sleep(pause).await;
                        }
                    }
                    Body::Stall => {
                        let _ = stream.write_all(&content[..content.len() / 2]).await;
                        sleep(Duration::from_secs(600)).await;
                    }
                }
            });
        }
    });

    let client = match Client::builder()
        .homeserver_url(format!("http://{address}"))
        .build()
        .await
    {
        Ok(client) => client,
        Err(error) => panic!("building the client failed: {error:?}"),
    };
    let session = MatrixSession {
        meta: SessionMeta {
            user_id: owned_user_id!("@me:localhost"),
            device_id: device_id.into(),
        },
        tokens: SessionTokens {
            access_token: "token".to_owned(),
            refresh_token: None,
        },
    };
    if let Err(error) = client.restore_session(session).await {
        panic!("restoring the session failed: {error:?}");
    }
    (client, media_requests)
}

fn test_content(len: usize) -> Vec<u8> {
    (0..len).map(|index| (index % 251) as u8).collect()
}

fn plain_source() -> MediaSource {
    MediaSource::Plain("mxc://localhost/media".into())
}

/// Encrypts `content` like a sender would, returning what goes over the wire
/// and the source a message would carry.
fn encrypted(content: &[u8]) -> (Vec<u8>, MediaSource) {
    let mut reader = content;
    let mut encryptor = AttachmentEncryptor::new(&mut reader);
    let mut ciphertext = Vec::new();
    if let Err(error) = encryptor.read_to_end(&mut ciphertext) {
        panic!("encrypting failed: {error:?}");
    }
    let keys = encryptor.finish();
    let mut file = match serde_json::to_value(&keys.encryption_info) {
        Ok(file) => file,
        Err(error) => panic!("encoding the keys failed: {error:?}"),
    };
    file["url"] = json!("mxc://localhost/encrypted");
    file["hashes"] = json!(keys.hashes);
    let source = match serde_json::from_value(json!({ "file": file })) {
        Ok(source) => source,
        Err(error) => panic!("building the source failed: {error:?}"),
    };
    (ciphertext, source)
}

struct Download {
    id: String,
    destination: PathBuf,
    temporary_root: PathBuf,
    _dir: ScratchDir,
}

impl Download {
    fn start(client: Client, source: MediaSource, name: &str) -> Self {
        Self::start_declaring(client, source, name, None)
    }

    fn start_declaring(
        client: Client,
        source: MediaSource,
        name: &str,
        declared_size: Option<u64>,
    ) -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let dir = scratch_dir(name);
        let download = Self {
            id: format!(
                "download:test-{name}-{}",
                NEXT.fetch_add(1, Ordering::Relaxed)
            ),
            destination: dir.join("saved.bin"),
            temporary_root: dir.join("temporary"),
            _dir: dir,
        };
        let started = track_download(
            download.id.clone(),
            Arc::new(client),
            owned_room_id!("!room:localhost"),
            Arc::new(DownloadRequest {
                media_source: "{}".to_owned(),
                source,
                destination: download.destination.clone(),
                file_name: "saved.bin".to_owned(),
                declared_size,
                temporary_root: download.temporary_root.clone(),
            }),
        );
        if let Err(error) = started {
            panic!("starting the download failed: {error:?}");
        }
        download
    }

    fn temporary_files_left(&self) -> usize {
        std::fs::read_dir(&self.temporary_root)
            .map(|entries| entries.count())
            .unwrap_or(0)
    }
}

async fn wait_for(id: &str, done: impl Fn(&TransferData) -> bool) -> TransferData {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        if let Some(data) = snapshot(id)
            && done(&data)
        {
            return data;
        }
        if Instant::now() > deadline {
            panic!("transfer {id} did not get there: {:?}", snapshot(id));
        }
        sleep(Duration::from_millis(10)).await;
    }
}

async fn wait_for_phase(id: &str, phase: TransferPhase) -> TransferData {
    wait_for(id, |data| data.phase == phase).await
}

fn phases(id: &str) -> Vec<TransferPhase> {
    let mut phases: Vec<TransferPhase> = Vec::new();
    for data in history(id) {
        if phases.last() != Some(&data.phase) {
            phases.push(data.phase);
        }
    }
    phases
}

#[tokio::test]
async fn a_download_reports_its_progress_and_saves_the_file() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let content = test_content(256 * 1024);
    let client = media_client(
        content.clone(),
        Body::Paced {
            chunk: 8 * 1024,
            pause: Duration::from_millis(15),
        },
    )
    .await;
    let started = Instant::now();
    let download = Download::start(client, plain_source(), "plain");

    let done = wait_for_phase(&download.id, TransferPhase::Completed).await;
    let elapsed = started.elapsed();

    assert_eq!(
        phases(&download.id),
        [
            TransferPhase::Preparing,
            TransferPhase::Downloading,
            TransferPhase::Saving,
            TransferPhase::Completed,
        ]
    );
    assert_eq!(done.transferred_bytes, content.len() as u64);
    let downloading: Vec<TransferData> = history(&download.id)
        .into_iter()
        .filter(|data| data.phase == TransferPhase::Downloading)
        .collect();
    assert!(
        downloading
            .iter()
            .skip(1)
            .all(|data| data.total_bytes == Some(content.len() as u64)),
        "{downloading:?}"
    );
    assert!(
        downloading
            .windows(2)
            .all(|pair| pair[0].transferred_bytes <= pair[1].transferred_bytes)
    );
    // 32 chunks over about half a second; throttled to ten events a second.
    let allowed = (elapsed.as_millis() / 100) as usize + 3;
    assert!(
        downloading.len() <= allowed,
        "{} progress events in {elapsed:?}",
        downloading.len()
    );
    assert!(downloading.len() >= 3, "{downloading:?}");
    assert_eq!(std::fs::read(&download.destination).ok(), Some(content));
    assert_eq!(download.temporary_files_left(), 0);
}

fn download_totals(id: &str) -> Vec<Option<u64>> {
    history(id)
        .into_iter()
        .filter(|data| data.phase == TransferPhase::Downloading && data.transferred_bytes > 0)
        .map(|data| data.total_bytes)
        .collect()
}

#[tokio::test]
async fn without_a_length_the_size_the_message_declares_is_the_total() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let content = test_content(64 * 1024);
    let body = Body::Unsized {
        chunk: 8 * 1024,
        pause: Duration::from_millis(120),
    };
    let size = content.len() as u64;

    let declared = Download::start_declaring(
        media_client(content.clone(), body).await,
        plain_source(),
        "declared",
        Some(size),
    );
    wait_for_phase(&declared.id, TransferPhase::Completed).await;
    let totals = download_totals(&declared.id);
    assert!(!totals.is_empty());
    assert!(
        totals.iter().all(|total| *total == Some(size)),
        "{totals:?}"
    );

    let undeclared = Download::start(
        media_client(content.clone(), body).await,
        plain_source(),
        "undeclared",
    );
    wait_for_phase(&undeclared.id, TransferPhase::Completed).await;
    let totals = download_totals(&undeclared.id);
    assert!(totals.iter().all(Option::is_none), "{totals:?}");

    let understated = Download::start_declaring(
        media_client(content.clone(), body).await,
        plain_source(),
        "understated",
        Some(size / 2),
    );
    let done = wait_for_phase(&understated.id, TransferPhase::Completed).await;
    assert_eq!(done.transferred_bytes, size);
    assert_eq!(download_totals(&understated.id).last(), Some(&None));
    assert_eq!(std::fs::read(&understated.destination).ok(), Some(content));
}

#[tokio::test]
async fn cancelling_a_download_stops_it_and_removes_its_partial_files() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let client = media_client(test_content(512 * 1024), Body::Stall).await;
    let download = Download::start(client, plain_source(), "cancel");
    wait_for(&download.id, |data| data.transferred_bytes > 0).await;
    assert_eq!(download.temporary_files_left(), 1);

    assert!(matches!(cancel_transfer(&download.id).await, Ok(true)));
    let cancelled = wait_for_phase(&download.id, TransferPhase::Cancelled).await;
    assert!(cancelled.can_retry);
    assert!(!cancelled.can_cancel);
    assert!(matches!(cancel_transfer(&download.id).await, Ok(false)));

    let deadline = Instant::now() + Duration::from_secs(5);
    while download.temporary_files_left() > 0 && Instant::now() < deadline {
        sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(download.temporary_files_left(), 0);
    assert!(!download.destination.exists());
    assert_eq!(
        snapshot(&download.id).map(|data| data.phase),
        Some(TransferPhase::Cancelled)
    );
}

#[tokio::test]
async fn a_cancelled_download_can_be_retried() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let content = test_content(64 * 1024);
    let client = media_client(
        content.clone(),
        Body::Paced {
            chunk: 4 * 1024,
            pause: Duration::from_millis(20),
        },
    )
    .await;
    let download = Download::start(client, plain_source(), "retry");
    wait_for(&download.id, |data| data.transferred_bytes > 0).await;
    assert!(matches!(cancel_transfer(&download.id).await, Ok(true)));

    let retried = retry_transfer(&download.id).await;
    assert!(retried.is_ok(), "{retried:?}");
    wait_for_phase(&download.id, TransferPhase::Completed).await;
    assert_eq!(std::fs::read(&download.destination).ok(), Some(content));
    assert_eq!(download.temporary_files_left(), 0);
}

/// The cancelled attempt's save is still writing when the retry begins; it
/// must not remove the file the retry then saves.
#[tokio::test]
async fn a_retry_right_after_cancelling_a_save_keeps_its_file() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let content = test_content(1024 * 1024);
    let client = media_client(
        content.clone(),
        Body::Paced {
            chunk: 1024 * 1024,
            pause: Duration::ZERO,
        },
    )
    .await;
    SAVE_CHUNK_PAUSE_MS.store(100, Ordering::Relaxed);
    let download = Download::start(client, plain_source(), "resave");
    wait_for(&download.id, |data| {
        data.phase == TransferPhase::Saving && data.transferred_bytes > 0
    })
    .await;
    let cancelled = cancel_transfer(&download.id).await;
    let retried = retry_transfer(&download.id).await;
    let finished = wait_for(&download.id, |data| data.phase.is_final()).await;
    SAVE_CHUNK_PAUSE_MS.store(0, Ordering::Relaxed);
    assert!(matches!(cancelled, Ok(true)));
    assert!(retried.is_ok(), "{retried:?}");
    assert_eq!(finished.phase, TransferPhase::Completed);
    sleep(Duration::from_millis(300)).await;
    assert_eq!(std::fs::read(&download.destination).ok(), Some(content));
    assert_eq!(download.temporary_files_left(), 0);
}

/// Whichever of the two comes first wins, and the files agree with it.
#[tokio::test]
async fn a_cancel_racing_the_completion_leaves_a_consistent_result() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let content = test_content(16 * 1024);
    let client = media_client(
        content.clone(),
        Body::Paced {
            chunk: 16 * 1024,
            pause: Duration::ZERO,
        },
    )
    .await;
    let (mut completed, mut cancelled) = (0, 0);
    for round in 0..30 {
        let download = Download::start(client.clone(), plain_source(), "race");
        sleep(Duration::from_micros(round * 300)).await;
        let cancel = cancel_transfer(&download.id).await;
        let finished = wait_for(&download.id, |data| data.phase.is_final()).await;
        // Let an aborted attempt's blocking work notice and clean up.
        sleep(Duration::from_millis(50)).await;
        match (cancel, finished.phase) {
            (Ok(false), TransferPhase::Completed) => {
                completed += 1;
                assert_eq!(
                    std::fs::read(&download.destination).ok().as_ref(),
                    Some(&content)
                );
            }
            (Ok(true), TransferPhase::Cancelled) => {
                cancelled += 1;
                assert!(!download.destination.exists(), "round {round}");
            }
            other => panic!("round {round}: inconsistent {other:?}"),
        }
        assert_eq!(download.temporary_files_left(), 0, "round {round}");
    }
    assert!(completed + cancelled == 30);
}

#[tokio::test]
async fn an_encrypted_download_is_decrypted_before_it_is_saved() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let content = test_content(300 * 1024);
    let (ciphertext, source) = encrypted(&content);
    let client = media_client(
        ciphertext,
        Body::Paced {
            chunk: 32 * 1024,
            pause: Duration::from_millis(5),
        },
    )
    .await;
    let download = Download::start(client, source, "encrypted");

    wait_for_phase(&download.id, TransferPhase::Completed).await;
    assert_eq!(
        phases(&download.id),
        [
            TransferPhase::Preparing,
            TransferPhase::Downloading,
            TransferPhase::Decrypting,
            TransferPhase::Saving,
            TransferPhase::Completed,
        ]
    );
    assert_eq!(std::fs::read(&download.destination).ok(), Some(content));
    assert_eq!(download.temporary_files_left(), 0);
}

#[tokio::test]
async fn a_tampered_encrypted_download_fails_without_saving_anything() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (mut ciphertext, source) = encrypted(&test_content(40 * 1024));
    ciphertext[100] ^= 0xff;
    let client = media_client(
        ciphertext,
        Body::Paced {
            chunk: 64 * 1024,
            pause: Duration::ZERO,
        },
    )
    .await;
    let download = Download::start(client, source, "tampered");

    let failed = wait_for_phase(&download.id, TransferPhase::Failed).await;
    assert_eq!(failed.failure, Some(TransferFailure::Decryption));
    assert!(failed.can_retry);
    assert!(!phases(&download.id).contains(&TransferPhase::Completed));
    assert!(!download.destination.exists());
    assert_eq!(download.temporary_files_left(), 0);
}

#[tokio::test]
async fn saving_into_a_missing_folder_fails_as_denied() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let client = media_client(
        test_content(1024),
        Body::Paced {
            chunk: 1024,
            pause: Duration::ZERO,
        },
    )
    .await;
    // A folder that is gone, as a revoked portal grant would look.
    let download = {
        let dir = scratch_dir("denied-missing");
        let id = "download:test-denied-missing".to_owned();
        let destination = dir.join("gone").join("saved.bin");
        let temporary_root = dir.join("temporary");
        let started = track_download(
            id.clone(),
            Arc::new(client),
            owned_room_id!("!room:localhost"),
            Arc::new(DownloadRequest {
                media_source: "{}".to_owned(),
                source: plain_source(),
                destination: destination.clone(),
                file_name: "saved.bin".to_owned(),
                declared_size: None,
                temporary_root: temporary_root.clone(),
            }),
        );
        assert!(started.is_ok());
        Download {
            id,
            destination,
            temporary_root,
            _dir: dir,
        }
    };
    let failed = wait_for_phase(&download.id, TransferPhase::Failed).await;
    assert_eq!(failed.failure, Some(TransferFailure::SaveDenied));
    assert!(!phases(&download.id).contains(&TransferPhase::Completed));
    assert_eq!(download.temporary_files_left(), 0);
}

const UPLOAD_ROOM: &str = "!uploads:localhost";
const SHORT_RETRY_ATTEMPTS: usize = 3;

/// What the upload homeserver was asked to do.
#[derive(Clone, Default)]
struct UploadServer {
    uploads: Arc<AtomicUsize>,
    /// Uploads answered with a 500 before they start succeeding.
    failing_uploads: Arc<AtomicUsize>,
    /// Uploads that hang instead of being answered.
    hanging_uploads: Arc<AtomicUsize>,
    /// Messages answered only after a while, as on a slow connection.
    slow_messages: Arc<AtomicUsize>,
    /// The upload limit it announces, when not the usual one.
    upload_limit: Option<u64>,
}

impl UploadServer {
    async fn client(&self) -> (Client, Requests) {
        let server = self.clone();
        routed_client(UPLOAD_ROOM, move |request_line| {
            if request_line.contains("/media/config") {
                let limit = server.upload_limit.unwrap_or(50_000_000);
                return Some(Route::ok(json!({ "m.upload.size": limit })));
            }
            if request_line.contains("/media/v3/upload") {
                server.uploads.fetch_add(1, Ordering::SeqCst);
                if take_one(&server.hanging_uploads) {
                    return Some(Route {
                        status: "200 OK",
                        body: json!({ "content_uri": "mxc://localhost/never" }).to_string(),
                        delay: Duration::from_secs(600),
                    });
                }
                if take_one(&server.failing_uploads) {
                    return Some(Route {
                        status: "500 Internal Server Error",
                        body: json!({ "errcode": "M_UNKNOWN", "error": "boom" }).to_string(),
                        delay: Duration::ZERO,
                    });
                }
                return Some(Route::ok(
                    json!({ "content_uri": "mxc://localhost/uploaded" }),
                ));
            }
            if request_line.contains("/send/m.room.message/") {
                let delay = if take_one(&server.slow_messages) {
                    Duration::from_millis(500)
                } else {
                    Duration::ZERO
                };
                return Some(Route {
                    delay,
                    ..Route::ok(json!({ "event_id": "$sent" }))
                });
            }
            if request_line.contains("/redact/") {
                return Some(Route::ok(json!({ "event_id": "$redaction" })));
            }
            None
        })
        .await
    }
}

fn take_one(counter: &AtomicUsize) -> bool {
    counter
        .try_update(Ordering::SeqCst, Ordering::SeqCst, |left| {
            left.checked_sub(1)
        })
        .is_ok()
}

fn sent_messages(requests: &Requests) -> Vec<String> {
    requests
        .beyond_sync()
        .into_iter()
        .filter(|line| line.contains("/send/m.room.message/"))
        .collect()
}

/// Sends a pasted image through the room's send queue as the app does, and
/// returns the id of the transfer that follows it.
async fn send_image(client: &Client) -> String {
    let room_id: OwnedRoomId = owned_room_id!("!uploads:localhost");
    let Some(room) = client.get_room(&room_id) else {
        panic!("the upload room is missing");
    };
    match send_test_image(&room, test_content(200 * 1024)).await {
        Ok(Some(id)) => id,
        other => panic!("sending failed: {other:?}"),
    }
}

#[tokio::test]
async fn an_upload_reports_progress_until_its_message_is_sent() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = UploadServer::default();
    let (client, requests) = server.client().await;
    client.send_queue().enable_upload_progress(true);
    let id = send_image(&client).await;

    let done = wait_for_phase(&id, TransferPhase::Completed).await;
    let phases = phases(&id);
    assert_eq!(phases.first(), Some(&TransferPhase::Preparing));
    assert!(phases.contains(&TransferPhase::Uploading), "{phases:?}");
    assert_eq!(phases.last(), Some(&TransferPhase::Completed));
    assert_eq!(done.total_bytes, Some(200 * 1024));
    assert_eq!(sent_messages(&requests).len(), 1);
}

#[tokio::test]
async fn retrying_a_failed_upload_sends_the_message_once() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = UploadServer::default();
    // More than the send queue's own quick retries of a request.
    server
        .failing_uploads
        .store(SHORT_RETRY_ATTEMPTS, Ordering::SeqCst);
    let (client, requests) = server.client().await;
    let id = send_image(&client).await;

    let failed = wait_for_phase(&id, TransferPhase::Failed).await;
    assert_eq!(failed.failure, Some(TransferFailure::Server));
    assert!(failed.retries_automatically);
    assert!(failed.can_retry);
    assert!(sent_messages(&requests).is_empty());

    let retried = retry_transfer(&id).await;
    assert!(retried.is_ok(), "{retried:?}");
    wait_for_phase(&id, TransferPhase::Completed).await;
    // Retrying again once it went out does nothing.
    assert!(retry_transfer(&id).await.is_ok());
    sleep(Duration::from_millis(200)).await;

    let sent = sent_messages(&requests);
    assert_eq!(sent.len(), 1, "{sent:?}");
    let transaction_id = failed.transaction_id.unwrap_or_default();
    assert!(sent[0].contains(&transaction_id), "{sent:?}");
}

#[tokio::test]
async fn a_cancelled_upload_stops_and_is_sent_again_as_one_new_message() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = UploadServer::default();
    server.hanging_uploads.store(1, Ordering::SeqCst);
    let (client, requests) = server.client().await;
    let id = send_image(&client).await;
    let deadline = Instant::now() + Duration::from_secs(10);
    while server.uploads.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
        sleep(Duration::from_millis(10)).await;
    }

    assert!(matches!(cancel_transfer(&id).await, Ok(true)));
    let cancelled = wait_for_phase(&id, TransferPhase::Cancelled).await;
    assert!(cancelled.can_retry);
    assert!(history(&id).last().is_some_and(|data| data.can_retry));
    sleep(Duration::from_millis(200)).await;
    assert!(sent_messages(&requests).is_empty());

    let first_transaction: OwnedTransactionId =
        cancelled.transaction_id.clone().unwrap_or_default().into();
    let retried = retry_transfer(&id).await;
    assert!(retried.is_ok(), "{retried:?}");
    assert!(snapshot(&id).is_none(), "the cancelled upload is replaced");

    let deadline = Instant::now() + Duration::from_secs(10);
    while sent_messages(&requests).is_empty() && Instant::now() < deadline {
        sleep(Duration::from_millis(10)).await;
    }
    sleep(Duration::from_millis(200)).await;
    let sent = sent_messages(&requests);
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert!(!sent[0].contains(first_transaction.as_str()));
    assert!(snapshot(&upload_id(&first_transaction)).is_none());
}

/// Megabytes as a file, next to nothing once compressed.
fn uncompressed_photo(side: u32) -> Vec<u8> {
    let gradient = RgbImage::from_fn(side, side, |x, y| Rgb([(x / 4) as u8, (y / 4) as u8, 128]));
    let mut bytes = Vec::new();
    gradient
        .write_to(&mut Cursor::new(&mut bytes), ImageFormat::Bmp)
        .unwrap_or_else(|error| unreachable!("in-memory encoding failed: {error}"));
    bytes
}

fn upload_room(client: &Client) -> Room {
    let room_id: OwnedRoomId = owned_room_id!("!uploads:localhost");
    match client.get_room(&room_id) {
        Some(room) => room,
        None => panic!("the upload room is missing"),
    }
}

#[tokio::test]
async fn a_photo_over_the_upload_limit_goes_out_once_compressed_below_it() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = UploadServer {
        upload_limit: Some(500_000),
        ..UploadServer::default()
    };
    let (client, requests) = server.client().await;
    let photo = uncompressed_photo(1000);
    assert!(photo.len() > 500_000);

    let id = match send_test_photo(&upload_room(&client), photo).await {
        Ok(Some(id)) => id,
        other => panic!("sending failed: {other:?}"),
    };

    wait_for_phase(&id, TransferPhase::Completed).await;
    assert_eq!(server.uploads.load(Ordering::SeqCst), 1);
    assert_eq!(sent_messages(&requests).len(), 1);
}

#[tokio::test]
async fn a_photo_still_over_the_upload_limit_once_compressed_is_not_queued() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = UploadServer {
        upload_limit: Some(1_000),
        ..UploadServer::default()
    };
    let (client, _requests) = server.client().await;

    // Small enough to need no thumbnail, which would be refused in its place.
    let sent = send_test_photo(&upload_room(&client), uncompressed_photo(800)).await;

    assert_eq!(
        sent.err().map(|error| error.code),
        Some(ErrorCode::TooLarge)
    );
    assert_eq!(server.uploads.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn a_sent_upload_lets_go_of_its_copy_at_once() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (client, _requests) = UploadServer::default().client().await;
    let id = send_image(&client).await;
    assert!(holds_recipe(&id));

    wait_for_phase(&id, TransferPhase::Completed).await;

    assert!(!holds_recipe(&id));
}

#[tokio::test]
async fn over_the_budget_the_oldest_cancelled_upload_cannot_start_over() {
    const ONE_COPY: u64 = 200 * 1024;
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = UploadServer::default();
    server.hanging_uploads.store(1, Ordering::SeqCst);
    let (client, _requests) = server.client().await;
    let oldest = send_image(&client).await;
    let newest = send_image(&client).await;
    assert!(matches!(cancel_transfer(&newest).await, Ok(true)));
    assert!(matches!(cancel_transfer(&oldest).await, Ok(true)));
    wait_for_phase(&oldest, TransferPhase::Cancelled).await;
    wait_for_phase(&newest, TransferPhase::Cancelled).await;

    trim_retry_copies_to(ONE_COPY);

    assert!(!holds_recipe(&oldest));
    assert!(snapshot(&oldest).is_some_and(|data| !data.can_retry));
    assert!(history(&oldest).last().is_some_and(|data| !data.can_retry));
    assert!(holds_recipe(&newest));
    assert!(snapshot(&newest).is_some_and(|data| data.can_retry));
}

/// A BMP of one white pixel, whose bytes all pass as text for the routes.
fn one_pixel_bmp() -> String {
    const HEADERS_LENGTH: u8 = 54;
    let mut bytes = vec![0u8; usize::from(HEADERS_LENGTH)];
    bytes[..2].copy_from_slice(b"BM");
    bytes[2] = HEADERS_LENGTH + 4;
    bytes[10] = HEADERS_LENGTH;
    bytes[14] = 40;
    bytes[18] = 1;
    bytes[22] = 1;
    bytes[26] = 1;
    bytes[28] = 24;
    bytes.extend([0x7F, 0x7F, 0x7F, 0]);
    String::from_utf8_lossy(&bytes).into_owned()
}

fn file_request(uri: &str) -> MediaRequestParameters {
    MediaRequestParameters {
        source: MediaSource::Plain(uri.into()),
        format: MediaFormat::File,
    }
}

#[tokio::test]
async fn a_broken_attached_thumbnail_gives_way_to_the_original() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (client, _requests) = routed_client(UPLOAD_ROOM, move |request_line| {
        let body = if request_line.contains("/download/localhost/broken") {
            "not an image".to_owned()
        } else if request_line.contains("/download/localhost/fine") {
            one_pixel_bmp()
        } else {
            return None;
        };
        Some(Route {
            status: "200 OK",
            body,
            delay: Duration::ZERO,
        })
    })
    .await;
    let requests = vec![
        ("event thumbnail", file_request("mxc://localhost/broken")),
        ("original image", file_request("mxc://localhost/fine")),
    ];

    let copy = first_usable_copy(&client.media(), requests, false, false).await;

    assert_eq!(copy.ok(), Some(one_pixel_bmp().into_bytes()));
}

/// Once the message itself is on its way, the cancel can only redact it after
/// it arrives, so sending it again would post it twice.
#[tokio::test]
async fn cancelling_while_the_message_is_sent_redacts_it_instead_of_offering_a_resend() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = UploadServer::default();
    server.slow_messages.store(1, Ordering::SeqCst);
    let (client, requests) = server.client().await;
    let id = send_image(&client).await;
    let deadline = Instant::now() + Duration::from_secs(10);
    while sent_messages(&requests).is_empty() && Instant::now() < deadline {
        sleep(Duration::from_millis(5)).await;
    }
    assert_eq!(sent_messages(&requests).len(), 1);

    assert!(matches!(cancel_transfer(&id).await, Ok(true)));
    let cancelled = wait_for_phase(&id, TransferPhase::Cancelled).await;
    assert!(!cancelled.can_retry);
    assert!(
        history(&id)
            .iter()
            .all(|data| data.phase != TransferPhase::Cancelled || !data.can_retry),
        "Dart was offered a resend"
    );
    assert!(retry_transfer(&id).await.is_err());

    let deadline = Instant::now() + Duration::from_secs(10);
    while redactions(&requests).is_empty() && Instant::now() < deadline {
        sleep(Duration::from_millis(10)).await;
    }
    sleep(Duration::from_millis(200)).await;
    assert_eq!(sent_messages(&requests).len(), 1);
    assert_eq!(redactions(&requests).len(), 1);
}

fn redactions(requests: &Requests) -> Vec<String> {
    requests
        .beyond_sync()
        .into_iter()
        .filter(|line| line.contains("/redact/"))
        .collect()
}

/// The app deletes a recording once it is queued; a retry still has it.
#[tokio::test]
async fn a_cancelled_voice_message_is_sent_again_after_its_recording_is_deleted() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = UploadServer::default();
    server.hanging_uploads.store(1, Ordering::SeqCst);
    let (client, requests) = server.client().await;
    let Some(room) = client.get_room(&owned_room_id!("!uploads:localhost")) else {
        panic!("the upload room is missing");
    };
    let recording_dir = scratch_dir("voice");
    let recording = recording_dir.join("voice.ogg");
    if let Err(error) = std::fs::write(&recording, test_content(32 * 1024)) {
        panic!("writing the recording failed: {error:?}");
    }
    let id = match send_test_voice(&room, recording.clone()).await {
        Ok(Some(id)) => id,
        other => panic!("sending failed: {other:?}"),
    };
    let _ = std::fs::remove_file(&recording);
    let deadline = Instant::now() + Duration::from_secs(10);
    while server.uploads.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
        sleep(Duration::from_millis(10)).await;
    }

    assert!(matches!(cancel_transfer(&id).await, Ok(true)));
    assert!(
        wait_for_phase(&id, TransferPhase::Cancelled)
            .await
            .can_retry
    );
    let retried = retry_transfer(&id).await;
    assert!(retried.is_ok(), "{retried:?}");

    let deadline = Instant::now() + Duration::from_secs(10);
    while sent_messages(&requests).is_empty() && Instant::now() < deadline {
        sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(sent_messages(&requests).len(), 1);
}

/// Every file below `folder`, in the folder of each device.
fn cached_files(folder: &std::path::Path) -> Vec<PathBuf> {
    std::fs::read_dir(folder)
        .into_iter()
        .flatten()
        .flatten()
        .flat_map(|device| std::fs::read_dir(device.path()).into_iter().flatten())
        .flatten()
        .map(|entry| entry.path())
        .collect()
}

fn cache_request(source: MediaSource, root: PathBuf) -> CacheRequest<'static> {
    CacheRequest {
        source,
        declared_size: None,
        root,
        file_name: Some("clip.mp4"),
        mime_type: Some("video/mp4"),
        session: None,
        port: None,
        budget: 1024 * 1024 * 1024,
        size_limit: None,
    }
}

#[tokio::test]
async fn encrypted_media_is_cached_decrypted_and_served_from_the_cache_afterwards() {
    let content = test_content(200 * 1024);
    let (ciphertext, source) = encrypted(&content);
    let client = Arc::new(
        media_client(
            ciphertext,
            Body::Paced {
                chunk: 32 * 1024,
                pause: Duration::from_millis(1),
            },
        )
        .await,
    );
    let dir = scratch_dir("cache");

    let first = cached_file(
        client.clone(),
        cache_request(source.clone(), dir.join("cache")),
        |_, _| {},
    )
    .await;
    let path = match first {
        Ok(file) => file.path,
        Err(error) => panic!("caching failed: {error:?}"),
    };
    assert_eq!(path.extension().and_then(|ext| ext.to_str()), Some("mp4"));
    assert_eq!(std::fs::read(&path).ok(), Some(content.clone()));
    assert_eq!(cached_files(&dir.join("cache")), vec![path.clone()]);

    let offline = Arc::new(
        match Client::builder()
            .homeserver_url("http://127.0.0.1:9")
            .server_versions([matrix_sdk::ruma::api::MatrixVersion::V1_11])
            .build()
            .await
        {
            Ok(client) => client,
            Err(error) => panic!("building the client failed: {error:?}"),
        },
    );
    let session = MatrixSession {
        meta: SessionMeta {
            user_id: owned_user_id!("@me:localhost"),
            device_id: "DEVICE".into(),
        },
        tokens: SessionTokens {
            access_token: "token".to_owned(),
            refresh_token: None,
        },
    };
    if let Err(error) = offline.restore_session(session).await {
        panic!("restoring the session failed: {error:?}");
    }
    let again = cached_file(offline, cache_request(source, dir.join("cache")), |_, _| {}).await;
    assert_eq!(again.ok().map(|file| file.path), Some(path));
}

#[tokio::test]
async fn concurrent_requests_for_one_file_share_one_download() {
    let content = test_content(256 * 1024);
    let (client, media_requests) = counted_media_client(
        content.clone(),
        Body::Paced {
            chunk: 16 * 1024,
            pause: Duration::from_millis(2),
        },
        "DEVICE",
    )
    .await;
    let client = Arc::new(client);
    let dir = scratch_dir("cache-shared");
    let request = || CacheRequest {
        declared_size: Some(content.len() as u64),
        file_name: Some("voice.ogg"),
        mime_type: None,
        ..cache_request(plain_source(), dir.join("cache"))
    };
    let reports = Arc::new(AtomicUsize::new(0));
    let counted = {
        let reports = reports.clone();
        move |_, _| {
            reports.fetch_add(1, Ordering::Relaxed);
        }
    };
    let (first, second) = tokio::join!(
        cached_file(client.clone(), request(), counted),
        cached_file(client.clone(), request(), |_, _| {}),
    );
    let (Ok(first), Ok(second)) = (first, second) else {
        panic!("caching failed");
    };
    assert_eq!(first.path, second.path);
    assert_ne!(first.lease, second.lease, "each caller holds its own lease");
    assert_eq!(std::fs::read(&first.path).ok(), Some(content));
    assert!(reports.load(Ordering::Relaxed) > 0);
    assert_eq!(media_requests.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn a_copy_handed_out_stays_cached_until_its_lease_is_released() {
    let content = test_content(16 * 1024);
    let (client, _) = counted_media_client(
        content.clone(),
        Body::Paced {
            chunk: 16 * 1024,
            pause: Duration::from_millis(1),
        },
        "DEVICE",
    )
    .await;
    let client = Arc::new(client);
    let dir = scratch_dir("cache-leased");
    let root = dir.join("cache");
    let fetch = async |name: &str| -> CachedFile {
        let request = CacheRequest {
            budget: content.len() as u64,
            ..cache_request(
                MediaSource::Plain(format!("mxc://localhost/{name}").into()),
                root.clone(),
            )
        };
        match cached_file(client.clone(), request, |_, _| {}).await {
            Ok(file) => file,
            Err(error) => panic!("caching {name} failed: {error:?}"),
        }
    };

    let playing = fetch("playing").await;
    let next = fetch("next").await;
    assert!(
        playing.path.exists(),
        "the cache outgrew its budget, but the copy is leased"
    );

    release_media_file(playing.lease);
    let last = fetch("last").await;
    assert!(!playing.path.exists(), "a released copy is evicted");
    assert!(next.path.exists() && last.path.exists());
}

#[tokio::test]
async fn a_download_that_outlives_its_session_leaves_nothing_for_the_next() {
    let content = test_content(512 * 1024);
    let paced = Body::Paced {
        chunk: 16 * 1024,
        pause: Duration::from_millis(5),
    };
    let (old_client, _) = counted_media_client(content.clone(), paced, "OLD").await;
    let (new_client, _) = counted_media_client(content.clone(), paced, "NEW").await;
    let dir = scratch_dir("cache-session");
    let root = dir.join("cache");
    let session = current_session();

    let progressed = Arc::new(tokio::sync::Notify::new());
    let mut downloading = tokio::spawn({
        let (root, progressed) = (root.clone(), progressed.clone());
        async move {
            cached_file(
                Arc::new(old_client),
                CacheRequest {
                    session: Some(session),
                    ..cache_request(plain_source(), root)
                },
                move |transferred, _| {
                    if transferred > 0 {
                        progressed.notify_one();
                    }
                },
            )
            .await
        }
    });
    // Other tests replace the session too, which may end it before it got
    // anywhere.
    let ended_early = tokio::time::timeout(Duration::from_secs(20), async {
        tokio::select! {
            _ = progressed.notified() => None,
            result = &mut downloading => Some(result),
        }
    })
    .await
    .unwrap_or_else(|_| panic!("the download never progressed"));
    replace_session_for_tests();
    let new_path = match cached_file(
        Arc::new(new_client),
        cache_request(plain_source(), root.clone()),
        |_, _| {},
    )
    .await
    {
        Ok(file) => file.path,
        Err(error) => panic!("caching for the new session failed: {error:?}"),
    };

    let finished = match ended_early {
        Some(result) => result,
        None => downloading.await,
    };
    match finished {
        Ok(Err(error)) => assert_eq!(error.code, ErrorCode::SessionEnded),
        Ok(Ok(path)) => panic!("the ended session's download landed at {path:?}"),
        Err(error) => panic!("the download panicked: {error:?}"),
    }
    let new_folder = new_path.parent().map(PathBuf::from).unwrap_or_default();
    let in_new_folder = std::fs::read_dir(&new_folder)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .collect::<Vec<_>>();
    assert_eq!(in_new_folder, vec![new_path.clone()]);
    assert_eq!(
        cached_files(&root),
        vec![new_path],
        "the old session's copy stays out of every cache folder"
    );
}

#[tokio::test]
async fn a_file_larger_than_the_cache_is_not_cached() {
    let content = test_content(64 * 1024);
    let (client, media_requests) = counted_media_client(
        content.clone(),
        Body::Unsized {
            chunk: 8 * 1024,
            pause: Duration::from_millis(1),
        },
        "DEVICE",
    )
    .await;
    let client = Arc::new(client);
    let dir = scratch_dir("cache-too-large");
    let small = |declared_size| CacheRequest {
        declared_size,
        budget: 16 * 1024,
        ..cache_request(plain_source(), dir.join("cache"))
    };

    let declared = cached_file(client.clone(), small(Some(content.len() as u64)), |_, _| {}).await;
    assert_eq!(
        declared.err().map(|error| error.code),
        Some(ErrorCode::TooLarge)
    );
    assert_eq!(
        media_requests.load(Ordering::SeqCst),
        0,
        "nothing was fetched"
    );

    let undeclared = cached_file(client, small(None), |_, _| {}).await;
    assert_eq!(
        undeclared.err().map(|error| error.code),
        Some(ErrorCode::TooLarge)
    );
    assert!(cached_files(&dir.join("cache")).is_empty());
}

#[tokio::test]
async fn a_size_limit_stops_a_download_whatever_its_sender_declared() {
    let content = test_content(64 * 1024);
    for body in [
        Body::Paced {
            chunk: 8 * 1024,
            pause: Duration::from_millis(1),
        },
        Body::Unsized {
            chunk: 8 * 1024,
            pause: Duration::from_millis(1),
        },
    ] {
        let sized = matches!(body, Body::Paced { .. });
        let client = Arc::new(media_client(content.clone(), body).await);
        let dir = scratch_dir(if sized {
            "cache-limit-sized"
        } else {
            "cache-limit-unsized"
        });
        let limited = || CacheRequest {
            declared_size: Some(1024),
            size_limit: Some(16 * 1024),
            ..cache_request(plain_source(), dir.join("cache"))
        };
        let largest = Arc::new(AtomicU64::new(0));
        let seen = largest.clone();

        let stopped = cached_file(client.clone(), limited(), move |transferred, _| {
            seen.fetch_max(transferred, Ordering::SeqCst);
        })
        .await;
        assert_eq!(
            stopped.err().map(|error| error.code),
            Some(ErrorCode::TooLarge)
        );
        assert!(cached_files(&dir.join("cache")).is_empty());
        if sized {
            assert_eq!(
                largest.load(Ordering::SeqCst),
                0,
                "a body known to be too large is refused before any of it arrives"
            );
        }

        let unlimited = cached_file(
            client,
            CacheRequest {
                size_limit: None,
                ..limited()
            },
            |_, _| {},
        )
        .await
        .unwrap_or_else(|error| panic!("a request without the limit should succeed: {error}"));
        release_media_file(unlimited.lease);
        assert_eq!(std::fs::read(&unlimited.path).ok(), Some(content.clone()));
    }
}

const REFRESHED_TOKEN: &str = "refreshed";

fn matrix_error(status: &'static str, error: serde_json::Value) -> Route {
    Route {
        status,
        body: error.to_string(),
        delay: Duration::ZERO,
    }
}

fn unknown_token() -> Route {
    matrix_error(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "expired", "soft_logout": true }),
    )
}

/// A client whose homeserver rejects its first access token as expired,
/// answers a token refresh with `refresh`, and serves `content` to requests
/// made with the refreshed token.
async fn expiring_token_client(
    content: &'static str,
    refresh: impl Fn() -> Route + Send + Sync + 'static,
) -> (Client, Requests) {
    refreshing_client("!expiring:localhost", move |line, access_token| {
        if line.starts_with("POST") && line.contains("/refresh") {
            Some(refresh())
        } else if line.contains("/media/download") {
            Some(if access_token == Some(REFRESHED_TOKEN) {
                Route {
                    status: "200 OK",
                    body: content.to_owned(),
                    delay: Duration::ZERO,
                }
            } else {
                unknown_token()
            })
        } else {
            None
        }
    })
    .await
}

fn refreshed() -> Route {
    Route {
        delay: Duration::from_millis(100),
        ..Route::ok(json!({ "access_token": REFRESHED_TOKEN, "refresh_token": "refresh2" }))
    }
}

fn requests_to(requests: &Requests, fragment: &str) -> usize {
    requests
        .beyond_sync()
        .iter()
        .filter(|line| line.contains(fragment))
        .count()
}

async fn fetch_to(client: &Client, path: &std::path::Path) -> Result<(), DownloadError> {
    fetch(client, &plain_source(), None, path, |_| Ok(())).await
}

fn failure_of(fetched: Result<(), DownloadError>) -> Option<TransferFailure> {
    match fetched {
        Ok(()) => None,
        Err(DownloadError::Failed(error)) => Some(error.failure),
        Err(DownloadError::Stopped) => panic!("the download stopped"),
    }
}

#[tokio::test]
async fn an_expired_access_token_is_refreshed_and_the_download_sent_again() {
    let (client, requests) = expiring_token_client("media", refreshed).await;
    let dir = scratch_dir("token-refresh");
    let path = dir.join("download");

    assert_eq!(failure_of(fetch_to(&client, &path).await), None);

    assert_eq!(
        std::fs::read_to_string(&path).ok().as_deref(),
        Some("media")
    );
    assert_eq!(client.access_token().as_deref(), Some(REFRESHED_TOKEN));
    assert_eq!(requests_to(&requests, "/refresh"), 1);
    assert_eq!(requests_to(&requests, "/media/download"), 2);
}

#[tokio::test]
async fn concurrent_downloads_rejected_together_refresh_the_token_once() {
    let (client, requests) = expiring_token_client("media", refreshed).await;
    let dir = scratch_dir("token-refresh-concurrent");
    let paths: Vec<_> = (0..3)
        .map(|index| dir.join(format!("download-{index}")))
        .collect();

    let fetched =
        futures_util::future::join_all(paths.iter().map(|path| fetch_to(&client, path))).await;

    for (fetched, path) in fetched.into_iter().zip(&paths) {
        assert_eq!(failure_of(fetched), None);
        assert_eq!(std::fs::read_to_string(path).ok().as_deref(), Some("media"));
    }
    assert_eq!(requests_to(&requests, "/refresh"), 1);
}

#[tokio::test]
async fn a_rejection_arriving_after_another_refresh_does_not_refresh_again() {
    // The stale token's rejection is held back until the refresh below has
    // finished, so the download only learns of it after the token changed.
    let (client, requests) = refreshing_client("!expiring:localhost", |line, access_token| {
        if line.starts_with("POST") && line.contains("/refresh") {
            Some(Route::ok(
                json!({ "access_token": REFRESHED_TOKEN, "refresh_token": "refresh2" }),
            ))
        } else if line.contains("/media/download") {
            Some(if access_token == Some(REFRESHED_TOKEN) {
                Route {
                    status: "200 OK",
                    body: "media".to_owned(),
                    delay: Duration::ZERO,
                }
            } else {
                Route {
                    delay: Duration::from_secs(1),
                    ..unknown_token()
                }
            })
        } else {
            None
        }
    })
    .await;
    let dir = scratch_dir("token-refreshed-meanwhile");
    let path = dir.join("download");

    let download = fetch_to(&client, &path);
    let refresh = async {
        while requests_to(&requests, "/media/download") == 0 {
            tokio::task::yield_now().await;
        }
        client.refresh_access_token().await
    };
    let (fetched, refreshed) = tokio::join!(download, refresh);

    assert!(refreshed.is_ok());
    assert_eq!(failure_of(fetched), None);
    assert_eq!(requests_to(&requests, "/refresh"), 1);
    assert_eq!(requests_to(&requests, "/media/download"), 2);
}

#[tokio::test]
async fn a_401_without_a_matrix_error_is_no_sign_out() {
    let (client, requests) = refreshing_client("!expiring:localhost", |line, _| {
        line.contains("/media/download").then(|| Route {
            status: "401 Unauthorized",
            body: "<html>proxy login</html>".to_owned(),
            delay: Duration::ZERO,
        })
    })
    .await;
    let dir = scratch_dir("token-401-unparsable");

    let fetched = fetch_to(&client, &dir.join("download")).await;

    assert_eq!(failure_of(fetched), Some(TransferFailure::Server));
    assert_eq!(requests_to(&requests, "/refresh"), 0);
}

#[tokio::test]
async fn a_rejected_refresh_fails_the_download_as_signed_out() {
    let (client, requests) = expiring_token_client("media", || {
        matrix_error(
            "401 Unauthorized",
            json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "refresh token revoked" }),
        )
    })
    .await;
    let dir = scratch_dir("token-refresh-rejected");

    let fetched = fetch_to(&client, &dir.join("download")).await;

    assert_eq!(failure_of(fetched), Some(TransferFailure::SignedOut));
    assert_eq!(requests_to(&requests, "/media/download"), 1);
}

/// Only a revoked refresh token ends the session; the SDK retries server
/// errors itself, so a plain rejection stands in for the other failures.
#[tokio::test]
async fn a_refresh_failing_for_another_reason_keeps_the_session() {
    let (client, _) = expiring_token_client("media", || {
        matrix_error(
            "400 Bad Request",
            json!({ "errcode": "M_UNKNOWN", "error": "try again" }),
        )
    })
    .await;
    let dir = scratch_dir("token-refresh-other-error");

    let fetched = fetch_to(&client, &dir.join("download")).await;

    assert_eq!(failure_of(fetched), Some(TransferFailure::Invalid));
}

#[tokio::test]
async fn a_missing_token_fails_as_signed_out_without_a_refresh() {
    let (client, requests) = refreshing_client("!missing:localhost", |line, _| {
        line.contains("/media/download").then(|| {
            matrix_error(
                "401 Unauthorized",
                json!({ "errcode": "M_MISSING_TOKEN", "error": "no token" }),
            )
        })
    })
    .await;
    let dir = scratch_dir("token-missing");

    let fetched = fetch_to(&client, &dir.join("download")).await;

    assert_eq!(failure_of(fetched), Some(TransferFailure::SignedOut));
    assert_eq!(requests_to(&requests, "/refresh"), 0);
}

#[tokio::test]
async fn a_cached_media_file_whose_session_is_gone_fails_as_session_ended() {
    let (client, _) = expiring_token_client("media", || {
        matrix_error(
            "401 Unauthorized",
            json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "refresh token revoked" }),
        )
    })
    .await;
    let dir = scratch_dir("cache-token-refresh-rejected");

    let cached = cached_file(
        Arc::new(client),
        cache_request(plain_source(), dir.join("cache")),
        |_, _| {},
    )
    .await;

    assert_eq!(
        cached.err().map(|error| error.code),
        Some(ErrorCode::SessionEnded)
    );
}
