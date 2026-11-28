//! What a server can make an image take: a body larger than its limit is
//! refused as soon as that shows, and never held whole, and all images on
//! their way share one memory budget.

use super::{
    super::{
        memory_budget::MemoryBudget,
        small_avatar::DRAWING_A_PICTURE_SMALLER,
        test_server::{BodyEnd, Content, HeldBody, Rig, camera_photo},
    },
    *,
};
use crate::crypto::pause;
use image::{ImageFormat, Rgb, RgbImage};
use matrix_sdk_crypto::AttachmentEncryptor;
use ruma::events::room::EncryptedFile;
use std::{io::Cursor, path::Path};

const MEBIBYTE: u64 = 1 << 20;

fn png(width: u32, height: u32) -> Vec<u8> {
    let picture = RgbImage::from_pixel(width, height, Rgb([200, 30, 30]));
    let mut bytes = Cursor::new(Vec::new());
    if let Err(error) = picture.write_to(&mut bytes, ImageFormat::Png) {
        panic!("{error}");
    }
    bytes.into_inner()
}

fn plain(id: &str) -> MediaSource {
    MediaSource::Plain(OwnedMxcUri::from(format!("mxc://localhost/{id}")))
}

fn budget(bytes: u64) -> &'static MemoryBudget {
    Box::leak(Box::new(MemoryBudget::new(bytes)))
}

fn limits_of(bytes: u64) -> ImageLimits {
    limits(bytes, budget(64 * MEBIBYTE))
}

/// Every kind of copy held to `bytes`, sharing `memory`.
fn limits(bytes: u64, memory: &'static MemoryBudget) -> ImageLimits {
    let copy = CopyLimit {
        bytes,
        pixels: u64::MAX,
    };
    ImageLimits {
        thumbnail: copy,
        original: copy,
        check: ImageLimits::default().check,
        memory,
        shrinking: budget(64 * MEBIBYTE),
    }
}

async fn rig_within(name: &str, limits: ImageLimits) -> Rig {
    let mut rig = Rig::start(name).await;
    rig.media = rig.media.with_image_limits(limits);
    rig
}

const ORIGINAL: MessageImageFormat = MessageImageFormat {
    width: 320,
    height: 240,
    original: true,
    animated: false,
};

const THUMBNAIL: MessageImageFormat = MessageImageFormat {
    original: false,
    ..ORIGINAL
};

async fn refusal(rig: &Rig, source: MediaSource, format: MessageImageFormat) -> Option<ErrorCode> {
    rig.media
        .message_image(source, None, format, false)
        .await
        .err()
        .map(|error| error.code)
}

