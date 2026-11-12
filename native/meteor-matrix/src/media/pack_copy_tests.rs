use super::{
    super::test_server::{Content, Rig},
    *,
};
use image::{
    AnimationDecoder, Delay, DynamicImage, Frame, Rgb, RgbImage, Rgba, RgbaImage,
    codecs::gif::{GifDecoder, GifEncoder},
};
use matrix_sdk_crypto::AttachmentEncryptor;
use ruma::OwnedMxcUri;
use std::io::{Cursor, Read};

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

#[tokio::test]
async fn a_small_picture_is_copied_decrypted_as_it_is() {
    let rig = Rig::start("pack-copy-small").await;
    let picture = encoded(
        RgbImage::from_pixel(64, 48, Rgb([200, 30, 30])),
        ImageFormat::Png,
    );

    let copy = copy_of(&rig, &picture).await;

    assert_eq!(copy.bytes, picture);
    assert_eq!(copy.mime_type.as_deref(), Some("image/png"));
    assert_eq!(copy.dimensions, Some((64, 48)));
}

#[tokio::test]
async fn a_large_photo_is_drawn_at_sticker_size() {
    let rig = Rig::start("pack-copy-large").await;
    let photo = encoded(
        RgbImage::from_pixel(2048, 1024, Rgb([20, 120, 220])),
        ImageFormat::Jpeg,
    );

    let copy = copy_of(&rig, &photo).await;

    assert_eq!(copy.mime_type.as_deref(), Some("image/jpeg"));
    assert_eq!(copy.dimensions, Some((512, 256)));
    assert_eq!(decoded(&copy).dimensions(), (512, 256));
}

#[tokio::test]
async fn a_large_picture_keeps_what_shows_through_it() {
    let rig = Rig::start("pack-copy-transparent").await;
    let cutout = encoded(
        RgbaImage::from_pixel(600, 1200, Rgba([20, 120, 220, 0])),
        ImageFormat::WebP,
    );

    let copy = copy_of(&rig, &cutout).await;

    assert_eq!(copy.mime_type.as_deref(), Some("image/png"));
    assert_eq!(copy.dimensions, Some((256, 512)));
    let pixels = decoded(&copy).to_rgba8();
    assert!(pixels.pixels().all(|pixel| pixel.0[3] == 0));
}

#[tokio::test]
async fn a_large_animation_keeps_its_frames_and_its_size() {
    let rig = Rig::start("pack-copy-animation").await;
    let animation = two_frame_gif(640, 8);

    let copy = copy_of(&rig, &animation).await;

    assert_eq!(copy.mime_type.as_deref(), Some("image/gif"));
    assert_eq!(copy.dimensions, Some((640, 8)));
    let frames = match GifDecoder::new(Cursor::new(&copy.bytes)) {
        Ok(decoder) => decoder.into_frames().count(),
        Err(error) => panic!("{error}"),
    };
    assert_eq!(frames, 2);
}

#[tokio::test]
async fn what_does_not_decode_is_copied_as_it_came() {
    let rig = Rig::start("pack-copy-unknown").await;

    let copy = copy_of(&rig, b"no picture this app can read").await;

    assert_eq!(copy.bytes, b"no picture this app can read");
    assert_eq!(copy.mime_type, None);
    assert_eq!(copy.dimensions, None);
}

#[tokio::test]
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
