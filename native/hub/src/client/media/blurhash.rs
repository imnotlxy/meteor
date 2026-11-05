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

/// Checks the structure without decoding: every character is base83 and the
/// length matches the component counts encoded in the first character.
pub(in crate::client) fn is_valid_blurhash(hash: &str) -> bool {
    let bytes = hash.as_bytes();
    if bytes.len() < 6 || !bytes.iter().all(|byte| BASE83_ALPHABET.contains(byte)) {
        return false;
    }
    let Some(size_flag) = BASE83_ALPHABET.iter().position(|byte| *byte == bytes[0]) else {
        return false;
    };
    let components_x = size_flag % 9 + 1;
    let components_y = size_flag / 9 + 1;
    components_y <= 9 && bytes.len() == 4 + 2 * components_x * components_y
}

pub(in crate::client) fn valid_blurhash(hash: Option<&str>) -> Option<String> {
    hash.filter(|hash| is_valid_blurhash(hash))
        .map(str::to_owned)
}

#[derive(Deserialize)]
struct RawMediaContent {
    info: Option<RawMediaInfo>,
    #[serde(rename = "m.new_content")]
    new_content: Option<Box<RawMediaContent>>,
}

/// Ruma only knows the unstable field name; the stable one from MSC2448 is
/// read from the event JSON instead.
#[derive(Deserialize)]
struct RawMediaInfo {
    #[serde(rename = "xyz.amorgan.blurhash")]
    unstable_blurhash: Option<String>,
    blurhash: Option<String>,
}

impl RawMediaContent {
    /// The replacement content of an edit is what is shown, so it comes
    /// before the edit's own fallback content.
    fn blurhash(&self) -> Option<String> {
        self.new_content
            .as_ref()
            .and_then(|content| content.blurhash())
            .or_else(|| self.info.as_ref().and_then(RawMediaInfo::blurhash))
    }
}

impl RawMediaInfo {
    /// MSC2448 is not merged, so the unstable name is what Element and Meteor
    /// send and what Element reads; the stable name is only a fallback for
    /// clients that already use it. Element reads neither from
    /// `thumbnail_info`, and the MSC does not put one there.
    fn blurhash(&self) -> Option<String> {
        valid_blurhash(self.unstable_blurhash.as_deref())
            .or_else(|| valid_blurhash(self.blurhash.as_deref()))
    }
}

fn blurhash_from_raw_event(raw: &Raw<AnySyncTimelineEvent>) -> Option<String> {
    raw.get_field::<RawMediaContent>("content")
        .ok()
        .flatten()?
        .blurhash()
}

/// The one blurhash every view shows for a media message: from the latest
/// edit, which the timeline shows in place of the original, then from the
/// original, which an edit that only changes the caption leaves the media
/// to, and from the parsed content only for local echoes, which have no JSON.
pub(in crate::client) fn media_blurhash<'a>(
    events_newest_first: impl IntoIterator<Item = &'a Raw<AnySyncTimelineEvent>>,
    parsed_info_blurhash: Option<&str>,
) -> Option<String> {
    events_newest_first
        .into_iter()
        .find_map(blurhash_from_raw_event)
        .or_else(|| valid_blurhash(parsed_info_blurhash))
}

#[cfg(test)]
mod tests {
    use super::{
        blurhash_from_raw_event, compute_image_blurhash, encode_image_blurhash, is_valid_blurhash,
        media_blurhash,
    };
    use matrix_sdk::ruma::serde::Raw;

    const SAMPLE_HASH: &str = "LEHV6nWB2yk8pyo0adR*.7kCMdnj";

    fn raw_event(
        content: serde_json::Value,
    ) -> Raw<matrix_sdk::ruma::events::AnySyncTimelineEvent> {
        Raw::new(&serde_json::json!({
            "type": "m.room.message",
            "event_id": "$event",
            "sender": "@bob:localhost",
            "origin_server_ts": 1,
            "content": content,
        }))
        .map(Raw::cast_unchecked)
        .unwrap_or_else(|_| unreachable!("static JSON serializes"))
    }