fn encrypt_file(input: &Path, output: &Path, id: &str) -> MediaSource {
    let file = std::fs::File::open(input);
    let Ok(file) = file else {
        panic!("{input:?}");
    };
    let mut reader = std::io::BufReader::new(file);
    let mut encryptor = AttachmentEncryptor::new(&mut reader);
    let created = std::fs::File::create(output);
    let Ok(mut writer) = created else {
        panic!("{output:?}");
    };
    let copied = std::io::copy(&mut encryptor, &mut writer);
    assert!(copied.is_ok(), "{copied:?}");
    let keys = encryptor.finish();
    let uri = OwnedMxcUri::from(format!("mxc://localhost/{id}"));
    let file = EncryptedFile::new(uri, keys.encryption_info, keys.hashes);
    MediaSource::Encrypted(Box::new(file))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_original_said_to_be_too_large_is_not_downloaded() {
    let rig = rig_within("image-declared-too-large", limits(64, budget(MEBIBYTE))).await;
    rig.server.serve("photo", Content::bytes(png(64, 48)));
    let held = Arc::new(HeldBody::default());
    rig.server
        .end_next_body("photo", BodyEnd::HoldAt(0, held.clone()));

    let refused = refusal(&rig, plain("photo"), ORIGINAL).await;

    assert_eq!(refused, Some(ErrorCode::TooLarge));
    held.until_hung_up().await;
}

/// Measures the heap, as resident memory would also show what the allocator
/// keeps of other threads' work. The limit is no power of two, so a buffer
/// growing the way a `Vec` does would pass it on its way.
#[cfg(target_os = "linux")]
async fn assert_cut_off_within_limit(rig: &Rig, source: MediaSource) {
    use super::super::heap_peak::{peak_growth, start_measuring};
    const LIMIT: u64 = 5 * MEBIBYTE;
    // What the client and the server allocate besides the body.
    const NOISE: usize = MEBIBYTE as usize;

    let start = start_measuring();
    let refused = refusal(rig, source, ORIGINAL).await;
    let added = peak_growth(start);

    assert_eq!(refused, Some(ErrorCode::TooLarge));
    assert!(
        added < LIMIT as usize + NOISE,
        "the heap grew by {added} bytes"
    );
    assert!(rig.server.bytes_served() < 4 * LIMIT);
    println!("the heap grew by {added} bytes for a limit of {LIMIT}");
}

#[cfg(target_os = "linux")]
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_original_of_unknown_length_is_cut_off_at_its_limit() {
    let rig = rig_within("image-unsized", limits(5 * MEBIBYTE, budget(64 * MEBIBYTE))).await;
    rig.server.send_no_length();
    let endless = rig.path("endless");
    super::super::test_server::write_pattern_file(&endless, 64 << 20);
    rig.server.serve("photo", Content::File(endless));

    assert_cut_off_within_limit(&rig, plain("photo")).await;
}

#[cfg(target_os = "linux")]
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_original_is_cut_off_before_it_is_decrypted() {
    let rig = rig_within(
        "image-encrypted-unsized",
        limits(5 * MEBIBYTE, budget(64 * MEBIBYTE)),
    )
    .await;
    rig.server.send_no_length();
    let large = rig.path("large");
    super::super::test_server::write_pattern_file(&large, 64 << 20);
    let source = encrypt_file(&large, &rig.path("ciphertext"), "photo");
    rig.server
        .serve("photo", Content::File(rig.path("ciphertext")));

    assert_cut_off_within_limit(&rig, source).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_image_holds_twice_its_size_until_it_is_decrypted() {
    let memory = budget(64 * MEBIBYTE);
    let rig = rig_within("image-encrypted-budget", limits(MEBIBYTE, memory)).await;
    let picture = rig.path("picture");
    std::fs::write(&picture, png(300, 200)).unwrap_or_else(|error| panic!("{error}"));
    let source = encrypt_file(&picture, &rig.path("ciphertext"), "photo");
    let size = std::fs::metadata(rig.path("ciphertext")).map_or(0, |metadata| metadata.len());
    rig.server
        .serve("photo", Content::File(rig.path("ciphertext")));
    let holding = pause::arm(HOLDING_A_FETCHED_IMAGE);

    let looked = async {
        holding.until_arrived().await;
        let held = 64 * MEBIBYTE - memory.available();
        holding.release();
        held
    };
    let (shown, held) = tokio::join!(refusal(&rig, source, ORIGINAL), looked);

    assert_eq!(shown, None);
    assert_eq!(held, (2 * size).div_ceil(1024) * 1024);
    assert_eq!(memory.available(), 64 * MEBIBYTE);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thumbnail_too_large_gives_way_to_the_original() {
    let photo = png(64, 48);
    let mut limits = limits(MEBIBYTE, budget(64 * MEBIBYTE));
    limits.thumbnail.bytes = 16;
    let rig = rig_within("image-thumbnail-too-large", limits).await;
    rig.server.serve("photo", Content::bytes(photo.clone()));

    let shown = rig
        .media
        .message_image(plain("photo"), None, THUMBNAIL, false)
        .await;

    assert_eq!(shown.ok().flatten(), Some(photo));
    assert_eq!(rig.server.count("/thumbnail/"), 1);
    assert_eq!(rig.server.count("/download/"), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_image_of_too_many_pixels_is_refused_and_not_kept() {
    let mut limits = limits(MEBIBYTE, budget(64 * MEBIBYTE));
    limits.original.pixels = 64 * 48 - 1;
    let rig = rig_within("image-too-many-pixels", limits).await;
    rig.server.serve("photo", Content::bytes(png(64, 48)));

    let first = refusal(&rig, plain("photo"), ORIGINAL).await;
    let second = refusal(&rig, plain("photo"), ORIGINAL).await;

    assert_eq!(first, Some(ErrorCode::TooLarge));
    assert_eq!(second, Some(ErrorCode::TooLarge));
    assert_eq!(rig.server.count("/download/"), 2);
}

fn size_of(picture: &[u8]) -> (u32, u32) {
    use image::GenericImageView;
    match image::load_from_memory(picture) {
        Ok(decoded) => decoded.dimensions(),
        Err(error) => panic!("{error}"),
    }
}

/// Everything the image cache holds, whatever it is named.
fn kept_images(rig: &Rig) -> Vec<Vec<u8>> {
    fn files_under(folder: &Path, found: &mut Vec<Vec<u8>>) {
        for entry in std::fs::read_dir(folder).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.is_dir() {
                files_under(&path, found);
            } else if let Ok(bytes) = std::fs::read(&path) {
                found.push(bytes);
            }
        }
    }
    let mut found = Vec::new();
    files_under(&rig.media.inner.images.path_of(""), &mut found);
    found
}

fn no_thumbnail(rig: &Rig) {
    rig.server.fail_next(
        "/thumbnail/",
        "404 Not Found",
        serde_json::json!({ "errcode": "M_NOT_FOUND", "error": "no thumbnail" }),
    );
}

/// Someone's avatar may be a photo as their phone took it, on a server that
/// makes no thumbnails.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_camera_photo_shows_as_an_avatar_where_the_server_has_no_thumbnail() {
    let rig = Rig::start("image-avatar-no-thumbnail").await;
    rig.server.serve("face", Content::bytes(camera_photo()));
    no_thumbnail(&rig);

    let shown = rig
        .media
        .avatar_image("mxc://localhost/face", 120, 120)
        .await;
    no_thumbnail(&rig);
    let again = rig
        .media
        .avatar_image("mxc://localhost/face", 100, 128)
        .await;

    let Ok(Some(shown)) = shown else {
        panic!("{shown:?}");
    };
    assert_eq!(size_of(&shown), (128, 171));
    assert!(shown.len() < 64 << 10, "{}", shown.len());
    assert!(kept_images(&rig) == [shown.clone()]);
    assert!(again.ok().flatten() == Some(shown));
    assert_eq!(rig.server.count("/thumbnail/"), 2);
    assert_eq!(rig.server.count("/download/"), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_whole_photo_sent_as_the_thumbnail_of_an_avatar_is_kept_small() {
    let rig = Rig::start("image-avatar-whole-thumbnail").await;
    let photo = camera_photo();
    rig.server.serve("face", Content::bytes(photo.clone()));

    let shown = rig
        .media
        .avatar_image("mxc://localhost/face", 120, 120)
        .await;

    let Ok(Some(shown)) = shown else {
        panic!("{shown:?}");
    };
    assert_eq!(size_of(&shown), (128, 171));
    assert!(kept_images(&rig) == [shown.clone()]);
    assert_eq!(rig.server.count("/thumbnail/"), 1);
    assert_eq!(rig.server.count("/download/"), 0);

    // Each side asked for is a copy of its own, and so is the same picture
    // shown as something else.
    let larger = rig
        .media
        .avatar_image("mxc://localhost/face", 300, 300)
        .await;
    let sticker = rig
        .media
        .mxc_image("mxc://localhost/face", 128, 128, false, false)
        .await;
    assert_eq!(
        larger.ok().flatten().as_deref().map(size_of),
        Some((512, 683))
    );
    assert!(sticker.ok().flatten() == Some(photo));
    assert_eq!(rig.server.count("/thumbnail/"), 3);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_avatar_shows_up_to_what_an_original_may_be_and_no_further() {
    let mut limits = limits(MEBIBYTE, budget(64 * MEBIBYTE));
    limits.thumbnail.bytes = 16;
    limits.original.pixels = 64 * 48;
    let rig = rig_within("image-avatar-original", limits).await;
    rig.server.serve("face", Content::bytes(png(64, 48)));
    rig.server.serve("more", Content::bytes(png(64, 49)));

    let shown = rig.media.avatar_image("mxc://localhost/face", 64, 64).await;
    let refused = rig.media.avatar_image("mxc://localhost/more", 64, 64).await;

    assert_eq!(shown.ok().flatten(), Some(png(64, 48)));
    assert_eq!(
        refused.err().map(|error| error.code),
        Some(ErrorCode::TooLarge)
    );
    assert_eq!(rig.server.count("/thumbnail/"), 2);
    assert_eq!(rig.server.count("/download/"), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_avatar_larger_in_bytes_than_an_original_may_be_is_refused() {
    let mut limits = limits(MEBIBYTE, budget(64 * MEBIBYTE));
    limits.original.bytes = png(64, 48).len() as u64 - 1;
    limits.thumbnail.bytes = limits.original.bytes;
    let rig = rig_within("image-avatar-too-large", limits).await;
    rig.server.serve("face", Content::bytes(png(64, 48)));

    let refused = rig.media.avatar_image("mxc://localhost/face", 64, 64).await;

    assert_eq!(
        refused.err().map(|error| error.code),
        Some(ErrorCode::TooLarge)
    );
}

/// A picture is only ever decoded whole, so there is no drawing one whose
/// pixels are more than all the memory that pixels may take.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_avatar_whose_pixels_take_more_than_there_is_for_them_is_refused() {
    let mut limits = limits_of(64 * MEBIBYTE);
    // The pixels of the picture make 175.8 KiB.
    let (fits, lacks_a_unit) = (budget(176 << 10), budget(175 << 10));
    limits.shrinking = lacks_a_unit;
    let rig = rig_within("image-avatar-beyond-pixels", limits).await;
    rig.server.serve("face", Content::bytes(png(300, 200)));

    let refused = rig.media.avatar_image("mxc://localhost/face", 64, 64).await;

    assert_eq!(
        refused.err().map(|error| error.code),
        Some(ErrorCode::TooLarge)
    );
    assert_eq!(kept_images(&rig), Vec::<Vec<u8>>::new());
    assert_eq!(lacks_a_unit.available(), 175 << 10);

    let mut limits = limits_of(64 * MEBIBYTE);
    limits.shrinking = fits;
    let rig = rig_within("image-avatar-within-pixels", limits).await;
    rig.server.serve("face", Content::bytes(png(300, 200)));
    let shown = rig.media.avatar_image("mxc://localhost/face", 64, 64).await;
    assert_eq!(shown.ok().flatten().as_deref().map(size_of), Some((96, 64)));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_that_says_it_has_no_thumbnails_is_asked_for_whole_images_from_then_on() {
    let rig = Rig::start("image-no-thumbnails-at-all").await;
    rig.server.serve("face", Content::bytes(png(300, 200)));
    rig.server.serve("other", Content::bytes(png(200, 300)));
    rig.server.fail_next(
        "/thumbnail/",
        "404 Not Found",
        serde_json::json!({ "errcode": "M_UNRECOGNIZED", "error": "Unrecognized request" }),
    );

    let first = rig.media.avatar_image("mxc://localhost/face", 64, 64).await;
    let again = rig.media.avatar_image("mxc://localhost/face", 64, 64).await;
    let other = rig
        .media
        .avatar_image("mxc://localhost/other", 64, 64)
        .await;

    assert_eq!(first.ok().flatten().as_deref().map(size_of), Some((96, 64)));
    assert_eq!(again.ok().flatten().as_deref().map(size_of), Some((96, 64)));
    assert_eq!(other.ok().flatten().as_deref().map(size_of), Some((64, 96)));
    assert_eq!(rig.server.count("/thumbnail/"), 1);
    assert_eq!(rig.server.count("/download/"), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_avatar_being_drawn_smaller_holds_its_bytes_and_its_pixels() {
    let memory = budget(64 * MEBIBYTE);
    let limits = limits(MEBIBYTE, memory);
    let shrinking = limits.shrinking;
    let rig = rig_within("image-avatar-budget", limits).await;
    let picture = {
        let varied = RgbImage::from_fn(300, 200, |x, y| {
            Rgb([(x * 37 + y * 11) as u8, (x * y) as u8, (y * 53) as u8])
        });
        let mut bytes = Cursor::new(Vec::new());
        let written = varied.write_to(&mut bytes, ImageFormat::Png);
        assert!(written.is_ok(), "{written:?}");
        bytes.into_inner()
    };
    let size = picture.len() as u64;
    assert!(size > 1024, "{size}");
    rig.server.serve("face", Content::bytes(picture));
    let drawing = pause::arm(DRAWING_A_PICTURE_SMALLER);

    let looked = async {
        drawing.until_arrived().await;
        let held = (
            64 * MEBIBYTE - memory.available(),
            64 * MEBIBYTE - shrinking.available(),
        );
        drawing.release();
        held
    };
    let shown = rig.media.avatar_image("mxc://localhost/face", 128, 128);
    let (shown, held) = tokio::join!(shown, looked);

    let kibibytes = |bytes: u64| bytes.div_ceil(1024) * 1024;
    assert_eq!(
        shown.ok().flatten().as_deref().map(size_of),
        Some((192, 128))
    );
    assert_eq!(
        held,
        (kibibytes(size * HELD_PER_BYTE), kibibytes(300 * 200 * 3))
    );
    assert_eq!(memory.available(), 64 * MEBIBYTE);
    assert_eq!(shrinking.available(), 64 * MEBIBYTE);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_attached_thumbnail_being_checked_holds_its_bytes_and_its_pixels() {
    let memory = budget(64 * MEBIBYTE);
    let rig = rig_within("image-attached-budget", limits(MEBIBYTE, memory)).await;
    let thumbnail = {
        let varied = RgbImage::from_fn(40, 40, |x, y| {
            Rgb([(x * 37 + y * 11) as u8, (x * y) as u8, (y * 53) as u8])
        });
        let mut bytes = Cursor::new(Vec::new());
        let written = varied.write_to(&mut bytes, ImageFormat::Png);
        assert!(written.is_ok(), "{written:?}");
        bytes.into_inner()
    };
    let size = thumbnail.len() as u64;
    assert!(size > 1024, "{size}");
    rig.server.serve("thumb", Content::bytes(thumbnail.clone()));
    rig.server.serve("photo", Content::bytes(png(64, 48)));
    let checking = pause::arm(CHECKING_AN_ATTACHED_THUMBNAIL);

    let looked = async {
        checking.until_arrived().await;
        let held = 64 * MEBIBYTE - memory.available();
        checking.release();
        held
    };
    let shown = rig
        .media
        .message_image(plain("photo"), Some(plain("thumb")), THUMBNAIL, false);
    let (shown, held) = tokio::join!(shown, looked);

    assert_eq!(shown.ok().flatten(), Some(thumbnail));
    assert_eq!(held, (size + 40 * 40 * 3).div_ceil(1024) * 1024);
    assert_eq!(memory.available(), 64 * MEBIBYTE);
}

/// A thumbnail its sender attached is decoded before it stands in for the
/// original, which takes no more than a thumbnail may.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_attached_thumbnail_too_large_to_check_gives_way_to_the_original() {
    let photo = png(64, 48);
    let mut limits = limits(MEBIBYTE, budget(64 * MEBIBYTE));
    limits.check.pixels = 32 * 32;
    let rig = rig_within("image-attached-unchecked", limits).await;
    rig.server.serve("thumb", Content::bytes(png(40, 40)));
    rig.server.serve("photo", Content::bytes(photo.clone()));
    let encrypted_photo = {
        let path = rig.path("photo");
        std::fs::write(&path, &photo).unwrap_or_else(|error| panic!("{error}"));
        encrypt_file(&path, &rig.path("photo-ciphertext"), "secret")
    };
    rig.server
        .serve("secret", Content::File(rig.path("photo-ciphertext")));

    let shown = rig
        .media
        .message_image(encrypted_photo, Some(plain("thumb")), THUMBNAIL, false)
        .await;

    assert_eq!(shown.ok().flatten(), Some(photo));
    assert_eq!(rig.server.count("/download/"), 2);
}
