//! Uploads as the send queue runs them, against a media repository that takes
//! the body a chunk at a time.

use super::{
    super::{
        Destination, FileAttachment, KeepMetadata, VideoAttachment, VideoThumbnailFile, fetch,
        outbox::LARGE_FILE_BYTES,
        test_server::{Content, Rig, file_sha256},
    },
    *,
};
use ruma::{owned_room_id, room_id};
use sha2::{Digest, Sha256};
use std::path::Path;

fn destination() -> Destination {
    Destination {
        room_id: owned_room_id!("!room:localhost"),
        message_transaction: TransactionId::new(),
    }
}

fn write(path: &Path, bytes: &[u8]) {
    if let Err(error) = std::fs::write(path, bytes) {
        panic!("{path:?}: {error}");
    }
}

fn attachment(path: &Path, size: u64) -> FileAttachment {
    FileAttachment {
        file_name: "report.bin".to_owned(),
        mime_type: "application/x-report".to_owned(),
        path: path.to_owned(),
        size,
        caption: None,
        is_temporary: false,
    }
}

async fn staged(rig: &Rig, bytes: &[u8]) -> Recipe {
    let path = rig.path("picked");
    write(&path, bytes);
    let file = attachment(&path, bytes.len() as u64);
    match rig.media.stage_file(destination(), file, json!({})).await {
        Ok(recipe) => recipe,
        Err(error) => panic!("{error:?}"),
    }
}

/// A file too large to be copied, sparse so that it costs nothing to make.
async fn staged_large(rig: &Rig, name: &str) -> Recipe {
    let path = rig.path(name);
    let created = File::create(&path).and_then(|file| file.set_len(LARGE_FILE_BYTES));
    assert!(created.is_ok(), "{created:?}");
    let file = attachment(&path, LARGE_FILE_BYTES);
    match rig.media.stage_file(destination(), file, json!({})).await {
        Ok(recipe) => recipe,
        Err(error) => panic!("{error:?}"),
    }
}

async fn upload(rig: &Rig, recipe: &Recipe) -> Result<Value, UploadError> {
    rig.media
        .upload(room_id!("!room:localhost"), &recipe.row_content())
        .await
}

async fn uploaded(rig: &Rig, recipe: &Recipe) -> Value {
    match upload(rig, recipe).await {
        Ok(fields) => fields,
        Err(UploadError::Net(error)) => panic!("{error}"),
        Err(UploadError::Failed(failure)) => panic!("{failure:?}"),
    }
}

fn failure_of(answer: Result<Value, UploadError>) -> SendFailure {
    match answer {
        Err(UploadError::Failed(failure)) => failure,
        Err(UploadError::Net(error)) => panic!("{error}"),
        Ok(fields) => panic!("{fields}"),
    }
}