    #[test]
    fn validates_known_hash_and_rejects_malformed_ones() {
        assert!(is_valid_blurhash(SAMPLE_HASH));
        assert!(!is_valid_blurhash(""));
        assert!(!is_valid_blurhash("LEHV6"));
        assert!(!is_valid_blurhash(&SAMPLE_HASH[..SAMPLE_HASH.len() - 1]));
        assert!(!is_valid_blurhash("LEHV6nWB2yk8pyo0adR*.7kCMdn\""));
        assert!(!is_valid_blurhash("LEHV6nWB2yk8pyo0adR*.7kCMdné"));
    }

    #[test]
    fn reads_unstable_and_stable_field_names() {
        let unstable = raw_event(serde_json::json!({
            "msgtype": "m.image",
            "body": "a.png",
            "info": { "xyz.amorgan.blurhash": SAMPLE_HASH },
        }));
        let stable = raw_event(serde_json::json!({
            "msgtype": "m.image",
            "body": "a.png",
            "info": { "blurhash": SAMPLE_HASH },
        }));
        let malformed = raw_event(serde_json::json!({
            "msgtype": "m.image",
            "body": "a.png",
            "info": { "blurhash": "not a hash", "xyz.amorgan.blurhash": 42 },
        }));
        let missing = raw_event(serde_json::json!({ "msgtype": "m.image", "body": "a.png" }));

        assert_eq!(
            blurhash_from_raw_event(&unstable).as_deref(),
            Some(SAMPLE_HASH)
        );
        assert_eq!(
            blurhash_from_raw_event(&stable).as_deref(),
            Some(SAMPLE_HASH)
        );
        assert_eq!(blurhash_from_raw_event(&malformed), None);
        assert_eq!(blurhash_from_raw_event(&missing), None);
    }

    #[test]
    fn prefers_the_replacement_content_of_an_edit() {
        let edited = raw_event(serde_json::json!({
            "msgtype": "m.image",
            "body": "* a.png",
            "info": { "blurhash": SAMPLE_HASH },
            "m.new_content": {
                "msgtype": "m.image",
                "body": "a.png",
                "info": { "blurhash": "00TI:j" },
            },
        }));

        assert_eq!(blurhash_from_raw_event(&edited).as_deref(), Some("00TI:j"));
    }

    #[test]
    fn media_blurhash_prefers_the_edit_then_the_original_then_the_parsed_field() {
        const OTHER_HASH: &str = "00TI:j";
        let original = raw_event(serde_json::json!({
            "msgtype": "m.image",
            "body": "a.png",
            "info": { "xyz.amorgan.blurhash": SAMPLE_HASH },
        }));
        let edit = raw_event(serde_json::json!({
            "msgtype": "m.image",
            "body": "* b.png",
            "m.new_content": {
                "msgtype": "m.image",
                "body": "b.png",
                "info": { "blurhash": OTHER_HASH },
            },
        }));
        let caption_edit = raw_event(serde_json::json!({
            "msgtype": "m.image",
            "body": "* a.png",
            "m.new_content": { "msgtype": "m.image", "body": "a.png" },
        }));

        assert_eq!(
            media_blurhash([&edit, &original], None).as_deref(),
            Some(OTHER_HASH)
        );
        assert_eq!(
            media_blurhash([&caption_edit, &original], Some(OTHER_HASH)).as_deref(),
            Some(SAMPLE_HASH)
        );
        assert_eq!(
            media_blurhash([], Some(OTHER_HASH)).as_deref(),
            Some(OTHER_HASH)
        );
        assert_eq!(media_blurhash([], Some("not a hash")), None);
    }

    #[test]
    fn the_unstable_field_wins_over_the_stable_one() {
        let both = raw_event(serde_json::json!({
            "msgtype": "m.image",
            "body": "a.png",
            "info": { "xyz.amorgan.blurhash": SAMPLE_HASH, "blurhash": "00TI:j" },
        }));

        assert_eq!(blurhash_from_raw_event(&both).as_deref(), Some(SAMPLE_HASH));
    }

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
