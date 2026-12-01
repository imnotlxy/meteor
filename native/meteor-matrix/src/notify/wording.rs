//! The words of a notification, in the app's own translations: `build.rs`
//! takes them out of `lib/l10n/*.arb`, and they are put together here as the
//! app words the same preview in its room list (`MessagePreview.describe` in
//! `lib/models/message_preview.dart`), which
//! `test/services/notification_wording_test.dart` holds this to.
//!
//! Every process that shows a notification gets its words from here, so that
//! none of them words anything itself.

use meteor_dto::{
    MessagePreviewData, PushNotificationData, PushNotificationStatus, RoomEventData, RoomEventKind,
};
use std::sync::{Mutex, PoisonError};

mod strings {
    include!(concat!(env!("OUT_DIR"), "/notification_strings.rs"));
}

/// The app's name, which heads a notification that has no room to name.
const APP_NAME: &str = "Meteor";

/// The languages the system prefers, as the platform told this process.
static SYSTEM_LOCALES: Mutex<Option<String>> = Mutex::new(None);

/// Tells which languages the system prefers, best first and separated by
/// commas, as in `zh-Hans-CN,en-US`. The app tells the one its interface
/// shows; a process beside it tells what the platform says. Where nothing
/// was told, the locale of the environment counts.
pub fn set_system_locales(locales: &str) {
    let mut told = SYSTEM_LOCALES
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    *told = Some(locales.to_owned()).filter(|locales| !locales.trim().is_empty());
}

