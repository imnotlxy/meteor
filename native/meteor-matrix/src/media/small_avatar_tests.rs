//! What is kept of an avatar, and how far each process goes to have one.

use super::*;
use crate::{
    crypto::pause,
    media::test_server::{BodyEnd, Content, HeldBody, Rig, camera_photo, write_pattern_file},
};
use image::{
    Delay, DynamicImage, Frame, GenericImageView, Rgb, RgbImage, Rgba, RgbaImage,
    codecs::{gif::GifEncoder, jpeg::JpegEncoder},
};
use ruma::OwnedMxcUri;
use serde_json::json;
use std::{io::Cursor, sync::Arc};

fn face() -> OwnedMxcUri {
    OwnedMxcUri::from("mxc://localhost/face")
}

fn png(width: u32, height: u32) -> Vec<u8> {
    let picture = RgbImage::from_pixel(width, height, Rgb([200, 30, 30]));
    let mut bytes = Cursor::new(Vec::new());
    if let Err(error) = picture.write_to(&mut bytes, ImageFormat::Png) {
        panic!("{error}");
    }
    bytes.into_inner()
}

fn size_of(picture: &[u8]) -> (u32, u32) {
    match image::load_from_memory(picture) {
        Ok(decoded) => decoded.dimensions(),
        Err(error) => panic!("{error}"),
    }
}

fn format_of(picture: &[u8]) -> Option<ImageFormat> {
    image::guess_format(picture).ok()
}

fn shrink(picture: Vec<u8>, side: u32, encoding: Encoding) -> Vec<u8> {
    match Smaller::of(&picture, side) {
        Some(smaller) => smaller.drawn(picture, encoding),
        None => picture,
    }
}

fn taken_to_shrink(picture: &[u8], side: u32) -> Option<u64> {
    Smaller::of(picture, side).map(|smaller| smaller.takes())
}

fn written(picture: &DynamicImage, format: ImageFormat) -> Vec<u8> {
    let mut bytes = Cursor::new(Vec::new());
    if let Err(error) = picture.write_to(&mut bytes, format) {
        panic!("{error}");
    }
    bytes.into_inner()
}

/// The answer of a server that has no such endpoint.
fn no_thumbnails_at_all(rig: &Rig) {
    rig.server.fail_next(
        "/thumbnail/",
        "404 Not Found",
        json!({ "errcode": "M_UNRECOGNIZED", "error": "Unrecognized request" }),
    );
}

fn no_thumbnail(rig: &Rig) {
    rig.server.fail_next(
        "/thumbnail/",
        "404 Not Found",
        json!({ "errcode": "M_NOT_FOUND", "error": "no thumbnail" }),
    );
}

#[test]
fn a_picture_is_kept_at_the_smallest_side_that_shows_it_sharp() {
    assert_eq!(side_for(0, 0), 64);
    assert_eq!(side_for(64, 64), 64);
    assert_eq!(side_for(65, 10), 128);
    assert_eq!(side_for(120, 120), 128);
    assert_eq!(side_for(288, 288), 512);
    assert_eq!(side_for(2000, 2000), 512);
}

#[test]
fn the_shorter_side_is_what_shrinks_to_the_side_asked_for() {
    assert_eq!(smaller_size((3000, 4000), 128), Some((128, 171)));
    assert_eq!(smaller_size((4000, 3000), 128), Some((171, 128)));
    assert_eq!(smaller_size((128, 96), 128), None);
    assert_eq!(smaller_size((129, 500), 128), Some((128, 496)));
    assert_eq!(smaller_size((0, 500), 128), None);
}

#[test]
fn a_panorama_is_no_longer_than_four_times_its_side() {
    assert_eq!(smaller_size((6000, 300), 64), Some((256, 13)));
    assert_eq!(smaller_size((100, 10_000), 128), Some((5, 512)));
}

#[test]
fn a_camera_photo_is_drawn_anew_at_the_side_asked_for() {
    let photo = camera_photo();
    assert!((5 << 20..8 << 20).contains(&photo.len()), "{}", photo.len());

    let smallest = shrink(photo.clone(), 128, Encoding::Smallest);
    let png = shrink(photo, 128, Encoding::Png);

    assert_eq!(size_of(&smallest), (128, 171));
    assert_eq!(size_of(&png), (128, 171));
    assert_eq!(format_of(&png), Some(ImageFormat::Png));
    assert!(smallest.len() <= png.len());
    assert!(png.len() < 64 << 10, "{}", png.len());
}

