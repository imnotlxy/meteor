//! BlurHash placeholders for image messages (MSC2448): computing a hash for
//! outgoing images and reading one from incoming events.

use matrix_sdk::ruma::{events::AnySyncTimelineEvent, serde::Raw};
use serde::Deserialize;
use std::sync::Arc;

/// Bounds the encoder's work: the hash only captures a handful of low
/// frequency components, so a tiny downscaled copy yields the same result as
/// the full-size image.
const ENCODE_MAX_SIDE: u32 = 64;
const LONG_SIDE_COMPONENTS: u32 = 4;
const SHORT_SIDE_COMPONENTS: u32 = 3;
const BASE83_ALPHABET: &[u8] =
    b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~";

/// Computes the hash on a blocking thread because decoding a camera photo
/// takes long enough to stall the async executor. The bytes are shared with
/// that thread and handed back, so the image is not copied just to hash it.
pub(in crate::client) async fn compute_image_blurhash(bytes: Vec<u8>) -> (Vec<u8>, Option<String>) {
    let bytes = Arc::new(bytes);
    let encoder_bytes = Arc::clone(&bytes);
    let blurhash = tokio::task::spawn_blocking(move || encode_image_blurhash(&encoder_bytes))
        .await
        .ok()
        .flatten();
    let bytes = Arc::try_unwrap(bytes).unwrap_or_else(|bytes| bytes.as_ref().clone());
    (bytes, blurhash)
}

fn encode_image_blurhash(bytes: &[u8]) -> Option<String> {
    image_blurhash(&image::load_from_memory(bytes).ok()?)
}

pub(super) fn image_blurhash(image: &image::DynamicImage) -> Option<String> {
    let thumbnail = image.thumbnail(ENCODE_MAX_SIDE, ENCODE_MAX_SIDE).to_rgba8();
    let (width, height) = thumbnail.dimensions();
    if width == 0 || height == 0 {
        return None;
    }
    let (components_x, components_y) = if width >= height {
        (LONG_SIDE_COMPONENTS, SHORT_SIDE_COMPONENTS)
    } else {
        (SHORT_SIDE_COMPONENTS, LONG_SIDE_COMPONENTS)
    };
    blurhash::encode(
        components_x,
        components_y,
        width,
        height,
        thumbnail.as_raw(),
    )
    .ok()
}

#[cfg(test)]
mod tests {
    use super::{compute_image_blurhash, encode_image_blurhash};

    #[test]
    fn encodes_a_decodable_hash_that_follows_the_aspect_ratio() {
        let (width, height) = (300, 120);
        let image = image::RgbImage::from_fn(width, height, |x, _| {
            if x < width / 2 {
                image::Rgb([220, 40, 40])
            } else {
                image::Rgb([40, 40, 220])
            }
        });
        let mut png = std::io::Cursor::new(Vec::new());
        image
            .write_to(&mut png, image::ImageFormat::Png)
            .unwrap_or_else(|error| unreachable!("in-memory PNG encoding failed: {error}"));

        let hash = encode_image_blurhash(png.get_ref())
            .unwrap_or_else(|| unreachable!("a valid PNG produces a hash"));

        assert!(is_valid_blurhash(&hash));
        assert_eq!(hash.len(), 4 + 2 * 4 * 3);
        let pixels = blurhash::decode(&hash, 4, 1, 1.0)
            .unwrap_or_else(|error| unreachable!("encoded hash decodes: {error}"));
        let (left_red, left_blue) = (pixels[0], pixels[2]);
        let (right_red, right_blue) = (pixels[12], pixels[14]);
        assert!(left_red > left_blue, "left side stays red");
        assert!(right_blue > right_red, "right side stays blue");
    }

    #[test]
    fn rejects_undecodable_bytes() {
        assert_eq!(encode_image_blurhash(b"not an image"), None);
    }

    #[tokio::test]
    async fn hands_back_the_same_buffer_it_hashed() {
        let bytes = b"not an image".to_vec();
        let buffer = bytes.as_ptr();

        let (returned, blurhash) = compute_image_blurhash(bytes).await;

        assert_eq!(returned.as_ptr(), buffer);
        assert_eq!(returned, b"not an image");
        assert_eq!(blurhash, None);
    }
}