fn transfer_of(rig: &Rig, recipe: &Recipe) -> meteor_dto::TransferData {
    let id = upload_id(&recipe.message_transaction);
    match rig.media.inner.transfers.snapshot(&id) {
        Some(data) => data,
        None => panic!("no transfer"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_file_reaches_the_server_with_its_type_and_the_message_its_address() {
    let rig = Rig::start("upload-plain").await;
    let recipe = staged(&rig, b"the report").await;

    let fields = uploaded(&rig, &recipe).await;

    let uploads = rig.server.uploads();
    assert_eq!(uploads.len(), 1);
    assert_eq!(uploads[0].content_type, "application/x-report");
    assert_eq!(uploads[0].sha256, Sha256::digest(b"the report").to_vec());
    assert_eq!(fields, json!({ "url": "mxc://localhost/uploaded1" }));
    assert_eq!(transfer_of(&rig, &recipe).phase, TransferPhase::Sending);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_room_gets_ciphertext_that_nothing_but_the_message_opens() {
    let rig = Rig::start("upload-encrypted").await;
    rig.server.set_room_encrypted();
    rig.server.keep_uploads_in(&rig.dir);
    let recipe = staged(&rig, b"the report").await;

    let fields = uploaded(&rig, &recipe).await;

    let uploads = rig.server.uploads();
    assert_eq!(uploads[0].content_type, "application/octet-stream");
    assert_ne!(uploads[0].sha256, Sha256::digest(b"the report").to_vec());
    assert_eq!(fields["url"], Value::Null);
    let file: EncryptedFile = match serde_json::from_value(fields["file"].clone()) {
        Ok(file) => file,
        Err(error) => panic!("{error}"),
    };
    assert_eq!(file.url.as_str(), "mxc://localhost/uploaded1");
    let output = rig.path("opened");
    let opened = fetch::decrypt(&rig.path("uploaded1"), &output, file.into(), |_| Ok(()));
    assert!(opened.is_ok());
    assert_eq!(
        std::fs::read(output).ok().as_deref(),
        Some(&b"the report"[..])
    );
}

/// See the same test of downloads for the limit.
#[cfg(target_os = "linux")]
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_large_encrypted_upload_passes_through_memory_a_chunk_at_a_time() {
    use super::super::heap_peak::{peak_growth, start_measuring};
    const LARGE: usize = 64 * 1024 * 1024;
    const MOST_IT_MAY_ADD: usize = LARGE / 8;

    let rig = Rig::start("upload-large").await;
    rig.server.set_room_encrypted();
    rig.server.keep_uploads_in(&rig.dir);
    let picked = rig.path("picked");
    super::super::test_server::write_pattern_file(&picked, LARGE);
    let file = attachment(&picked, LARGE as u64);
    let recipe = match rig.media.stage_file(destination(), file, json!({})).await {
        Ok(recipe) => recipe,
        Err(error) => panic!("{error:?}"),
    };
    assert!(recipe.source.is_some(), "a large file stays where it is");

    let start = start_measuring();
    let fields = uploaded(&rig, &recipe).await;
    let added = peak_growth(start);

    assert!(added < MOST_IT_MAY_ADD, "the heap grew by {added} bytes");
    println!("the heap grew by {added} bytes for a {LARGE} byte file");
    let file: EncryptedFile = match serde_json::from_value(fields["file"].clone()) {
        Ok(file) => file,
        Err(error) => panic!("{error}"),
    };
    let output = rig.path("opened");
    let opened = fetch::decrypt(&rig.path("uploaded1"), &output, file.into(), |_| Ok(()));
    assert!(opened.is_ok());
    assert_eq!(file_sha256(&output), file_sha256(&picked));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_body_that_gets_turned_away_is_read_again_until_it_arrives() {
    let rig = Rig::start("upload-retry").await;
    let recipe = staged(&rig, b"the report").await;
    let limited = json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "wait", "retry_after_ms": 1 });
    rig.server
        .fail_next("/upload", "429 Too Many Requests", limited);
    let down = json!({ "errcode": "M_UNKNOWN", "error": "down" });
    rig.server
        .fail_next("/upload", "503 Service Unavailable", down);

    let fields = uploaded(&rig, &recipe).await;

    assert_eq!(rig.server.count("/upload"), 3);
    let uploads = rig.server.uploads();
    assert_eq!(uploads.len(), 1);
    assert_eq!(uploads[0].sha256, Sha256::digest(b"the report").to_vec());
    assert_eq!(fields, json!({ "url": "mxc://localhost/uploaded1" }));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn stopping_an_upload_hangs_up_and_reads_no_further() {
    let rig = Rig::start("upload-stop").await;
    let recipe = staged_large(&rig, "large").await;
    let held = rig.server.hold_next_upload_at(1024 * 1024);
    let running = {
        let (media, row) = (rig.media.clone(), recipe.row_content());
        tokio::spawn(async move { media.upload(room_id!("!room:localhost"), &row).await })
    };
    held.until_reached().await;

    rig.media
        .stop_upload(&upload_id(&recipe.message_transaction));

    let answer = match running.await {
        Ok(answer) => answer,
        Err(error) => panic!("{error}"),
    };
    assert!(answer.is_err());
    held.until_hung_up().await;
    assert!(rig.server.uploads().is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_file_deleted_before_it_is_read_fails_as_changed() {
    let rig = Rig::start("upload-deleted").await;
    let recipe = staged_large(&rig, "large").await;
    let removed = std::fs::remove_file(rig.path("large"));
    assert!(removed.is_ok());

    assert_eq!(
        failure_of(upload(&rig, &recipe).await),
        SendFailure::FileChanged
    );

    let transfer = transfer_of(&rig, &recipe);
    assert_eq!(transfer.failure, Some(TransferFailure::FileChanged));
    assert!(rig.server.uploads().is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_file_changed_before_it_is_read_fails_as_changed() {
    let rig = Rig::start("upload-changed").await;
    let recipe = staged_large(&rig, "large").await;
    let opened = File::options().write(true).open(rig.path("large"));
    let grown = opened.and_then(|file| file.set_len(LARGE_FILE_BYTES + 1));
    assert!(grown.is_ok());

    assert_eq!(
        failure_of(upload(&rig, &recipe).await),
        SendFailure::FileChanged
    );
    assert!(rig.server.uploads().is_empty());
}

fn read_all(body: &UploadBody) -> (ReadOutcome, Vec<io::Result<Vec<u8>>>) {
    let (chunks, mut received) = mpsc::channel(64);
    let (outcome, mut read) = oneshot::channel();
    read_attempt(body, false, &chunks, outcome);
    drop(chunks);
    let outcome = match read.try_recv() {
        Ok(outcome) => outcome,
        Err(error) => panic!("{error}"),
    };
    let mut heard = Vec::new();
    while let Ok(chunk) = received.try_recv() {
        heard.push(chunk);
    }
    (outcome, heard)
}

fn is_changed(outcome: &ReadOutcome) -> bool {
    matches!(
        outcome,
        Err(ReadFailure::Failed(error)) if error.get_ref().is_some_and(|inner| inner.is::<SourceChanged>())
    )
}

#[test]
fn a_chunk_reaches_the_connection_in_pieces_that_count_as_they_go() {
    let mut pieces = Pieces {
        rest: Bytes::from(vec![7; CHUNK_SIZE + 5]),
        handed_on: 0,
    };
    let mut steps = Vec::new();

    while !pieces.rest.is_empty() {
        let before = pieces.handed_on;
        let piece = pieces.next();
        assert_eq!(pieces.handed_on - before, piece.len() as u64);
        steps.push(piece.len());
    }

    assert_eq!(steps.iter().sum::<usize>(), CHUNK_SIZE + 5);
    assert_eq!(steps.iter().max(), Some(&PIECE_SIZE));
    assert_eq!(steps.last(), Some(&5));
}

#[test]
fn a_file_shorter_than_it_was_ends_the_body_with_an_error() {
    let dir = crate::testing::scratch_dir("upload-short");
    let path = dir.join("file");
    write(&path, b"short");
    let body = UploadBody {
        path,
        size: 10,
        source: None,
        blanks: Vec::new(),
        mime_type: "text/plain".to_owned(),
    };

    let (outcome, chunks) = read_all(&body);

    assert!(is_changed(&outcome), "{outcome:?}");
    assert!(
        chunks.last().is_some_and(Result::is_err),
        "the request must not end well"
    );
}

#[test]
fn a_file_longer_than_it_was_ends_the_body_with_an_error() {
    let dir = crate::testing::scratch_dir("upload-long");
    let path = dir.join("file");
    write(&path, b"longer than it was");
    let body = UploadBody {
        path,
        size: 6,
        source: None,
        blanks: Vec::new(),
        mime_type: "text/plain".to_owned(),
    };

    let (outcome, chunks) = read_all(&body);

    assert!(is_changed(&outcome), "{outcome:?}");
    assert!(chunks.last().is_some_and(Result::is_err));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_encrypted_while_the_file_went_out_gets_it_again_as_ciphertext() {
    let rig = Rig::start("upload-turned").await;
    rig.server.encrypt_room_after_upload();
    let recipe = staged(&rig, b"the report").await;

    let fields = uploaded(&rig, &recipe).await;

    let uploads = rig.server.uploads();
    assert_eq!(uploads.len(), 2);
    assert_eq!(uploads[0].content_type, "application/x-report");
    assert_eq!(uploads[1].content_type, "application/octet-stream");
    assert_eq!(fields["url"], Value::Null);
    assert_eq!(fields["file"]["url"], "mxc://localhost/uploaded2");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_that_cannot_say_whether_it_is_encrypted_gets_nothing() {
    let rig = Rig::start("upload-unknown").await;
    let recipe = staged(&rig, b"the report").await;
    let refused = json!({ "errcode": "M_FORBIDDEN", "error": "no" });
    rig.server
        .fail_next("/m.room.encryption", "403 Forbidden", refused);

    assert!(upload(&rig, &recipe).await.is_err());

    assert_eq!(rig.server.count("/upload"), 0);
}

async fn staged_video(rig: &Rig) -> Recipe {
    let (video, frame) = (rig.path("clip.mp4"), rig.path("frame.png"));
    write(&video, b"not much of a video");
    write(&frame, b"not much of a frame");
    let attachment = VideoAttachment {
        file: attachment(&video, 19),
        width: 640,
        height: 480,
        duration_millis: Some(1000),
        thumbnail: Some(VideoThumbnailFile {
            path: frame,
            mime_type: "image/png".to_owned(),
            width: 64,
            height: 48,
        }),
        keep_metadata: KeepMetadata::Always,
    };
    match rig
        .media
        .stage_video(destination(), attachment, json!({}))
        .await
    {
        Ok(recipe) => recipe,
        Err(error) => panic!("{error:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thumbnail_goes_first_and_the_message_points_at_both() {
    let rig = Rig::start("upload-thumbnail").await;
    let recipe = staged_video(&rig).await;

    let fields = uploaded(&rig, &recipe).await;

    let uploads = rig.server.uploads();
    assert_eq!(uploads[0].content_type, "image/png");
    assert_eq!(uploads[1].content_type, "application/x-report");
    assert_eq!(
        fields,
        json!({
            "url": "mxc://localhost/uploaded2",
            "info": { "thumbnail_url": "mxc://localhost/uploaded1" },
        })
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_thumbnail_takes_the_place_of_the_plain_address() {
    let rig = Rig::start("upload-thumbnail-encrypted").await;
    rig.server.set_room_encrypted();
    let recipe = staged_video(&rig).await;

    let fields = uploaded(&rig, &recipe).await;

    assert_eq!(fields["info"]["thumbnail_url"], Value::Null);
    assert_eq!(
        fields["info"]["thumbnail_file"]["url"],
        "mxc://localhost/uploaded1"
    );
    assert_eq!(fields["file"]["url"], "mxc://localhost/uploaded2");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thumbnail_the_server_refuses_keeps_the_file_from_going_at_all() {
    let rig = Rig::start("upload-thumbnail-refused").await;
    let recipe = staged_video(&rig).await;
    let refused = json!({ "errcode": "M_FORBIDDEN", "error": "no" });
    rig.server.fail_next("/upload", "403 Forbidden", refused);

    assert!(upload(&rig, &recipe).await.is_err());

    assert_eq!(rig.server.count("/upload"), 1);
    assert_eq!(transfer_of(&rig, &recipe).phase, TransferPhase::Failed);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_so_many_large_uploads_run_and_a_waiting_one_stops_at_once() {
    let rig = Rig::start("upload-slots").await;
    let holds: Vec<_> = (0..MAX_CONCURRENT_LARGE_UPLOADS)
        .map(|_| rig.server.hold_next_upload_at(1024 * 1024))
        .collect();
    let mut running = Vec::new();
    for index in 0..MAX_CONCURRENT_LARGE_UPLOADS {
        let recipe = staged_large(&rig, &format!("large{index}")).await;
        let (media, row) = (rig.media.clone(), recipe.row_content());
        running.push(tokio::spawn(async move {
            media.upload(room_id!("!room:localhost"), &row).await
        }));
    }
    for held in &holds {
        held.until_reached().await;
    }

    let waiting = staged_large(&rig, "waiting").await;
    let transfer = upload_id(&waiting.message_transaction);
    let waits = {
        let (media, row) = (rig.media.clone(), waiting.row_content());
        tokio::spawn(async move { media.upload(room_id!("!room:localhost"), &row).await })
    };
    rig.until(&transfer, |_| true).await;
    rig.media.stop_upload(&transfer);
    let answer = match waits.await {
        Ok(answer) => answer,
        Err(error) => panic!("{error}"),
    };

    assert!(answer.is_err());
    assert_eq!(rig.server.count("/upload"), MAX_CONCURRENT_LARGE_UPLOADS);
    for upload in running {
        upload.abort();
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sent_image_comes_back_from_the_cache() {
    let rig = Rig::start("upload-seed").await;
    let mut png = std::io::Cursor::new(Vec::new());
    let picture = image::RgbImage::from_pixel(2, 2, image::Rgb([200, 30, 30]));
    assert!(picture.write_to(&mut png, image::ImageFormat::Png).is_ok());
    let png = png.into_inner();
    let image = super::super::ImageAttachment {
        file_name: "dot.png".to_owned(),
        mime_type: "image/png".to_owned(),
        width: 2,
        height: 2,
        caption: None,
        send_original: true,
        spoiler: None,
    };
    let source = super::super::AttachmentBytes::Memory(png.clone());
    let staged = rig
        .media
        .stage_image(destination(), image, source, json!({}))
        .await;
    let Ok(recipe) = staged else {
        panic!("staging failed");
    };

    let fields = uploaded(&rig, &recipe).await;

    let uri = fields["url"].as_str().unwrap_or_default();
    let shown = rig.media.mxc_image(uri, 0, 0, true, false).await;
    assert!(matches!(shown, Ok(Some(bytes)) if bytes == png));
    assert_eq!(rig.server.count("/download/"), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_is_yet_to_be_uploaded_shows_from_the_outbox() {
    let rig = Rig::start("upload-local").await;
    let recipe = staged(&rig, b"the report").await;
    let url = recipe.message()["url"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    let source = MediaSource::Plain(OwnedMxcUri::from(url));
    rig.server
        .serve("unrelated", Content::bytes(b"no".to_vec()));

    let request = super::super::FileRequest {
        source_json: String::new(),
        source,
        file_name: None,
        mime_type: None,
        declared_size: None,
        size_limit: None,
        port: None,
    };
    let lease = match rig.media.media_file(request).await {
        Ok(lease) => lease,
        Err(error) => panic!("{error:?}"),
    };

    assert_eq!(
        std::fs::read(lease.path).ok().as_deref(),
        Some(&b"the report"[..])
    );
    assert_eq!(rig.server.count("/download/"), 0);
}

fn boxed(kind: &[u8], content: &[u8]) -> Vec<u8> {
    let size = u32::try_from(content.len() + 8).unwrap_or(u32::MAX);
    [&size.to_be_bytes()[..], kind, content].concat()
}

/// Writes a video of `size` bytes, its media all zeros, that says where it was
/// recorded, and answers with the digest of what may leave of it.
fn write_recorded_video(path: &Path, size: u64) -> Vec<u8> {
    let location = boxed(b"\xA9xyz", b"+31.2304+121.4737/");
    let movie = boxed(b"moov", &boxed(b"udta", &location));
    let file_type = boxed(b"ftyp", b"isom");
    let media_size = size - (file_type.len() + movie.len()) as u64;
    let media_header = [&(media_size as u32).to_be_bytes()[..], b"mdat"].concat();
    let head = [&file_type[..], &movie, &media_header].concat();
    write(path, &head);
    let grown = File::options()
        .write(true)
        .open(path)
        .and_then(|file| file.set_len(size));
    assert!(grown.is_ok(), "{grown:?}");

    let mut cleaned_movie = movie.clone();
    cleaned_movie[12..16].copy_from_slice(b"free");
    cleaned_movie[16..].fill(0);
    let mut digest = Sha256::new();
    digest.update(&file_type);
    digest.update(&cleaned_movie);
    digest.update(&media_header);
    let mut left = size - head.len() as u64;
    let zeros = vec![0; 1 << 20];
    while left > 0 {
        let piece = left.min(zeros.len() as u64) as usize;
        digest.update(&zeros[..piece]);
        left -= piece as u64;
    }
    digest.finalize().to_vec()
}

async fn staged_recorded_video(rig: &Rig, size: u64) -> (Recipe, Vec<u8>) {
    let path = rig.path("recorded.mp4");
    let expected = write_recorded_video(&path, size);
    let attachment = VideoAttachment {
        file: FileAttachment {
            mime_type: "video/mp4".to_owned(),
            ..attachment(&path, size)
        },
        width: 640,
        height: 480,
        duration_millis: None,
        thumbnail: None,
        keep_metadata: KeepMetadata::Never,
    };
    match rig
        .media
        .stage_video(destination(), attachment, json!({}))
        .await
    {
        Ok(recipe) => (recipe, expected),
        Err(error) => panic!("{error:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_video_goes_without_the_place_it_was_recorded() {
    let rig = Rig::start("upload-video-metadata").await;
    let (recipe, expected) = staged_recorded_video(&rig, 4096).await;

    uploaded(&rig, &recipe).await;

    let uploads = rig.server.uploads();
    assert_eq!(uploads.len(), 1);
    assert_eq!(uploads[0].sha256, expected);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_large_video_is_cleaned_as_it_is_read_and_stays_as_it_was() {
    let rig = Rig::start("upload-large-video-metadata").await;
    let (recipe, expected) = staged_recorded_video(&rig, LARGE_FILE_BYTES).await;
    let original = file_sha256(&rig.path("recorded.mp4"));
    assert!(recipe.source.is_some(), "a large video is read where it is");

    uploaded(&rig, &recipe).await;

    assert_eq!(rig.server.uploads()[0].sha256, expected);
    assert_eq!(file_sha256(&rig.path("recorded.mp4")), original);
}