#[test]
fn what_is_small_enough_or_no_picture_stays_as_it_came() {
    let small = png(128, 100);
    let text = b"no picture at all".to_vec();

    assert_eq!(taken_to_shrink(&small, 128), None);
    assert_eq!(shrink(small.clone(), 128, Encoding::Png), small);
    assert_eq!(taken_to_shrink(&text, 128), None);
    assert_eq!(shrink(text.clone(), 128, Encoding::Png), text);
    assert_eq!(taken_to_shrink(&png(300, 200), 128), Some(300 * 200 * 3));
}

#[test]
fn an_animation_keeps_its_frames() {
    let mut animation = Vec::new();
    let frames = [10u8, 200].map(|shade| {
        let picture = RgbaImage::from_pixel(300, 300, Rgba([shade, shade, 90, 255]));
        Frame::from_parts(picture, 0, 0, Delay::from_numer_denom_ms(100, 1))
    });
    let written = GifEncoder::new(&mut animation).encode_frames(frames);
    assert!(written.is_ok(), "{written:?}");

    let kept = shrink(animation.clone(), 64, Encoding::Smallest);

    assert_eq!(kept, animation);
}

#[test]
fn a_picture_that_shows_through_still_does_when_drawn_anew() {
    let picture = RgbaImage::from_fn(400, 400, |x, _| Rgba([20, 200, 90, (x / 2) as u8]));
    let mut bytes = Cursor::new(Vec::new());
    let written = picture.write_to(&mut bytes, ImageFormat::Png);
    assert!(written.is_ok(), "{written:?}");

    for encoding in [Encoding::Smallest, Encoding::Png] {
        let small = shrink(bytes.get_ref().clone(), 64, encoding);
        let decoded = image::load_from_memory(&small).map(|small| small.to_rgba8());
        let Ok(decoded) = decoded else {
            panic!("{decoded:?}");
        };
        assert_eq!(decoded.dimensions(), (64, 64));
        assert!(decoded.get_pixel(0, 0).0[3] < 16);
        assert!(decoded.get_pixel(63, 0).0[3] > 150);
    }
}

