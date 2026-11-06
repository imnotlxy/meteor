use super::{
    super::test_server::{BodyEnd, Content, HeldBody, Rig},
    *,
};
use matrix_sdk_crypto::AttachmentEncryptor;
use ruma::{OwnedMxcUri, events::room::EncryptedFile};
use serde_json::json;
use std::{io::Read, sync::Arc};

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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
async fn a_declared_size_over_the_limit_asks_the_server_nothing() {
    let rig = Rig::start("file-declared").await;
    let mut limited = request(plain("clip"));
    limited.declared_size = Some(1000);
    limited.size_limit = Some(100);

    let answer = rig.media.media_file(limited).await;

    assert!(matches!(answer, Err(error) if error.code == ErrorCode::TooLarge));
    assert_eq!(rig.server.count("/download/"), 0);
}

#[tokio::test]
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

#[tokio::test]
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
