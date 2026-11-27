//! The app's words for a notification.

use super::{Wording, fill};
use meteor_dto::{MessagePreviewData, PushNotificationData, PushNotificationStatus};

fn event(preview: MessagePreviewData) -> PushNotificationData {
    let mut data = PushNotificationData::failed("!room:localhost", "$event", "test");
    data.status = PushNotificationStatus::Event;
    data.error = None;
    data.room_name = Some("Launch".to_owned());
    data.sender_name = Some("Ada".to_owned());
    data.preview = Some(preview);
    data
}

fn text(body: &str) -> MessagePreviewData {
    MessagePreviewData::Text {
        body: body.to_owned(),
        spans: Vec::new(),
        is_emote: false,
    }
}

#[test]
fn follows_the_language_of_the_settings_and_else_the_systems() {
    let failed = PushNotificationData::failed("!room:localhost", "$event", "test");
    let body = |setting, system| Wording::for_language(setting, system).body(&failed);

    assert_eq!(body(Some("zh_Hans"), Some("en_US.UTF-8")), "你有一条新消息");
    assert_eq!(
        body(Some("en"), Some("zh_CN.UTF-8")),
        "You have a new message"
    );
    assert_eq!(body(Some("system"), Some("zh_CN.UTF-8")), "你有一条新消息");
    assert_eq!(body(None, Some("de_DE.UTF-8")), "You have a new message");
    assert_eq!(body(None, None), "You have a new message");
}

#[test]
fn names_the_sender_in_a_group_but_not_in_a_direct_chat() {
    let english = Wording::for_language(Some("en"), None);
    let mut data = event(text("Lift-off"));
    assert_eq!(english.body(&data), "Ada: Lift-off");

    data.is_direct = true;
    assert_eq!(english.body(&data), "Lift-off");

    let chinese = Wording::for_language(Some("zh_Hans"), None);
    data.is_direct = false;
    assert_eq!(chinese.body(&data), "Ada：Lift-off");
}

#[test]
fn an_emote_names_its_sender_in_front_and_a_mention_is_marked() {
    let english = Wording::for_language(Some("en"), None);
    let mut data = event(MessagePreviewData::Text {
        body: "waves".to_owned(),
        spans: Vec::new(),
        is_emote: true,
    });
    data.is_direct = true;
    assert_eq!(english.body(&data), "* Ada waves");

    data.is_mention = true;
    assert_eq!(english.body(&data), "@ * Ada waves");
}

#[test]
fn words_media_and_calls_as_the_app_does() {
    let english = Wording::for_language(Some("en"), None);
    let chinese = Wording::for_language(Some("zh_Hans"), None);
    let body = |wording: &Wording, preview| {
        let mut data = event(preview);
        data.is_direct = true;
        wording.body(&data)
    };

    assert_eq!(
        body(
            &english,
            MessagePreviewData::File {
                name: "plan.pdf".to_owned()
            }
        ),
        "File: plan.pdf"
    );
    assert_eq!(
        body(
            &chinese,
            MessagePreviewData::File {
                name: "plan.pdf".to_owned()
            }
        ),
        "文件：plan.pdf"
    );
    assert_eq!(
        body(
            &english,
            MessagePreviewData::Image {
                caption: None,
                thumbnail: None
            }
        ),
        "Image"
    );
    assert_eq!(
        body(&english, MessagePreviewData::Call { is_video: true }),
        "Video call"
    );
    assert_eq!(
        body(&english, MessagePreviewData::Call { is_video: false }),
        "Voice call"
    );
    assert_eq!(
        body(&chinese, MessagePreviewData::Call { is_video: true }),
        "视频通话"
    );
    assert_eq!(body(&english, MessagePreviewData::Message), "Message");
    assert_eq!(body(&english, text("  ")), "New message");
}

#[test]
fn the_title_is_the_rooms_name_or_the_apps() {
    let english = Wording::for_language(Some("en"), None);
    let mut data = event(text("hi"));
    assert_eq!(english.title(&data), "Launch");

    data.room_name = Some(" ".to_owned());
    assert_eq!(english.title(&data), "Meteor");
}

#[test]
fn fills_arguments_and_selects() {
    assert_eq!(fill("{a}: {b}", &[("a", "x"), ("b", "y")]), "x: y");
    assert_eq!(
        fill(
            "{kind, select, video{Video call} other{Voice call}}",
            &[("kind", "video")]
        ),
        "Video call"
    );
    assert_eq!(
        fill(
            "{kind, select, video{Video call} other{Voice call}}",
            &[("kind", "voice")]
        ),
        "Voice call"
    );
}

/// The app's translations have every string used here, so none falls back
/// to English or to nothing unnoticed.
#[test]
fn every_string_used_is_translated() {
    for source in [super::ENGLISH, super::SIMPLIFIED_CHINESE] {
        let strings = super::arb(source);
        for key in [
            "notificationGenericBody",
            "notificationNewMessage",
            "notificationSenderBody",
            "notificationMentionBody",
            "messageEmote",
            "messagePreviewImage",
            "messagePreviewVideo",
            "messagePreviewAudio",
            "messagePreviewVoiceMessage",
            "messagePreviewFile",
            "messagePreviewStickerWithDescription",
            "messagePreviewSticker",
            "messagePreviewPoll",
            "messagePreviewUnableToDecrypt",
            "messagePreviewEncrypted",
            "messagePreviewDeleted",
            "messagePreviewIncomingCall",
            "messagePreviewCall",
            "messagePreviewSending",
            "roomTileInvitedYou",
            "messagePreviewGeneric",
        ] {
            assert!(
                strings.get(key).is_some_and(|value| value.is_string()),
                "{key}"
            );
        }
    }
}