/// A camera held upright writes its rows sideways and says so beside them,
/// which the encoders here do not pass on.
#[test]
fn a_photo_taken_upright_is_drawn_upright() {
    const TURNED_RIGHT: &[u8] =
        b"Exif\0\0II*\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0\x06\0\0\0\0\0\0\0";
    let rows = RgbImage::from_fn(400, 200, |x, _| Rgb([if x < 200 { 250 } else { 0 }, 0, 0]));
    let mut encoded = Vec::new();
    let written = rows.write_with_encoder(JpegEncoder::new_with_quality(&mut encoded, 90));
    assert!(written.is_ok(), "{written:?}");
    let length = (TURNED_RIGHT.len() as u16 + 2).to_be_bytes();
    let mut photo = encoded[..2].to_vec();
    photo.extend([0xff, 0xe1, length[0], length[1]]);
    photo.extend(TURNED_RIGHT);
    photo.extend(&encoded[2..]);

    let small = shrink(photo, 64, Encoding::Png);

    let decoded = image::load_from_memory(&small).map(|small| small.to_rgb8());
    let Ok(decoded) = decoded else {
        panic!("{decoded:?}");
    };
    assert_eq!(decoded.dimensions(), (64, 128));
    assert!(decoded.get_pixel(32, 10).0[0] > 200);
    assert!(decoded.get_pixel(32, 118).0[0] < 50);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_without_thumbnails_gives_the_whole_photo_which_is_drawn_small() {
    let rig = Rig::start("avatar-no-thumbnail").await;
    rig.server.serve("face", Content::bytes(camera_photo()));
    no_thumbnail(&rig);

    let fetched = small_avatar(rig.net(), &face(), 128, AvatarReach::Picture).await;

    let Some(picture) = fetched else {
        panic!("no avatar");
    };
    assert_eq!(size_of(&picture), (128, 171));
    assert_eq!(format_of(&picture), Some(ImageFormat::Png));
    assert!(picture.len() < 64 << 10, "{}", picture.len());
    assert_eq!(rig.server.count("/thumbnail/"), 1);
    assert_eq!(rig.server.count("/download/"), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_whole_photo_sent_as_its_thumbnail_is_drawn_small() {
    let rig = Rig::start("avatar-whole-thumbnail").await;
    rig.server.serve("face", Content::bytes(camera_photo()));

    let fetched = small_avatar_once(rig.net(), &face(), 128).await;

    let Ok(picture) = fetched else {
        panic!("{fetched:?}");
    };
    assert_eq!(size_of(&picture), (128, 171));
    assert_eq!(rig.server.count("/thumbnail/"), 1);
    assert_eq!(rig.server.count("/download/"), 0);
}

/// The notification extension of iOS has no memory for a photo's pixels, and
/// so it does not ask for one.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_extension_goes_without_an_avatar_the_server_has_no_thumbnail_of() {
    let rig = Rig::start("avatar-extension-no-thumbnail").await;
    rig.server.serve("face", Content::bytes(camera_photo()));
    no_thumbnail(&rig);

    let fetched = small_avatar(rig.net(), &face(), 128, AvatarReach::SmallThumbnail).await;

    assert_eq!(fetched, None);
    assert_eq!(rig.server.count("/thumbnail/"), 1);
    assert_eq!(rig.server.count("/download/"), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_extension_does_not_read_a_whole_photo_sent_as_its_thumbnail() {
    let rig = Rig::start("avatar-extension-whole-thumbnail").await;
    rig.server.serve("face", Content::bytes(camera_photo()));
    let held = Arc::new(HeldBody::default());
    rig.server
        .end_next_body("face", BodyEnd::HoldAt(0, held.clone()));

    let fetched = small_avatar(rig.net(), &face(), 128, AvatarReach::SmallThumbnail).await;

    assert_eq!(fetched, None);
    held.until_hung_up().await;
    assert_eq!(rig.server.count("/download/"), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_extension_takes_a_thumbnail_of_a_megapixel_and_no_more() {
    let rig = Rig::start("avatar-extension-pixels").await;
    rig.server.serve("face", Content::bytes(png(1024, 1024)));
    rig.server.serve("more", Content::bytes(png(1025, 1024)));
    let more = OwnedMxcUri::from("mxc://localhost/more");
    let reach = AvatarReach::SmallThumbnail;

    let taken = small_avatar(rig.net(), &face(), 128, reach).await;
    let refused = small_avatar(rig.net(), &more, 128, reach).await;

    assert_eq!(taken.as_deref().map(size_of), Some((128, 128)));
    assert_eq!(refused, None);
    assert_eq!(rig.server.count("/download/"), 0);
}

#[cfg(target_os = "linux")]
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_extension_cuts_off_a_thumbnail_of_unknown_length_at_its_megabyte() {
    use crate::media::heap_peak::{peak_growth, start_measuring};
    // What the client and the server allocate besides the body.
    const NOISE: usize = 1 << 20;
    let rig = Rig::start("avatar-extension-unsized").await;
    rig.server.send_no_length();
    let endless = rig.path("endless");
    write_pattern_file(&endless, 64 << 20);
    rig.server.serve("face", Content::File(endless));

    let start = start_measuring();
    let fetched = small_avatar(rig.net(), &face(), 128, AvatarReach::SmallThumbnail).await;
    let added = peak_growth(start);

    assert_eq!(fetched, None);
    assert!(
        added < EXTENSION_THUMBNAIL.bytes as usize + NOISE,
        "the heap grew by {added} bytes"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_avatar_larger_than_an_original_may_be_is_not_downloaded() {
    let rig = Rig::start("avatar-beyond-original").await;
    let large = rig.path("large");
    write_pattern_file(&large, (64 << 20) + 1);
    rig.server.serve("face", Content::File(large));
    let fits = rig.path("fits");
    write_pattern_file(&fits, 17 << 20);
    rig.server.serve("fits", Content::File(fits));
    let fitting = OwnedMxcUri::from("mxc://localhost/fits");

    let fetched = small_avatar(rig.net(), &face(), 128, AvatarReach::Picture).await;
    let once = small_avatar_once(rig.net(), &face(), 128).await;
    let read_for_refusals = rig.server.bytes_served();
    // More than a thumbnail may be, and no more than an original.
    let whole = small_avatar(rig.net(), &fitting, 128, AvatarReach::Picture).await;

    assert_eq!(fetched, None);
    assert!(once.is_err());
    assert!(read_for_refusals < 1 << 20, "{read_for_refusals}");
    assert_eq!(whole.map(|whole| whole.len()), Some(17 << 20));
    assert_eq!(rig.server.count("/thumbnail/"), 3);
    assert_eq!(rig.server.count("/download/"), 3);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_avatar_holds_its_share_of_what_images_take_until_it_is_drawn() {
    let rig = Rig::start("avatar-budget").await;
    let picture = RgbImage::from_fn(300, 200, |x, y| {
        Rgb([(x * 37 + y * 11) as u8, (x * y) as u8, (y * 53) as u8])
    });
    let mut bytes = Cursor::new(Vec::new());
    let written = picture.write_to(&mut bytes, ImageFormat::Png);
    assert!(written.is_ok(), "{written:?}");
    let size = bytes.get_ref().len() as u64;
    assert!(size > 1024, "{size}");
    rig.server.serve("face", Content::bytes(bytes.into_inner()));
    let (free, free_for_pixels) = (image_memory().available(), shrinking_memory().available());
    let holding = pause::arm(HOLDING_A_FETCHED_AVATAR);
    let drawing = pause::arm(DRAWING_A_PICTURE_SMALLER);

    let looked = async {
        holding.until_arrived().await;
        let fetched = free - image_memory().available();
        holding.release();
        drawing.until_arrived().await;
        let held = (
            free - image_memory().available(),
            free_for_pixels - shrinking_memory().available(),
        );
        drawing.release();
        (fetched, held)
    };
    let face = face();
    let (fetched, (held_fetched, held_drawing)) =
        tokio::join!(small_avatar_once(rig.net(), &face, 128), looked);

    let kibibytes = |bytes: u64| bytes.div_ceil(1024) * 1024;
    assert_eq!(fetched.as_deref().map(size_of), Ok((192, 128)));
    assert_eq!(held_fetched, kibibytes(size * HELD_PER_BYTE));
    assert_eq!(
        held_drawing,
        (kibibytes(size * HELD_PER_BYTE), kibibytes(300 * 200 * 3))
    );
    assert_eq!(image_memory().available(), free);
    assert_eq!(shrinking_memory().available(), free_for_pixels);
}

/// What is reserved for drawing a picture smaller is what the test of it
/// measures the heap against, for each decoder that holds a whole picture.
#[cfg(target_os = "linux")]
#[test]
fn drawing_a_picture_smaller_holds_no_more_than_it_is_said_to_take() {
    use crate::media::heap_peak::{peak_growth, start_measuring};
    // The small pictures on the way, and what the encoders hold of them.
    const NOISE: u64 = 3 << 19;
    let photo = camera_photo();
    let pixels = match image::load_from_memory(&photo) {
        Ok(pixels) => pixels.thumbnail_exact(1500, 2000),
        Err(error) => panic!("{error}"),
    };
    let see_through = DynamicImage::ImageRgba8(pixels.to_rgba8());
    let pictures = [
        ("jpeg", photo),
        ("png", written(&pixels, ImageFormat::Png)),
        ("webp", written(&pixels, ImageFormat::WebP)),
        ("webp with alpha", written(&see_through, ImageFormat::WebP)),
        ("gif", written(&pixels, ImageFormat::Gif)),
        ("bmp", written(&pixels, ImageFormat::Bmp)),
    ];
    drop((pixels, see_through));

    for (name, picture) in pictures {
        let Some(smaller) = Smaller::of(&picture, 128) else {
            panic!("{name} stays as it is");
        };
        let size = picture.len() as u64;

        let start = start_measuring();
        let small = smaller.drawn(picture, Encoding::Smallest);
        let added = peak_growth(start) as u64;

        assert!(small.len() < 128 << 10, "{name}: {}", small.len());
        let said = smaller.takes() + size * (HELD_PER_BYTE - 1);
        assert!(added <= said + NOISE, "{name}: {added} of {said}");
    }
}

/// A JPEG that says it comes in passes, which is all its header has to say
/// for what decoding it would take.
fn progressive(mut jpeg: Vec<u8>) -> Vec<u8> {
    const BASELINE_FRAME: [u8; 2] = [0xFF, 0xC0];
    const PROGRESSIVE_FRAME: [u8; 2] = [0xFF, 0xC2];
    let frame = jpeg.windows(2).position(|marker| marker == BASELINE_FRAME);
    let Some(frame) = frame else {
        panic!("no frame");
    };
    jpeg[frame..frame + 2].copy_from_slice(&PROGRESSIVE_FRAME);
    jpeg
}

#[test]
fn a_photo_that_comes_in_passes_takes_what_its_decoder_keeps_of_them() {
    let photo = RgbImage::from_pixel(600, 400, Rgb([10, 200, 90]));
    let baseline = written(&DynamicImage::ImageRgb8(photo), ImageFormat::Jpeg);
    let in_passes = progressive(baseline.clone());

    assert_eq!(taken_to_shrink(&baseline, 128), Some(600 * 400 * 3));
    assert_eq!(taken_to_shrink(&in_passes, 128), Some(600 * 400 * 3 * 3));
}

/// Nothing reads a picture at a part of its size, so one whose pixels take
/// more than all the memory there is for them goes undrawn, and unshown.
#[cfg(target_os = "linux")]
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_avatar_whose_pixels_take_more_than_there_is_for_them_is_not_decoded() {
    use crate::media::heap_peak::{peak_growth, start_measuring};
    let rig = Rig::start("avatar-beyond-pixels").await;
    let flat = RgbaImage::from_pixel(6000, 6000, Rgba([40, 90, 200, 255]));
    let picture = written(&DynamicImage::ImageRgba8(flat), ImageFormat::Png);
    let size = picture.len();
    assert_eq!(taken_to_shrink(&picture, 128), Some(6000 * 6000 * 4));
    rig.server.serve("face", Content::bytes(picture));
    let free = shrinking_memory().available();
    assert!(free < 6000 * 6000 * 4);

    let start = start_measuring();
    let fetched = small_avatar(rig.net(), &face(), 128, AvatarReach::Picture).await;
    let once = small_avatar_once(rig.net(), &face(), 128).await;
    let added = peak_growth(start);

    assert_eq!(fetched, None);
    assert!(once.is_err());
    assert_eq!(rig.server.count("/download/"), 2);
    assert!(added < size * 3 + (8 << 20), "{added}");
    assert_eq!(shrinking_memory().available(), free);
    assert_eq!(image_memory().available(), 256 << 20);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_that_says_it_has_no_thumbnails_is_not_asked_for_one_again() {
    let rig = Rig::start("avatar-no-thumbnails-at-all").await;
    rig.server.serve("face", Content::bytes(png(300, 200)));
    rig.server.serve("other", Content::bytes(png(200, 300)));
    let other = OwnedMxcUri::from("mxc://localhost/other");
    no_thumbnails_at_all(&rig);

    let first = small_avatar(rig.net(), &face(), 128, AvatarReach::Picture).await;
    let second = small_avatar(rig.net(), &other, 128, AvatarReach::Picture).await;
    let beside = small_avatar(rig.net(), &other, 128, AvatarReach::SmallThumbnail).await;

    assert_eq!(first.as_deref().map(size_of), Some((192, 128)));
    assert_eq!(second.as_deref().map(size_of), Some((128, 192)));
    assert_eq!(beside, None);
    assert_eq!(rig.server.count("/thumbnail/"), 1);
    assert_eq!(rig.server.count("/download/"), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_without_the_thumbnail_of_one_picture_is_asked_for_the_next() {
    let rig = Rig::start("avatar-no-thumbnail-of-one").await;
    rig.server.serve("face", Content::bytes(png(300, 200)));
    no_thumbnail(&rig);

    let first = small_avatar(rig.net(), &face(), 128, AvatarReach::Picture).await;
    let second = small_avatar(rig.net(), &face(), 128, AvatarReach::Picture).await;

    assert!(first.is_some() && second.is_some());
    assert_eq!(rig.server.count("/thumbnail/"), 2);
    assert_eq!(rig.server.count("/download/"), 1);
}
