use super::{
    super::test_server::{BodyEnd, Content, HeldBody, Rig},
    *,
};
use matrix_sdk_crypto::AttachmentEncryptor;
use ruma::{OwnedMxcUri, events::room::EncryptedFile};
use serde_json::json;
use std::{io::Read, path::PathBuf, sync::Arc};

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
    let reparsed = serde_json::to_string(&encrypted_source("mxc://a.b/c_d", KEY_ONE, IV_ONE))
        .ok()
        .and_then(|json| serde_json::from_str::<MediaSource>(&json).ok());
    let Some(reparsed) = reparsed else {
        panic!("the source did not round-trip");
    };
    assert_eq!(
        name_of(&reparsed),
        name_of(&encrypted_source("mxc://a.b/c_d", KEY_ONE, IV_ONE))
    );
}

fn plain(id: &str) -> MediaSource {
    MediaSource::Plain(OwnedMxcUri::from(format!("mxc://localhost/{id}")))
}

fn request(source: MediaSource) -> FileRequest {
    FileRequest {
        source_json: serde_json::to_string(&source).unwrap_or_default(),
        source,
        file_name: Some("clip.mp4".to_owned()),
        mime_type: None,
        declared_size: None,
        size_limit: None,
        port: None,
    }
}

async fn fetched(rig: &Rig, request: FileRequest) -> MediaFileLease {
    match rig.media.media_file(request).await {
        Ok(lease) => lease,
        Err(error) => panic!("{error:?}"),
    }
}

