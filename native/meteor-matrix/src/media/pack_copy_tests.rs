use super::{
    super::test_server::{BodyEnd, Content, HeldBody, Rig},
    *,
};
use image::{
    AnimationDecoder, Delay, DynamicImage, Frame, Rgb, RgbImage, Rgba, RgbaImage,
    codecs::gif::{GifDecoder, GifEncoder},
};
use matrix_sdk_crypto::AttachmentEncryptor;
use meteor_dto::ErrorCode;
use ruma::OwnedMxcUri;
use std::{
    io::{Cursor, Read},
    path::Path,
    sync::Arc,
};

fn encoded(image: impl Into<DynamicImage>, format: ImageFormat) -> Vec<u8> {
    let mut bytes = Cursor::new(Vec::new());
    if let Err(error) = image.into().write_to(&mut bytes, format) {
        panic!("{error}");
    }
    bytes.into_inner()
}

fn two_frame_gif(width: u32, height: u32) -> Vec<u8> {
    let mut bytes = Vec::new();
    {
        let mut encoder = GifEncoder::new(&mut bytes);
        for shade in [40, 200] {
            let pixels = RgbaImage::from_pixel(width, height, Rgba([shade, 30, 30, 255]));
            let frame = Frame::from_parts(pixels, 0, 0, Delay::from_numer_denom_ms(100, 1));
            if let Err(error) = encoder.encode_frame(frame) {
                panic!("{error}");
            }
        }
    }
    bytes
}

/// Has the server hold `picture` encrypted, as a message would bring it.
fn served_encrypted(rig: &Rig, id: &str, picture: &[u8]) -> EncryptedFile {
    let mut reader = picture;
    let mut encryptor = AttachmentEncryptor::new(&mut reader);
    let mut ciphertext = Vec::new();
    if let Err(error) = encryptor.read_to_end(&mut ciphertext) {
        panic!("{error}");
    }
    let keys = encryptor.finish();
    rig.server.serve(id, Content::bytes(ciphertext));
    let uri = OwnedMxcUri::from(format!("mxc://localhost/{id}"));
    EncryptedFile::new(uri, keys.encryption_info, keys.hashes)
}

async fn copy_of(rig: &Rig, picture: &[u8]) -> PackCopy {
    let file = served_encrypted(rig, "picture", picture);
    match rig.media.pack_copy(file).await {
        Ok(copy) => copy,
        Err(error) => panic!("{error:?}"),
    }
}