fn system_locales() -> Option<String> {
    let told = SYSTEM_LOCALES
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    told.clone().or_else(|| {
        ["LC_ALL", "LC_MESSAGES", "LANG"]
            .into_iter()
            .filter_map(|name| std::env::var(name).ok())
            .find(|value| !value.is_empty())
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Language {
    English,
    SimplifiedChinese,
}

impl Language {
    /// The app's language for one of the system's, as the app resolves it:
    /// any Chinese reads as the one Chinese there is.
    fn of_locale(locale: &str) -> Option<Self> {
        let language = locale
            .trim()
            .split(['-', '_', '.', '@'])
            .next()
            .unwrap_or_default();
        match language.to_ascii_lowercase().as_str() {
            "en" => Some(Self::English),
            "zh" => Some(Self::SimplifiedChinese),
            _ => None,
        }
    }

    fn strings(self) -> &'static [(&'static str, &'static str)] {
        match self {
            Self::English => strings::ENGLISH,
            Self::SimplifiedChinese => strings::SIMPLIFIED_CHINESE,
        }
    }
}

/// The app's translation in the language its settings name, or else the
/// first of the system's that the app has, falling back to English as the
/// app does.
pub(crate) struct Wording {
    language: Language,
}

impl Wording {
    /// `setting` is the `language` of the app's settings.
    pub(crate) fn of(setting: Option<&str>) -> Self {
        Self::for_language(setting, system_locales().as_deref())
    }

    pub(crate) fn for_language(setting: Option<&str>, system: Option<&str>) -> Self {
        let language = match setting {
            Some("zh_Hans") => Language::SimplifiedChinese,
            Some("en") => Language::English,
            _ => system
                .and_then(|locales| locales.split(',').find_map(Language::of_locale))
                .unwrap_or(Language::English),
        };
        Self { language }
    }

    fn template(&self, key: &str) -> &'static str {
        let find = |strings: &'static [(&'static str, &'static str)]| {
            strings
                .iter()
                .find(|(name, _)| *name == key)
                .map(|(_, text)| *text)
        };
        find(self.language.strings())
            .or_else(|| find(strings::ENGLISH))
            .unwrap_or_default()
    }

    fn text(&self, key: &str, arguments: &[(&str, &str)]) -> String {
        let mut filled = String::new();
        fill(self.template(key), arguments, &mut filled);
        filled
    }

    /// Fills in the words of `data`, which shows by them.
    pub(crate) fn word(&self, data: &mut PushNotificationData) {
        data.title = Some(self.title(data));
        data.body = Some(self.body(data, data.is_direct));
        data.text = Some(self.body(data, true));
    }

    /// The room's name, or the app's.
    fn title(&self, data: &PushNotificationData) -> String {
        match data.room_name.as_deref().map(str::trim) {
            Some(name) if !name.is_empty() => name.to_owned(),
            _ => APP_NAME.to_owned(),
        }
    }

    /// The sender is named in front in group rooms only: a direct chat is
    /// titled with its counterpart, and a room event names whoever caused it.
    /// An emote names its sender as part of the action, wherever it shows.
    fn body(&self, data: &PushNotificationData, omit_sender: bool) -> String {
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
        let text = match described.is_empty() {
            true => self.text("notificationNewMessage", &[]),
            false => described.to_owned(),
        };
        let is_emote = !described.is_empty()
            && matches!(
                data.preview,
                Some(MessagePreviewData::Text { is_emote: true, .. })
            );
        let is_room_event = matches!(data.preview, Some(MessagePreviewData::RoomEvent { .. }));
        let omit_sender = omit_sender || sender.is_empty() || sender == room_name || is_room_event;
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
        match data.is_mention {
            true => self.text("notificationMentionBody", &[("body", &body)]),
            false => body,
        }
    }

    /// One line for `preview`, as the room list words it.
    pub(crate) fn describe(&self, preview: &MessagePreviewData) -> String {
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
            P::Reaction {
                key,
                shortcode,
                message,
            } => {
                let custom = self.text("messageCustomEmoji", &[]);
                let reaction = match key.starts_with("mxc://") {
                    true => shortcode.as_deref().unwrap_or(&custom),
                    false => key,
                };
                let message = self.describe(message);
                self.text(
                    "messagePreviewReaction",
                    &[("reaction", reaction), ("message", &message)],
                )
            }
            P::Message => self.text("messagePreviewGeneric", &[]),
            P::RoomEvent { event } => self.describe_room_event(event),
        }
    }

    /// A membership, profile or room state change, told from where the user
    /// stands: as its sender, as the member it is about, or as neither.
    fn describe_room_event(&self, event: &RoomEventData) -> String {
        use RoomEventKind as K;
        let sender = event.sender_name.as_str();
        let target = event.target_name.as_deref().unwrap_or(sender);
        let by_sender = if event.sender_is_me { "you" } else { "other" };
        // A change of one's own membership is worded after the member, which
        // is the sender for all but forged events.
        let by_member = if event.target_is_me { "you" } else { "other" };
        let between = if event.sender_is_me {
            "sender"
        } else if event.target_is_me {
            "target"
        } else {
            "other"
        };
        let value = event.value.as_deref().unwrap_or_default();
        let of_member = |key| self.text(key, &[("perspective", by_member), ("name", target)]);
        let of_both = |key| {
            self.text(
                key,
                &[
                    ("perspective", between),
                    ("sender", sender),
                    ("target", target),
                ],
            )
        };
        let of_sender = |key| self.text(key, &[("perspective", by_sender), ("name", sender)]);
        let with_value = |key, name| {
            self.text(
                key,
                &[("perspective", by_sender), ("name", sender), (name, value)],
            )
        };
        let renamed = event.previous_value.as_deref().unwrap_or(sender);
        match event.kind {
            K::MemberJoined => of_member("roomEventMemberJoined"),
            K::MemberLeft => of_member("roomEventMemberLeft"),
            K::InvitationAccepted => of_member("roomEventInvitationAccepted"),
            K::InvitationRejected => of_member("roomEventInvitationRejected"),
            K::KnockRequested => of_member("roomEventKnockRequested"),
            K::KnockRetracted => of_member("roomEventKnockRetracted"),
            K::MemberInvited => of_both("roomEventMemberInvited"),
            K::InvitationRevoked => of_both("roomEventInvitationRevoked"),
            K::MemberKicked => of_both("roomEventMemberKicked"),
            K::MemberBanned => of_both("roomEventMemberBanned"),
            K::MemberUnbanned => of_both("roomEventMemberUnbanned"),
            K::MemberKickedAndBanned => of_both("roomEventMemberKickedAndBanned"),
            K::KnockAccepted => of_both("roomEventKnockAccepted"),
            K::KnockDenied => of_both("roomEventKnockDenied"),
            K::DisplayNameChanged => self.text(
                "roomEventDisplayNameChanged",
                &[
                    ("perspective", by_sender),
                    ("name", renamed),
                    ("newName", value),
                ],
            ),
            K::DisplayNameRemoved => self.text(
                "roomEventDisplayNameRemoved",
                &[("perspective", by_sender), ("name", renamed)],
            ),
            K::AvatarChanged => of_sender("roomEventAvatarChanged"),
            K::AvatarRemoved => of_sender("roomEventAvatarRemoved"),
            K::RoomCreated => of_sender("roomEventRoomCreated"),
            K::RoomNameChanged => with_value("roomEventRoomNameChanged", "roomName"),
            K::RoomNameRemoved => of_sender("roomEventRoomNameRemoved"),
            K::TopicChanged => with_value("roomEventTopicChanged", "topic"),
            K::TopicRemoved => of_sender("roomEventTopicRemoved"),
            K::RoomAvatarChanged => of_sender("roomEventRoomAvatarChanged"),
            K::RoomAvatarRemoved => of_sender("roomEventRoomAvatarRemoved"),
            K::EncryptionEnabled => of_sender("roomEventEncryptionEnabled"),
            K::MessagePinned => of_sender("roomEventMessagePinned"),
            K::MessageUnpinned => of_sender("roomEventMessageUnpinned"),
            K::PinnedMessagesChanged => of_sender("roomEventPinnedMessagesChanged"),
        }
    }
}