fn read(lease: &MediaFileLease) -> Vec<u8> {
    match std::fs::read(&lease.path) {
        Ok(bytes) => bytes,
        Err(error) => panic!("{}: {error}", lease.path),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn encrypted_media_is_cached_decrypted_and_served_from_the_cache_afterwards() {
    let rig = Rig::start("file-encrypted").await;
    let mut plain_bytes = &b"the plain clip"[..];
    let mut encryptor = AttachmentEncryptor::new(&mut plain_bytes);
    let mut ciphertext = Vec::new();
    if let Err(error) = encryptor.read_to_end(&mut ciphertext) {
        panic!("{error}");
    }
    let keys = encryptor.finish();
    rig.server.serve("clip", Content::bytes(ciphertext));
    let uri = OwnedMxcUri::from("mxc://localhost/clip");
    let file = EncryptedFile::new(uri, keys.encryption_info, keys.hashes);
    let source = MediaSource::Encrypted(Box::new(file));

    let first = fetched(&rig, request(source.clone())).await;
    let second = fetched(&rig, request(source)).await;

    assert_eq!(read(&first), b"the plain clip");
    assert_eq!(first.path, second.path);
    assert!(first.path.ends_with(".mp4"));
    assert_eq!(rig.server.count("/download/"), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_tampered_file_fails_and_leaves_nothing_in_the_cache() {
    let rig = Rig::start("file-tampered").await;
    let mut plain_bytes = &b"the plain clip"[..];
    let mut encryptor = AttachmentEncryptor::new(&mut plain_bytes);
    let mut ciphertext = Vec::new();
    if let Err(error) = encryptor.read_to_end(&mut ciphertext) {
        panic!("{error}");
    }
    let keys = encryptor.finish();
    ciphertext[0] ^= 1;
    rig.server.serve("clip", Content::bytes(ciphertext));
    let uri = OwnedMxcUri::from("mxc://localhost/clip");
    let file = EncryptedFile::new(uri, keys.encryption_info, keys.hashes);

    let answer = rig
        .media
        .media_file(request(MediaSource::Encrypted(Box::new(file))))
        .await;

    assert!(matches!(answer, Err(error) if error.code == ErrorCode::Server));
    let folder = rig.path("media/files");
    let left: Vec<_> = std::fs::read_dir(folder)
        .into_iter()
        .flatten()
        .flatten()
        .collect();
    assert!(left.is_empty(), "{left:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn concurrent_requests_for_one_file_share_one_download() {
    let rig = Rig::start("file-shared").await;
    rig.server.serve("clip", Content::bytes(vec![7u8; 1024]));

    let (first, second) = tokio::join!(
        fetched(&rig, request(plain("clip"))),
        fetched(&rig, request(plain("clip")))
    );

    assert_eq!(first.path, second.path);
    assert_eq!(rig.server.count("/download/"), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_copy_handed_out_stays_cached_until_its_lease_is_released() {
    let rig = Rig::start("file-lease").await;
    rig.server.serve("clip", Content::bytes(vec![7u8; 10]));
    let lease = fetched(&rig, request(plain("clip"))).await;
    let cache = &rig.media.inner.files;
    let path = std::path::PathBuf::from(&lease.path);

    assert!(cache.is_leased(&path));
    rig.media.release_media_file(lease.lease);
    assert!(!cache.is_leased(&path));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_file_larger_than_it_may_be_stops_whatever_its_sender_declared() {
    let rig = Rig::start("file-limit").await;
    rig.server.serve("clip", Content::bytes(vec![7u8; 4096]));
    rig.server.send_no_length();
    let mut limited = request(plain("clip"));
    limited.declared_size = Some(10);
    limited.size_limit = Some(100);

    let answer = rig.media.media_file(limited).await;

    assert!(matches!(answer, Err(error) if error.code == ErrorCode::TooLarge));
    assert!(
        !rig.media
            .inner
            .files
            .path_of(&name_of(&plain("clip")))
            .exists()
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_declared_size_over_the_limit_asks_the_server_nothing() {
    let rig = Rig::start("file-declared").await;
    let mut limited = request(plain("clip"));
    limited.declared_size = Some(1000);
    limited.size_limit = Some(100);

    let answer = rig.media.media_file(limited).await;

    assert!(matches!(answer, Err(error) if error.code == ErrorCode::TooLarge));
    assert_eq!(rig.server.count("/download/"), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_download_that_outlives_its_account_ends_with_it() {
    let rig = Rig::start("file-ended").await;
    let held = Arc::new(HeldBody::default());
    rig.server.serve("clip", Content::bytes(vec![7u8; 4096]));
    rig.server
        .end_next_body("clip", BodyEnd::HoldAt(10, held.clone()));
    let waiting = {
        let media = rig.media.clone();
        let wanted = request(plain("clip"));
        tokio::spawn(async move { media.media_file(wanted).await })
    };
    held.until_reached().await;

    rig.tasks.token().cancel();

    let answer = match waiting.await {
        Ok(answer) => answer,
        Err(error) => panic!("{error}"),
    };
    assert!(matches!(answer, Err(error) if error.code == ErrorCode::SessionEnded));
    held.until_hung_up().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn progress_names_the_source_it_is_for() {
    let rig = Rig::start("file-progress").await;
    rig.server.serve("clip", Content::bytes(vec![7u8; 4096]));
    let wanted = request(plain("clip"));
    let source = wanted.source_json.clone();

    fetched(&rig, wanted).await;

    let heard = rig.progress.lock().unwrap_or_else(PoisonError::into_inner);
    assert!(!heard.is_empty());
    assert!(heard.iter().all(|progress| progress.source == source));
}

fn encrypted(id: &str, plain_bytes: &[u8]) -> (Vec<u8>, MediaSource) {
    let mut reader = plain_bytes;
    let mut encryptor = AttachmentEncryptor::new(&mut reader);
    let mut ciphertext = Vec::new();
    if let Err(error) = encryptor.read_to_end(&mut ciphertext) {
        panic!("{error}");
    }
    let keys = encryptor.finish();
    let uri = OwnedMxcUri::from(format!("mxc://localhost/{id}"));
    let file = EncryptedFile::new(uri, keys.encryption_info, keys.hashes);
    (ciphertext, MediaSource::Encrypted(Box::new(file)))
}

/// Serves `size` bytes under `id` and starts fetching them, which stops
/// after the first ten until the body is released.
async fn held_download(
    rig: &Rig,
    wanted: FileRequest,
    id: &str,
    size: usize,
) -> (
    Arc<HeldBody>,
    tokio::task::JoinHandle<Result<MediaFileLease, HubError>>,
) {
    let held = Arc::new(HeldBody::default());
    rig.server.serve(id, Content::bytes(vec![7u8; size]));
    rig.server
        .end_next_body(id, BodyEnd::Pause(10, held.clone()));
    let media = rig.media.clone();
    let waiting = tokio::spawn(async move { media.media_file(wanted).await });
    held.until_reached().await;
    (held, waiting)
}

async fn finished(
    waiting: tokio::task::JoinHandle<Result<MediaFileLease, HubError>>,
) -> MediaFileLease {
    match waiting.await {
        Ok(Ok(lease)) => lease,
        Ok(Err(error)) => panic!("{error:?}"),
        Err(error) => panic!("{error}"),
    }
}

fn path_of(rig: &Rig, source: &MediaSource) -> PathBuf {
    let name = match cache_name(source, Some("clip.mp4"), None) {
        Some(name) => name,
        None => panic!("no cache name for {source:?}"),
    };
    rig.media.inner.files.path_of(&name)
}

fn unasked(source: MediaSource) -> FileRequest {
    let mut wanted = request(source);
    wanted.size_limit = Some(5000);
    wanted
}

fn bytes_in_cache(rig: &Rig) -> u64 {
    std::fs::read_dir(rig.path("media/files"))
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| entry.metadata().ok())
        .map(|metadata| metadata.len())
        .sum()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_download_nobody_asked_for_is_skipped_when_the_ones_under_way_leave_no_room() {
    let rig = Rig::start("file-no-room").await;
    rig.media.inner.files.set_budget(6000);
    let mut first = request(plain("first"));
    first.declared_size = Some(4096);
    let (held, first) = held_download(&rig, first, "first", 4096).await;
    rig.server.serve("second", Content::bytes(vec![7u8; 4096]));

    let mut declared = unasked(plain("second"));
    declared.declared_size = Some(4096);
    let answer = rig.media.media_file(declared).await;
    assert!(matches!(answer, Err(error) if error.code == ErrorCode::TooLarge));
    assert_eq!(rig.server.count("second"), 0);

    let answer = rig.media.media_file(unasked(plain("second"))).await;
    assert!(matches!(answer, Err(error) if error.code == ErrorCode::TooLarge));
    let second_left = std::fs::read_dir(rig.path("media/files"))
        .into_iter()
        .flatten()
        .flatten()
        .filter(|entry| {
            let name = entry.file_name();
            name.to_string_lossy()
                .starts_with(&name_of(&plain("second")))
        })
        .count();
    assert_eq!(second_left, 0, "the skipped download kept nothing");

    held.release();
    let first = finished(first).await;
    assert_eq!(read(&first).len(), 4096);
    rig.media.release_media_file(first.lease);

    let second = fetched(&rig, unasked(plain("second"))).await;
    assert_eq!(read(&second).len(), 4096);
    assert!(!path_of(&rig, &plain("first")).exists());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_download_the_user_asked_for_goes_on_beyond_the_budget_which_holds_again_after_it() {
    let rig = Rig::start("file-asked-beyond").await;
    rig.media.inner.files.set_budget(6000);
    rig.server.serve("old", Content::bytes(vec![7u8; 3000]));
    let old = fetched(&rig, request(plain("old"))).await;
    rig.media.release_media_file(old.lease);
    let mut first = request(plain("first"));
    first.declared_size = Some(4096);
    let (held, first) = held_download(&rig, first, "first", 4096).await;
    assert!(!std::path::Path::new(&old.path).exists());

    rig.server.serve("second", Content::bytes(vec![7u8; 4096]));
    let second = fetched(&rig, request(plain("second"))).await;
    assert_eq!(read(&second).len(), 4096);
    rig.media.release_media_file(second.lease);

    held.release();
    let first = finished(first).await;
    assert_eq!(read(&first).len(), 4096);
    assert!(
        !std::path::Path::new(&second.path).exists(),
        "the copy nobody reads went once the other landed"
    );
    assert!(bytes_in_cache(&rig) <= 6000);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_download_reserves_its_decrypted_copy_too() {
    let rig = Rig::start("file-no-room-encrypted").await;
    rig.media.inner.files.set_budget(6000);
    let (ciphertext, source) = encrypted("clip", &[7u8; 4096]);
    rig.server.serve("clip", Content::bytes(ciphertext));

    let answer = rig.media.media_file(unasked(source.clone())).await;
    assert!(matches!(answer, Err(error) if error.code == ErrorCode::TooLarge));

    rig.media.inner.files.set_budget(8192);
    let lease = fetched(&rig, unasked(source)).await;
    assert_eq!(read(&lease), [7u8; 4096]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_file_the_user_asked_for_is_fetched_though_it_takes_the_budget_twice() {
    let rig = Rig::start("file-asked-encrypted").await;
    rig.media.inner.files.set_budget(6000);
    rig.server.serve("old", Content::bytes(vec![7u8; 1000]));
    let old = fetched(&rig, request(plain("old"))).await;
    rig.media.release_media_file(old.lease);
    let (ciphertext, source) = encrypted("clip", &[7u8; 4096]);
    rig.server.serve("clip", Content::bytes(ciphertext));

    let lease = fetched(&rig, request(source)).await;

    assert_eq!(read(&lease), [7u8; 4096]);
    assert!(!std::path::Path::new(&old.path).exists());
    assert!(bytes_in_cache(&rig) <= 6000);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn copies_go_before_a_download_writes_what_its_sender_declared() {
    let rig = Rig::start("file-room-declared").await;
    rig.media.inner.files.set_budget(5000);
    rig.server.serve("old", Content::bytes(vec![7u8; 3000]));
    let old = fetched(&rig, request(plain("old"))).await;
    rig.media.release_media_file(old.lease);
    let mut declared = request(plain("new"));
    declared.declared_size = Some(4096);

    let (held, new) = held_download(&rig, declared, "new", 4096).await;

    assert!(!std::path::Path::new(&old.path).exists());
    held.release();
    assert_eq!(read(&finished(new).await).len(), 4096);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn copies_go_once_the_server_says_what_a_download_will_write() {
    let rig = Rig::start("file-room-told").await;
    rig.media.inner.files.set_budget(5000);
    rig.server.serve("old", Content::bytes(vec![7u8; 3000]));
    let old = fetched(&rig, request(plain("old"))).await;
    rig.media.release_media_file(old.lease);

    let (held, new) = held_download(&rig, request(plain("new")), "new", 4096).await;

    while std::path::Path::new(&old.path).exists() {
        tokio::task::yield_now().await;
    }
    held.release();
    assert_eq!(read(&finished(new).await).len(), 4096);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn downloads_nobody_asked_for_wait_for_one_of_two_slots() {
    let rig = Rig::start("file-unasked").await;
    let unasked = |id: &str| unasked(plain(id));
    let (first_held, first) = held_download(&rig, unasked("first"), "first", 4096).await;
    let (second_held, second) = held_download(&rig, unasked("second"), "second", 4096).await;
    rig.server.serve("third", Content::bytes(vec![7u8; 4096]));
    rig.server.serve("asked", Content::bytes(vec![7u8; 4096]));
    let third = {
        let media = rig.media.clone();
        let wanted = unasked("third");
        tokio::spawn(async move { media.media_file(wanted).await })
    };

    let asked = fetched(&rig, request(plain("asked"))).await;
    assert_eq!(read(&asked).len(), 4096);
    assert_eq!(rig.server.count("third"), 0);

    first_held.release();
    assert_eq!(read(&finished(first).await).len(), 4096);
    assert_eq!(read(&finished(third).await).len(), 4096);
    second_held.release();
    assert_eq!(read(&finished(second).await).len(), 4096);
}

/// Writes go to `/dev/full`, which fails them the way a full disk does.
#[cfg(target_os = "linux")]
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_download_the_user_asked_for_fails_as_a_full_disk_when_the_disk_is_full() {
    use crate::crypto::pause;
    use fetch::OPENING_THE_DOWNLOAD;

    let rig = Rig::start("file-disk-full").await;
    rig.server.serve("clip", Content::bytes(vec![7u8; 4096]));
    rig.server.end_next_body("clip", BodyEnd::CutAt(1000));
    assert!(rig.media.media_file(request(plain("clip"))).await.is_err());
    let folder = rig.path("media/files");
    let partial = rig.media.inner.files.partial_path_of(&name_of_clip());
    assert!(partial.is_file(), "the cut download left what it got");

    let opening = pause::arm(OPENING_THE_DOWNLOAD);
    let media = rig.media.clone();
    let waiting = tokio::spawn(async move { media.media_file(request(plain("clip"))).await });
    opening.until_arrived().await;
    let working = std::fs::read_dir(&folder)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .find(|path| path.to_string_lossy().contains("~part."));
    let Some(working) = working else {
        panic!("the download took over nothing");
    };
    assert!(std::fs::remove_file(&working).is_ok());
    assert!(std::os::unix::fs::symlink("/dev/full", &working).is_ok());
    opening.release();

    let answer = match waiting.await {
        Ok(answer) => answer,
        Err(error) => panic!("{error}"),
    };
    assert!(
        matches!(&answer, Err(error) if error.code == ErrorCode::StorageFull),
        "{answer:?}"
    );
}

#[cfg(target_os = "linux")]
fn name_of_clip() -> String {
    match cache_name(&plain("clip"), Some("clip.mp4"), None) {
        Some(name) => name,
        None => panic!("no cache name for the clip"),
    }
}

/// Serves 4096 bytes under `id` without saying how many.
fn serve_without_length(rig: &Rig, id: &str) {
    rig.server.send_no_length();
    rig.server.serve(id, Content::bytes(vec![7u8; 4096]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn copies_go_before_the_first_write_of_a_body_that_does_not_say_its_length() {
    use crate::crypto::pause;
    use fetch::WRITING_THE_DOWNLOAD;

    let rig = Rig::start("file-room-unsized").await;
    rig.media.inner.files.set_budget(5000);
    rig.server.serve("old", Content::bytes(vec![7u8; 3000]));
    let old = fetched(&rig, request(plain("old"))).await;
    rig.media.release_media_file(old.lease);
    serve_without_length(&rig, "new");

    let writing = pause::arm(WRITING_THE_DOWNLOAD);
    let media = rig.media.clone();
    let new = tokio::spawn(async move { media.media_file(request(plain("new"))).await });
    writing.until_arrived().await;

    assert!(!std::path::Path::new(&old.path).exists());
    writing.release();
    assert_eq!(read(&finished(new).await).len(), 4096);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_download_nobody_asked_for_stops_before_writing_what_does_not_fit() {
    use crate::crypto::pause;
    use fetch::WRITING_THE_DOWNLOAD;

    let rig = Rig::start("file-unasked-unsized").await;
    rig.media.inner.files.set_budget(6000);
    let under_way = rig
        .media
        .inner
        .files
        .reserve("first", 4096, Wanted::ByTheUser);
    assert!(under_way.is_some());
    serve_without_length(&rig, "second");

    let writing = pause::arm(WRITING_THE_DOWNLOAD);
    let media = rig.media.clone();
    let mut second = tokio::spawn(async move { media.media_file(unasked(plain("second"))).await });
    let answer = tokio::select! {
        biased;
        answer = &mut second => answer,
        () = writing.until_arrived() => panic!("it wrote before it was turned away"),
    };

    assert!(matches!(answer, Ok(Err(error)) if error.code == ErrorCode::TooLarge));
}

/// Failures of the disk are told apart by their kind, and a full one keeps
/// its code on the way to Dart and back.
#[test]
fn a_full_disk_is_told_apart_by_the_kind_of_its_error() {
    use meteor_dto::TransferFailure;
    use std::io::ErrorKind;

    for (kind, failure, code) in [
        (
            ErrorKind::StorageFull,
            TransferFailure::StorageFull,
            ErrorCode::StorageFull,
        ),
        (
            ErrorKind::QuotaExceeded,
            TransferFailure::StorageFull,
            ErrorCode::StorageFull,
        ),
        (
            ErrorKind::PermissionDenied,
            TransferFailure::Unknown,
            ErrorCode::Unknown,
        ),
        (
            ErrorKind::NotFound,
            TransferFailure::Unknown,
            ErrorCode::Unknown,
        ),
        (
            ErrorKind::Other,
            TransferFailure::Unknown,
            ErrorCode::Unknown,
        ),
    ] {
        let error = std::io::Error::from(kind);
        assert_eq!(fetch::local_failure(&error), failure, "{kind:?}");
        assert_eq!(
            local_error("Could not store", &error).code,
            code,
            "{kind:?}"
        );
        assert_eq!(ErrorCode::from(failure), code, "{kind:?}");
        assert_eq!(TransferFailure::from(code), failure, "{kind:?}");
    }
}

/// The codes the system gives a write that found no room.
#[cfg(any(target_os = "linux", target_os = "android", windows))]
#[test]
fn the_codes_of_a_full_disk_on_this_system_are_a_full_disk() {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let codes = [(28, "ENOSPC"), (122, "EDQUOT")];
    #[cfg(windows)]
    let codes = [
        (39, "ERROR_HANDLE_DISK_FULL"),
        (112, "ERROR_DISK_FULL"),
        (1295, "ERROR_DISK_QUOTA_EXCEEDED"),
    ];
    for (code, name) in codes {
        let error = std::io::Error::from_raw_os_error(code);
        assert_eq!(
            local_error("Could not store", &error).code,
            ErrorCode::StorageFull,
            "{name}"
        );
    }
}