fn decoded(copy: &PackCopy) -> DynamicImage {
    match image::load_from_memory(&copy.bytes) {
        Ok(image) => image,
        Err(error) => panic!("the copy does not decode: {error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_small_picture_is_copied_decrypted_as_it_is() {
    let rig = Rig::start("pack-copy-small").await;
    let picture = encoded(
        RgbImage::from_pixel(64, 48, Rgb([200, 30, 30])),
        ImageFormat::Png,
    );

    let copy = copy_of(&rig, &picture).await;

    assert_eq!(copy.bytes, picture);
    assert_eq!(copy.mime_type, "image/png");
    assert_eq!(copy.dimensions, (64, 48));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_large_photo_is_drawn_at_sticker_size() {
    let rig = Rig::start("pack-copy-large").await;
    let photo = encoded(
        RgbImage::from_pixel(2048, 1024, Rgb([20, 120, 220])),
        ImageFormat::Jpeg,
    );

    let copy = copy_of(&rig, &photo).await;

    assert_eq!(copy.mime_type, "image/jpeg");
    assert_eq!(copy.dimensions, (512, 256));
    assert_eq!(decoded(&copy).dimensions(), (512, 256));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_large_picture_keeps_what_shows_through_it() {
    let rig = Rig::start("pack-copy-transparent").await;
    let cutout = encoded(
        RgbaImage::from_pixel(600, 1200, Rgba([20, 120, 220, 0])),
        ImageFormat::WebP,
    );

    let copy = copy_of(&rig, &cutout).await;

    assert_eq!(copy.mime_type, "image/png");
    assert_eq!(copy.dimensions, (256, 512));
    let pixels = decoded(&copy).to_rgba8();
    assert!(pixels.pixels().all(|pixel| pixel.0[3] == 0));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_large_animation_keeps_its_frames_and_its_size() {
    let rig = Rig::start("pack-copy-animation").await;
    let animation = two_frame_gif(640, 8);

    let copy = copy_of(&rig, &animation).await;

    assert_eq!(copy.mime_type, "image/gif");
    assert_eq!(copy.dimensions, (640, 8));
    let frames = match GifDecoder::new(Cursor::new(&copy.bytes)) {
        Ok(decoder) => decoder.into_frames().count(),
        Err(error) => panic!("{error}"),
    };
    assert_eq!(frames, 2);
}

fn refusal_of(copied: Result<PackCopy, HubError>) -> Option<ErrorCode> {
    copied.err().map(|error| error.code)
}

/// Whatever went in the image cache, which the original never does.
fn cached_images(rig: &Rig) -> usize {
    fn files_in(folder: &Path) -> usize {
        let Ok(entries) = std::fs::read_dir(folder) else {
            return 0;
        };
        entries
            .flatten()
            .map(|entry| match entry.path() {
                path if path.is_dir() => files_in(&path),
                _ => 1,
            })
            .sum()
    }
    files_in(&rig.dir.join("media").join("images"))
}

const GPS_MARKER: &[u8] = b"GPS 48.8584N 2.2945E";

/// A photo whose EXIF block carries `GPS_MARKER`.
fn photo_with_location() -> Vec<u8> {
    let photo = encoded(
        RgbImage::from_pixel(64, 48, Rgb([200, 30, 30])),
        ImageFormat::Jpeg,
    );
    let mut exif = b"Exif\0\0II*\0\x08\0\0\0\0\0\0\0\0\0".to_vec();
    exif.extend(GPS_MARKER);
    let length = u16::try_from(exif.len() + 2).unwrap_or(u16::MAX);
    let mut bytes = photo[..2].to_vec();
    bytes.extend([0xFF, 0xE1]);
    bytes.extend(length.to_be_bytes());
    bytes.extend(exif);
    bytes.extend(&photo[2..]);
    bytes
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack
        .windows(needle.len())
        .any(|window| window == needle)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_photo_is_copied_without_where_it_was_taken() {
    let rig = Rig::start("pack-copy-location").await;
    let photo = photo_with_location();
    assert!(contains(&photo, GPS_MARKER));

    let copy = copy_of(&rig, &photo).await;

    assert!(!contains(&copy.bytes, GPS_MARKER));
    assert_eq!(copy.mime_type, "image/jpeg");
    assert_eq!(decoded(&copy).dimensions(), (64, 48));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_does_not_decode_is_refused() {
    let rig = Rig::start("pack-copy-unknown").await;
    let file = served_encrypted(&rig, "picture", b"no picture this app can read");

    let copied = rig.media.pack_copy(file).await;

    assert_eq!(refusal_of(copied), Some(ErrorCode::MetadataNotRemovable));
}

/// Its first frame decodes, but what follows cannot be told apart from
/// metadata, nor from more frames.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_animation_that_cannot_be_read_to_its_end_is_refused_not_flattened() {
    let rig = Rig::start("pack-copy-unreadable-gif").await;
    let mut animation = two_frame_gif(640, 8);
    if let Some(trailer) = animation.last_mut() {
        *trailer = 0x99;
    }
    assert!(image::load_from_memory(&animation).is_ok());
    let file = served_encrypted(&rig, "picture", &animation);

    let copied = rig.media.pack_copy(file).await;

    assert_eq!(refusal_of(copied), Some(ErrorCode::MetadataNotRemovable));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_original_said_to_be_too_large_is_not_downloaded() {
    let rig = Rig::start("pack-copy-declared-too-large").await;
    let picture = encoded(
        RgbImage::from_pixel(64, 48, Rgb([1, 2, 3])),
        ImageFormat::Png,
    );
    let file = served_encrypted(&rig, "picture", &picture);
    let held = Arc::new(HeldBody::default());
    rig.server
        .end_next_body("picture", BodyEnd::HoldAt(0, held.clone()));

    let copied = rig.media.pack_copy_within(file, 64).await;

    assert_eq!(refusal_of(copied), Some(ErrorCode::TooLarge));
    held.until_hung_up().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_original_that_does_not_say_its_size_is_cut_off_once_it_is_too_large() {
    let rig = Rig::start("pack-copy-unsized-too-large").await;
    rig.server.send_no_length();
    let picture = encoded(
        RgbImage::from_pixel(64, 48, Rgb([200, 30, 30])),
        ImageFormat::Png,
    );
    let file = served_encrypted(&rig, "picture", &picture);

    let copied = rig.media.pack_copy_within(file.clone(), 64).await;
    let whole = rig.media.pack_copy_within(file, picture.len() as u64).await;

    assert_eq!(refusal_of(copied), Some(ErrorCode::TooLarge));
    assert_eq!(whole.ok().map(|copy| copy.bytes), Some(picture));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_decrypted_original_stays_out_of_the_image_cache() {
    let rig = Rig::start("pack-copy-not-cached").await;
    let picture = encoded(
        RgbImage::from_pixel(64, 48, Rgb([200, 30, 30])),
        ImageFormat::Png,
    );

    copy_of(&rig, &picture).await;
    let refused = served_encrypted(&rig, "refused", b"no picture this app can read");
    let _ = rig.media.pack_copy(refused).await;
    let too_large = served_encrypted(&rig, "too-large", &picture);
    let _ = rig.media.pack_copy_within(too_large, 8).await;

    assert_eq!(cached_images(&rig), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_copy_the_server_would_not_take_is_refused() {
    let rig = Rig::start("pack-copy-limit").await;
    let animation = two_frame_gif(640, 8);
    rig.server.set_max_upload_size(16);
    let file = served_encrypted(&rig, "picture", &animation);

    let copied = rig.media.pack_copy(file).await;

    assert_eq!(
        copied.err().map(|error| error.code),
        Some(ErrorCode::TooLarge)
    );
}
