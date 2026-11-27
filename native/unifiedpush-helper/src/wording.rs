//! The words of a notification, taken from the app's own translations
//! (`lib/l10n/*.arb`, built in here) and put together as the app does in
//! `notificationBody` (`lib/services/notification_text.dart`) and
//! `MessagePreview.describe`. Room events, which take wording only the app
//! has, read as a message, as in the notification service extension of
//! iOS and macOS.

use meteor_dto::{MessagePreviewData, PushNotificationData, PushNotificationStatus};
use serde_json::{Map, Value};

const ENGLISH: &str = include_str!("../../../lib/l10n/app_en.arb");
const SIMPLIFIED_CHINESE: &str = include_str!("../../../lib/l10n/app_zh_Hans.arb");

/// The app's translation in the language its settings name, or else that of
/// the system, falling back to English as the app does.
pub struct Wording {
    strings: Map<String, Value>,
    english: Map<String, Value>,
}

impl Wording {
    pub fn for_language(setting: Option<&str>, system: Option<&str>) -> Self {
        let chinese = match setting {
            Some("zh_Hans") => true,
            Some("en") => false,
            _ => system.is_some_and(|locale| locale.starts_with("zh")),
        };
        let english = arb(ENGLISH);
        Self {
            strings: if chinese {
                arb(SIMPLIFIED_CHINESE)
            } else {
                english.clone()
            },
            english,
        }
    }

    /// The language the system's locale variables name.
    pub fn system_locale() -> Option<String> {
        ["LC_ALL", "LC_MESSAGES", "LANG"]
            .into_iter()
            .filter_map(|name| std::env::var(name).ok())
            .find(|value| !value.is_empty())
    }

    fn text(&self, key: &str, arguments: &[(&str, &str)]) -> String {
        let template = self
            .strings
            .get(key)
            .or_else(|| self.english.get(key))
            .and_then(Value::as_str)
            .unwrap_or_default();
        fill(template, arguments)
    }

    /// The notification's title: the room's name, or the app's.
    pub fn title(&self, data: &PushNotificationData) -> String {
        match data.room_name.as_deref().map(str::trim) {
            Some(name) if !name.is_empty() => name.to_owned(),
            _ => "Meteor".to_owned(),
        }
    }

    /// The notification's text, as `PushNotificationContent.displayBody`.
    pub fn body(&self, data: &PushNotificationData) -> String {
        if data.status != PushNotificationStatus::Event {
            return self.text("notificationGenericBody", &[]);
        }
        let sender = data
            .sender_name
            .as_deref()
            .or(data.sender_id.as_deref())
            .unwrap_or_default()
            .trim();
        let room_name = data.room_name.as_deref().unwrap_or_default().trim();
        let described = data
            .preview
            .as_ref()
            .map(|preview| self.describe(preview))
            .unwrap_or_default();
        let described = described.trim();
        let text = if described.is_empty() {
            self.text("notificationNewMessage", &[])
        } else {
            described.to_owned()
        };
        let is_emote = !described.is_empty()
            && matches!(
                data.preview,
                Some(MessagePreviewData::Text { is_emote: true, .. })
            );
        let is_room_event = matches!(data.preview, Some(MessagePreviewData::RoomEvent { .. }));
        let omit_sender =
            data.is_direct || sender.is_empty() || sender == room_name || is_room_event;
        let body = if is_emote && !sender.is_empty() {
            self.text("messageEmote", &[("sender", sender), ("message", &text)])
        } else if omit_sender {
            text
        } else {
            self.text(
                "notificationSenderBody",
                &[("sender", sender), ("message", &text)],
            )
        };
        if data.is_mention {
            self.text("notificationMentionBody", &[("body", &body)])
        } else {
            body
        }
    }

    fn describe(&self, preview: &MessagePreviewData) -> String {
        use MessagePreviewData as P;
        match preview {
            P::Text { body, .. } => body.clone(),
            P::Image { caption, .. } => caption
                .clone()
                .unwrap_or_else(|| self.text("messagePreviewImage", &[])),
            P::Video { caption, .. } => caption
                .clone()
                .unwrap_or_else(|| self.text("messagePreviewVideo", &[])),
            P::Audio => self.text("messagePreviewAudio", &[]),
            P::VoiceMessage => self.text("messagePreviewVoiceMessage", &[]),
            P::File { name } => self.text("messagePreviewFile", &[("fileName", name)]),
            P::Sticker {
                body: Some(description),
                ..
            } => self.text(
                "messagePreviewStickerWithDescription",
                &[("description", description)],
            ),
            P::Sticker { body: None, .. } => self.text("messagePreviewSticker", &[]),
            P::Poll { question } => self.text("messagePreviewPoll", &[("question", question)]),
            P::UnableToDecrypt => self.text("messagePreviewUnableToDecrypt", &[]),
            P::Encrypted => self.text("messagePreviewEncrypted", &[]),
            P::Deleted => self.text("messagePreviewDeleted", &[]),
            P::IncomingCall => self.text("messagePreviewIncomingCall", &[]),
            P::Call { is_video } => self.text(
                "messagePreviewCall",
                &[("kind", if *is_video { "video" } else { "voice" })],
            ),
            P::Sending => self.text("messagePreviewSending", &[]),
            P::Invitation => self.text("roomTileInvitedYou", &[]),
            P::Reaction { .. } | P::Message | P::RoomEvent { .. } => {
                self.text("messagePreviewGeneric", &[])
            }
        }
    }
}

fn arb(source: &str) -> Map<String, Value> {
    match serde_json::from_str(source) {
        Ok(Value::Object(entries)) => entries,
        _ => Map::new(),
    }
}

/// Fills in an ICU message of the kinds the notification's strings use:
/// `{name}` arguments and one `{name, select, a{...} other{...}}`.
fn fill(template: &str, arguments: &[(&str, &str)]) -> String {
    let argument = |name: &str| {
        arguments
            .iter()
            .find(|(key, _)| *key == name)
            .map(|(_, value)| *value)
    };
    if let Some(inner) = template
        .strip_prefix('{')
        .and_then(|rest| rest.strip_suffix('}'))
        && let [name, "select", cases] = inner.splitn(3, ',').map(str::trim).collect::<Vec<_>>()[..]
    {
        let wanted = argument(name).unwrap_or("other");
        let chosen = select_case(cases, wanted).or_else(|| select_case(cases, "other"));
        return fill(chosen.unwrap_or_default(), arguments);
    }
    let mut filled = template.to_owned();
    for (name, value) in arguments {
        filled = filled.replace(&format!("{{{name}}}"), value);
    }
    filled
}

/// The text of `wanted` among `a{...} b{...}` cases, which hold no braces.
fn select_case<'a>(cases: &'a str, wanted: &str) -> Option<&'a str> {
    let mut rest = cases;
    while let Some(open) = rest.find('{') {
        let key = rest[..open].trim();
        let close = rest[open..].find('}')? + open;
        if key == wanted {
            return Some(&rest[open + 1..close]);
        }
        rest = &rest[close + 1..];
    }
    None
}

#[cfg(test)]
#[path = "wording_tests.rs"]
mod tests;
