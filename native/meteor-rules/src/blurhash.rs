//! Which blurhash a media message shows: validation and the fields senders
//! put it in. Encoding stays with the media pipeline.

use ruma::{events::AnySyncTimelineEvent, serde::Raw};
use serde::Deserialize;

const BASE83_ALPHABET: &[u8] =
    b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~";

/// Checks the structure without decoding: every character is base83 and the
/// length matches the component counts encoded in the first character. Dart
/// decodes what passes here without checking it again.
pub fn is_valid_blurhash(hash: &str) -> bool {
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

pub fn valid_blurhash(hash: Option<&str>) -> Option<String> {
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
pub fn media_blurhash<'a>(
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
    use super::{blurhash_from_raw_event, is_valid_blurhash, media_blurhash};
    use ruma::serde::Raw;

    const SAMPLE_HASH: &str = "LEHV6nWB2yk8pyo0adR*.7kCMdnj";

    fn raw_event(content: serde_json::Value) -> Raw<ruma::events::AnySyncTimelineEvent> {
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
        assert!(is_valid_blurhash("00TI:j"));
        assert!(!is_valid_blurhash(&format!("{SAMPLE_HASH}0")));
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
}