/// Fills in an ICU message of the kinds the app's strings are: text with
/// `{name}` arguments and `{name, select, a{...} other{...}}`, whose cases
/// are such messages themselves. What an argument says is never read as a
/// message, so a room named `{sender}` stays that.
fn fill(template: &str, arguments: &[(&str, &str)], filled: &mut String) {
    let argument = |name: &str| {
        arguments
            .iter()
            .find(|(key, _)| *key == name)
            .map(|(_, value)| *value)
    };
    let mut rest = template;
    while let Some(open) = rest.find('{') {
        filled.push_str(&rest[..open]);
        let Some(length) = braced(&rest[open..]) else {
            filled.push_str(&rest[open..]);
            return;
        };
        let inner = &rest[open + 1..open + length - 1];
        rest = &rest[open + length..];
        match inner.split_once(',') {
            None => match argument(inner.trim()) {
                Some(value) => filled.push_str(value),
                None => {
                    filled.push('{');
                    filled.push_str(inner);
                    filled.push('}');
                }
            },
            Some((name, select)) => {
                let cases = select
                    .trim_start()
                    .strip_prefix("select")
                    .and_then(|cases| cases.trim_start().strip_prefix(','))
                    .unwrap_or_default();
                let wanted = argument(name.trim()).unwrap_or("other");
                let chosen = select_case(cases, wanted).or_else(|| select_case(cases, "other"));
                fill(chosen.unwrap_or_default(), arguments, filled);
            }
        }
    }
    filled.push_str(rest);
}

/// How long the braces `text` starts with are, with all between them.
fn braced(text: &str) -> Option<usize> {
    let mut depth = 0_usize;
    for (at, character) in text.char_indices() {
        match character {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if depth == 0 {
                    return Some(at + 1);
                }
            }
            _ => {}
        }
    }
    None
}

/// The message of `wanted` among `a{...} b{...}` cases.
fn select_case<'a>(cases: &'a str, wanted: &str) -> Option<&'a str> {
    let mut rest = cases;
    while let Some(open) = rest.find('{') {
        let key = rest[..open].trim();
        let length = braced(&rest[open..])?;
        if key == wanted {
            return Some(&rest[open + 1..open + length - 1]);
        }
        rest = &rest[open + length..];
    }
    None
}

#[cfg(test)]
#[path = "wording_tests.rs"]
mod tests;
