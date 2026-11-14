use super::{
    super::test_server::{BodyEnd, Content, HeldBody, Rig},
    *,
};
use image::{ImageFormat, Rgb, RgbImage};
use matrix_sdk_crypto::AttachmentEncryptor;
use ruma::{events::room::EncryptedFile, owned_mxc_uri};
use std::io::{Cursor, Read};

fn encrypted(url: &str) -> MediaSource {
    let serialized = serde_json::json!({
        "url": url,
        "key": {
            "kty": "oct",
            "key_ops": ["encrypt", "decrypt"],
            "alg": "A256CTR",
            "k": "qcHVMSgYg-71CauWBezXI5qkaRb0LuIy-Wx5kIaHMIA",
            "ext": true,
        },
        "iv": "X85+XgHN+HEAAAAAAAAAAA",
        "hashes": { "sha256": "5qG4fFnbbVdlAW4Rpyt9P3AYyrb5DOR3/+tVHT3HJ0w" },
        "v": "v2",
    });
    match serde_json::from_value::<EncryptedFile>(serialized) {
        Ok(file) => MediaSource::Encrypted(Box::new(file)),
        Err(error) => panic!("the source should parse: {error}"),
    }
}

fn format(original: bool, animated: bool) -> MessageImageFormat {
    MessageImageFormat {
        width: 320,
        height: 240,
        original,
        animated,
    }
}

fn labels(requests: &[(Label, ImageRequest)]) -> Vec<Label> {
    requests.iter().map(|(label, _)| *label).collect()
}

/// Whether any request may download the whole of `source`.
fn fetches_whole(requests: &[(Label, ImageRequest)], source: &MediaSource) -> bool {
    requests
        .iter()
        .any(|(_, request)| uri_of(&request.source) == uri_of(source) && request.copy == Copy::File)
}

#[test]
fn a_still_thumbnail_falls_back_to_the_original() {
    let source = MediaSource::Plain(owned_mxc_uri!("mxc://localhost/still"));
    let requests = message_image_requests(source.clone(), None, format(false, false));
    assert_eq!(labels(&requests), [Label::Generated, Label::Original]);
    assert!(fetches_whole(&requests, &source));
}

#[test]
fn encrypted_media_tries_its_attached_thumbnail_before_the_whole_file() {
    let source = encrypted("mxc://localhost/photo");
    let attached = encrypted("mxc://localhost/thumb");
    let requests = message_image_requests(source, Some(attached), format(false, false));
    assert_eq!(labels(&requests), [Label::Attached, Label::Original]);
}

#[test]
fn a_still_image_prefers_the_thumbnail_its_sender_attached() {
    let source = MediaSource::Plain(owned_mxc_uri!("mxc://localhost/photo"));
    let attached = MediaSource::Plain(owned_mxc_uri!("mxc://localhost/thumb"));
    let requests = message_image_requests(source, Some(attached), format(false, false));
    assert_eq!(
        labels(&requests),
        [Label::Attached, Label::Generated, Label::Original]
    );
}

#[test]
fn an_animated_thumbnail_never_falls_back_to_the_original() {
    let source = MediaSource::Plain(owned_mxc_uri!("mxc://localhost/gif"));
    let attached = MediaSource::Plain(owned_mxc_uri!("mxc://localhost/thumb"));
    let requests = message_image_requests(source.clone(), Some(attached), format(false, true));
    assert_eq!(labels(&requests), [Label::Generated, Label::Attached]);
    assert!(!fetches_whole(&requests, &source));
    assert!(matches!(
        requests[0].1.copy,
        Copy::Thumbnail { animated: true, .. }
    ));
}

#[test]
fn encrypted_autoplay_uses_only_the_attached_thumbnail() {
    let source = encrypted("mxc://localhost/gif");
    let attached = encrypted("mxc://localhost/thumb");
    let requests =
        message_image_requests(source.clone(), Some(attached.clone()), format(false, true));
    assert_eq!(labels(&requests), [Label::Attached]);
    assert_eq!(uri_of(&requests[0].1.source), uri_of(&attached));
    assert!(!fetches_whole(&requests, &source));
    assert!(message_image_requests(source, None, format(false, true)).is_empty());
}

#[test]
fn an_original_skips_thumbnails() {
    let source = encrypted("mxc://localhost/gif");
    let attached = encrypted("mxc://localhost/thumb");
    let requests = message_image_requests(source.clone(), Some(attached), format(true, false));
    assert_eq!(requests.len(), 1);
    assert_eq!(uri_of(&requests[0].1.source), uri_of(&source));
}

