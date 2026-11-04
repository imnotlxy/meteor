//! What senders say about a media message's motion, which ruma does not
//! parse: whether an image is animated (MSC4230) and whether a video stands
//! in for a GIF, as bridges mark the clips they convert from GIFs.

use matrix_sdk::ruma::{events::AnySyncTimelineEvent, serde::Raw};
use serde::Deserialize;
use serde_json::{Map, Value};

/// The unstable name is what Element Web sends; the stable one is read too
/// for clients that already use it.
const IS_ANIMATED_FIELDS: [&str; 2] = ["is_animated", "org.matrix.msc4230.is_animated"];

/// mautrix bridges (Telegram, WhatsApp, Signal) set `fi.mau.gif` on videos
/// converted from GIFs; mautrix-telegram also sets `fi.mau.loop` and
/// `fi.mau.autoplay` on them, which say the same of any clip.
const LOOPING_VIDEO_FIELDS: [&str; 3] = ["fi.mau.gif", "fi.mau.loop", "fi.mau.autoplay"];

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(in crate::client) struct MediaAnimationHints {
    /// `None` when the sender did not say, which leaves it to the mimetype.
    pub(in crate::client) is_animated: Option<bool>,
    /// Whether the video is meant to loop silently like a GIF.
    pub(in crate::client) loops: bool,
}

#[derive(Deserialize)]
struct RawMediaContent {
    info: Option<Map<String, Value>>,
    #[serde(rename = "m.new_content")]
    new_content: Option<Box<RawMediaContent>>,
}

impl RawMediaContent {
    /// The replacement content of an edit is what is shown, so its info comes
    /// before the edit's own fallback content.
    fn info(&self) -> Option<&Map<String, Value>> {
        self.new_content
            .as_ref()
            .and_then(|content| content.info())
            .or(self.info.as_ref())
    }
}

fn hints_from_info(info: &Map<String, Value>) -> MediaAnimationHints {
    let flag = |name: &str| info.get(name).and_then(Value::as_bool);
    MediaAnimationHints {
        is_animated: IS_ANIMATED_FIELDS.into_iter().find_map(flag),
        loops: LOOPING_VIDEO_FIELDS
            .into_iter()
            .any(|name| flag(name) == Some(true)),
    }
}

fn hints_from_raw_event(raw: &Raw<AnySyncTimelineEvent>) -> Option<MediaAnimationHints> {
    let content = raw.get_field::<RawMediaContent>("content").ok().flatten()?;
    content.info().map(hints_from_info)
}

/// Read from the latest edit first, which the timeline shows in place of the
/// original, then from the original. Local echoes have no JSON and so no
/// hints.
pub(in crate::client) fn media_animation_hints<'a>(
    events_newest_first: impl IntoIterator<Item = &'a Raw<AnySyncTimelineEvent>>,
) -> MediaAnimationHints {
    events_newest_first
        .into_iter()
        .find_map(hints_from_raw_event)
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::{MediaAnimationHints, media_animation_hints};
    use matrix_sdk::ruma::{events::AnySyncTimelineEvent, serde::Raw};

    fn raw_event(content: serde_json::Value) -> Raw<AnySyncTimelineEvent> {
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
    fn reads_msc4230_flag_by_either_name() {
        let unstable = raw_event(serde_json::json!({
            "msgtype": "m.image",
            "info": { "org.matrix.msc4230.is_animated": false },
        }));
        let stable = raw_event(serde_json::json!({
            "msgtype": "m.image",
            "info": { "is_animated": true },
        }));

        assert_eq!(media_animation_hints([&unstable]).is_animated, Some(false));
        assert_eq!(media_animation_hints([&stable]).is_animated, Some(true));
    }

    #[test]
    fn marks_bridged_gif_videos_as_looping() {
        for field in ["fi.mau.gif", "fi.mau.loop", "fi.mau.autoplay"] {
            let event = raw_event(serde_json::json!({
                "msgtype": "m.video",
                "info": { field: true, "fi.mau.no_audio": true },
            }));
            assert!(media_animation_hints([&event]).loops, "{field}");
        }
    }

    #[test]
    fn ignores_missing_or_malformed_flags() {
        let plain = raw_event(serde_json::json!({ "msgtype": "m.video", "info": {} }));
        let malformed = raw_event(serde_json::json!({
            "msgtype": "m.video",
            "info": { "fi.mau.gif": "yes", "is_animated": 1 },
        }));
        let no_info = raw_event(serde_json::json!({ "msgtype": "m.video" }));

        for event in [&plain, &malformed, &no_info] {
            assert_eq!(
                media_animation_hints([event]),
                MediaAnimationHints::default()
            );
        }
    }

    #[test]
    fn prefers_the_latest_edit_and_its_new_content() {
        let original = raw_event(serde_json::json!({
            "msgtype": "m.video",
            "info": { "fi.mau.gif": true },
        }));
        let edit = raw_event(serde_json::json!({
            "msgtype": "m.video",
            "info": { "fi.mau.gif": true },
            "m.new_content": { "msgtype": "m.video", "info": {} },
        }));

        assert!(!media_animation_hints([&edit, &original]).loops);
        assert!(media_animation_hints([&original]).loops);
    }
}