fn png() -> Vec<u8> {
    let picture = RgbImage::from_pixel(2, 2, Rgb([200, 30, 30]));
    let mut bytes = Cursor::new(Vec::new());
    if let Err(error) = picture.write_to(&mut bytes, ImageFormat::Png) {
        panic!("{error}");
    }
    bytes.into_inner()
}

fn plain(id: &str) -> MediaSource {
    MediaSource::Plain(OwnedMxcUri::from(format!("mxc://localhost/{id}")))
}

async fn image(
    rig: &Rig,
    source: MediaSource,
    thumbnail: Option<MediaSource>,
    wanted: MessageImageFormat,
) -> Option<Vec<u8>> {
    match rig
        .media
        .message_image(source, thumbnail, wanted, false)
        .await
    {
        Ok(bytes) => bytes,
        Err(error) => panic!("{error:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_image_comes_from_the_server_once_and_then_from_the_cache() {
    let rig = Rig::start("image-cache").await;
    rig.server.serve("cat", Content::bytes(png()));

    let first = image(&rig, plain("cat"), None, format(false, false)).await;
    let second = image(&rig, plain("cat"), None, format(false, false)).await;

    assert_eq!(first, Some(png()));
    assert_eq!(second, first);
    assert_eq!(rig.server.count("/thumbnail/"), 1);
    assert!(rig.server.lines()[1].contains("width=320&height=240&method=scale"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_image_asked_for_twice_at_once_is_fetched_once() {
    let rig = Rig::start("image-at-once").await;
    let held = Arc::new(HeldBody::default());
    rig.server.serve("cat", Content::bytes(png()));
    rig.server
        .end_next_body("cat", BodyEnd::Pause(10, held.clone()));

    let released = async {
        held.until_reached().await;
        held.release();
    };
    let (first, second, ()) = tokio::join!(
        image(&rig, plain("cat"), None, format(true, false)),
        image(&rig, plain("cat"), None, format(true, false)),
        released,
    );

    assert_eq!(first, Some(png()));
    assert_eq!(second, Some(png()));
    assert_eq!(rig.server.count("/download/"), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn one_of_two_giving_up_leaves_the_fetch_to_the_other() {
    let rig = Rig::start("image-one-leaves").await;
    let held = Arc::new(HeldBody::default());
    rig.server.serve("cat", Content::bytes(png()));
    rig.server
        .end_next_body("cat", BodyEnd::Pause(10, held.clone()));
    let mut leaving = Box::pin(image(&rig, plain("cat"), None, format(true, false)));
    let mut staying = Box::pin(image(&rig, plain("cat"), None, format(true, false)));

    tokio::select! {
        biased;
        _ = &mut leaving => panic!("the body is held"),
        _ = &mut staying => panic!("the body is held"),
        () = held.until_reached() => {}
    }
    drop(leaving);
    held.release();

    assert_eq!(staying.await, Some(png()));
    assert_eq!(rig.server.count("/download/"), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_last_to_give_up_ends_the_fetch_and_the_next_starts_over() {
    let rig = Rig::start("image-all-leave").await;
    let held = Arc::new(HeldBody::default());
    rig.server.serve("cat", Content::bytes(png()));
    rig.server
        .end_next_body("cat", BodyEnd::HoldAt(10, held.clone()));
    let mut leaving = Box::pin(image(&rig, plain("cat"), None, format(true, false)));
    tokio::select! {
        _ = &mut leaving => panic!("the body is held"),
        () = held.until_reached() => {}
    }

    drop(leaving);
    held.until_hung_up().await;

    let again = image(&rig, plain("cat"), None, format(true, false)).await;
    assert_eq!(again, Some(png()));
    assert_eq!(rig.server.count("/download/"), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refetch_does_not_take_what_a_plain_request_is_fetching() {
    let rig = Rig::start("image-refetch-apart").await;
    let held = Arc::new(HeldBody::default());
    rig.server.serve("cat", Content::bytes(png()));
    rig.server
        .end_next_body("cat", BodyEnd::Pause(10, held.clone()));

    let refetched = async {
        held.until_reached().await;
        let refetched = rig
            .media
            .message_image(plain("cat"), None, format(true, false), true)
            .await;
        held.release();
        refetched
    };
    let (first, refetched) = tokio::join!(
        image(&rig, plain("cat"), None, format(true, false)),
        refetched,
    );

    assert_eq!(first, Some(png()));
    assert!(matches!(refetched, Ok(Some(bytes)) if bytes == png()));
    assert_eq!(rig.server.count("/download/"), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn refetching_drops_what_the_cache_holds() {
    let rig = Rig::start("image-refetch").await;
    rig.server
        .serve("cat", Content::bytes(b"not a picture".to_vec()));
    image(&rig, plain("cat"), None, format(true, false)).await;
    rig.server.serve("cat", Content::bytes(png()));

    let refetched = rig
        .media
        .message_image(plain("cat"), None, format(true, false), true)
        .await;

    assert!(matches!(refetched, Ok(Some(bytes)) if bytes == png()));
    assert_eq!(rig.server.count("/download/"), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_thumbnail_is_decrypted_and_a_tampered_one_gives_way_to_the_original() {
    let rig = Rig::start("image-encrypted").await;
    let mut reader = &png()[..];
    let mut encryptor = AttachmentEncryptor::new(&mut reader);
    let mut ciphertext = Vec::new();
    if let Err(error) = encryptor.read_to_end(&mut ciphertext) {
        panic!("{error}");
    }
    let keys = encryptor.finish();
    let file = |id: &str| {
        let uri = OwnedMxcUri::from(format!("mxc://localhost/{id}"));
        let info = keys.encryption_info.clone();
        MediaSource::Encrypted(Box::new(EncryptedFile::new(uri, info, keys.hashes.clone())))
    };
    rig.server
        .serve("whole", Content::bytes(ciphertext.clone()));
    let mut tampered = ciphertext;
    tampered[0] ^= 1;
    rig.server.serve("thumb", Content::bytes(tampered));

    let shown = image(
        &rig,
        file("whole"),
        Some(file("thumb")),
        format(false, false),
    )
    .await;

    assert_eq!(shown, Some(png()));
    assert_eq!(rig.server.count("/download/"), 2);
    assert_eq!(
        rig.server.count("/thumbnail/"),
        0,
        "a server can't thumbnail ciphertext"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thumbnail_that_does_not_decode_gives_way_to_the_generated_one() {
    let rig = Rig::start("image-broken").await;
    rig.server.serve("thumb", Content::bytes(b"junk".to_vec()));
    rig.server.serve("photo", Content::bytes(png()));

    let shown = image(
        &rig,
        plain("photo"),
        Some(plain("thumb")),
        format(false, false),
    )
    .await;

    assert_eq!(shown, Some(png()));
    assert_eq!(rig.server.count("/thumbnail/"), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn autoplay_of_encrypted_media_without_a_thumbnail_fetches_nothing() {
    let rig = Rig::start("image-autoplay").await;
    let shown = image(
        &rig,
        encrypted("mxc://localhost/gif"),
        None,
        format(false, true),
    )
    .await;
    assert_eq!(shown, None);
    assert_eq!(rig.server.count("/media/"), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_avatar_falls_back_to_the_original_and_reports_a_missing_one() {
    let rig = Rig::start("image-avatar").await;
    rig.server.serve("face", Content::bytes(png()));
    rig.server.fail_next(
        "/thumbnail/",
        "500 Internal Server Error",
        serde_json::json!({ "errcode": "M_UNKNOWN", "error": "no" }),
    );

    let shown = rig
        .media
        .mxc_image("mxc://localhost/face", 64, 64, false, false)
        .await;
    assert!(matches!(shown, Ok(Some(bytes)) if bytes == png()));

    let missing = rig
        .media
        .mxc_image("mxc://localhost/gone", 64, 64, false, false)
        .await;
    assert!(matches!(missing, Err(error) if error.code == ErrorCode::NotFound));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_kind_of_a_cached_image_is_read_from_its_bytes() {
    let rig = Rig::start("image-kind").await;
    rig.server.serve("sticker", Content::bytes(png()));
    let uri = OwnedMxcUri::from("mxc://localhost/sticker");
    assert_eq!(rig.media.cached_image_mime_type(uri.clone()).await, None);

    image(&rig, plain("sticker"), None, format(true, false)).await;

    let kind = rig.media.cached_image_mime_type(uri).await;
    assert_eq!(kind.as_deref(), Some("image/png"));
}
