use super::{Language, Wording, fill, strings};
use meteor_dto::{
    MessagePreviewData, PushNotificationData, PushNotificationStatus, RoomEventData, RoomEventKind,
};
use serde_json::{Value, json};

/// What each preview reads as in each language, which the app's own wording
/// is held to as well (`test/services/notification_wording_test.dart`).
/// `UPDATE_NOTIFICATION_WORDING=1` writes it anew.
const GOLDEN: &str = include_str!("fixtures/wording.json");

fn event(preview: MessagePreviewData) -> PushNotificationData {
    let mut data =
        PushNotificationData::empty(PushNotificationStatus::Event, "!room:localhost", "$event");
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

fn english() -> Wording {
    Wording::for_language(Some("en"), None)
}

fn chinese() -> Wording {
    Wording::for_language(Some("zh_Hans"), None)
}

fn filled(template: &str, arguments: &[(&str, &str)]) -> String {
    let mut filled = String::new();
    fill(template, arguments, &mut filled);
    filled
}

#[test]
fn follows_the_language_of_the_settings_and_else_the_systems() {
    let failed = PushNotificationData::failed("!room:localhost", "$event", "test");
    let body =
        |setting, system| Wording::for_language(setting, system).body(&failed, failed.is_direct);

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
fn of_the_systems_languages_the_first_the_app_has_counts() {
    let language = |system| Wording::for_language(None, Some(system)).language;

    assert_eq!(
        language("fr-FR,zh-Hant-TW,en-US"),
        Language::SimplifiedChinese
    );
    assert_eq!(language("en-GB,zh-Hans-CN"), Language::English);
    assert_eq!(language("fr-FR,de-DE"), Language::English);
    assert_eq!(language("zh_CN.UTF-8"), Language::SimplifiedChinese);
    assert_eq!(language("zhx"), Language::English);
}

#[test]
fn names_the_sender_in_a_group_but_not_in_a_direct_chat() {
    let mut data = event(text("Lift-off"));
    assert_eq!(english().body(&data, data.is_direct), "Ada: Lift-off");

    data.is_direct = true;
    assert_eq!(english().body(&data, data.is_direct), "Lift-off");

    data.is_direct = false;
    assert_eq!(chinese().body(&data, data.is_direct), "Ada：Lift-off");
}

/// "You" is what the user's own messages go by elsewhere, and still the name
/// of whoever chose it.
#[test]
fn keeps_the_name_of_a_member_called_you() {
    let mut data = event(text("hi"));
    data.sender_name = Some("You".to_owned());

    assert_eq!(english().body(&data, false), "You: hi");
    assert_eq!(chinese().body(&data, false), "You：hi");
}

#[test]
fn leaves_out_a_sender_the_title_names_or_that_is_unknown() {
    let mut data = event(text("Lift-off"));
    data.sender_name = Some(" Launch ".to_owned());
    assert_eq!(english().body(&data, false), "Lift-off");

    data.sender_name = None;
    data.sender_id = Some("@ada:localhost".to_owned());
    assert_eq!(english().body(&data, false), "@ada:localhost: Lift-off");

    data.sender_id = None;
    assert_eq!(english().body(&data, false), "Lift-off");
}

#[test]
fn an_emote_names_its_sender_in_front_and_a_mention_is_marked() {
    let mut data = event(MessagePreviewData::Text {
        body: "waves".to_owned(),
        spans: Vec::new(),
        is_emote: true,
    });
    assert_eq!(english().body(&data, false), "* Ada waves");
    data.is_direct = true;
    assert_eq!(english().body(&data, true), "* Ada waves");
    assert_eq!(chinese().body(&data, true), "* Ada waves");

    data.is_mention = true;
    assert_eq!(english().body(&data, true), "@ * Ada waves");
}

#[test]
fn words_media_and_calls_as_the_app_does() {
    let body = |wording: &Wording, preview| wording.body(&event(preview), true);
    let file = || MessagePreviewData::File {
        name: "plan.pdf".to_owned(),
    };

    assert_eq!(body(&english(), file()), "File: plan.pdf");
    assert_eq!(body(&chinese(), file()), "文件：plan.pdf");
    assert_eq!(
        body(
            &english(),
            MessagePreviewData::Image {
                caption: None,
                thumbnail: None
            }
        ),
        "Image"
    );
    assert_eq!(
        body(&english(), MessagePreviewData::Call { is_video: true }),
        "Video call"
    );
    assert_eq!(
        body(&english(), MessagePreviewData::Call { is_video: false }),
        "Voice call"
    );
    assert_eq!(
        body(&chinese(), MessagePreviewData::Call { is_video: true }),
        "视频通话"
    );
    assert_eq!(body(&english(), MessagePreviewData::Message), "Message");
    assert_eq!(body(&english(), text("  ")), "New message");
}

#[test]
fn a_room_event_names_who_caused_it_and_no_sender_in_front() {
    let invited = |sender_is_me, target_is_me| MessagePreviewData::RoomEvent {
        event: RoomEventData {
            kind: RoomEventKind::MemberInvited,
            sender_name: "Ada".to_owned(),
            sender_is_me,
            target_name: Some("Grace".to_owned()),
            target_is_me,
            target_id: None,
            value: None,
            previous_value: None,
        },
    };
    let body = |preview| english().body(&event(preview), false);

    assert_eq!(body(invited(false, false)), "Ada invited Grace");
    assert_eq!(
        chinese().body(&event(invited(false, false)), false),
        "Ada 邀请了 Grace"
    );
    let image = MessagePreviewData::Image {
        caption: None,
        thumbnail: None,
    };
    assert_eq!(body(image), "Ada: Image");
    assert_eq!(body(invited(true, false)), "You invited Grace");
    assert_eq!(body(invited(false, true)), "Ada invited you");
    assert_eq!(
        chinese().body(&event(invited(false, false)), false),
        chinese().describe(&invited(false, false))
    );
}

#[test]
fn the_words_of_a_push_that_shows_are_all_filled_in() {
    let mut data = event(text("Lift-off"));
    data.is_mention = true;
    english().word(&mut data);

    assert_eq!(data.title.as_deref(), Some("Launch"));
    assert_eq!(data.body.as_deref(), Some("@ Ada: Lift-off"));
    assert_eq!(data.text.as_deref(), Some("@ Lift-off"));
}

#[test]
fn the_title_is_the_rooms_name_or_the_apps() {
    let mut data = event(text("hi"));
    assert_eq!(english().title(&data), "Launch");

    data.room_name = Some(" ".to_owned());
    assert_eq!(english().title(&data), "Meteor");
}

#[test]
fn fills_arguments_and_selects() {
    assert_eq!(filled("{a}: {b}", &[("a", "x"), ("b", "y")]), "x: y");
    let call = "{kind, select, video{Video call} other{Voice call}}";
    assert_eq!(filled(call, &[("kind", "video")]), "Video call");
    assert_eq!(filled(call, &[("kind", "voice")]), "Voice call");
}

#[test]
fn fills_the_arguments_of_the_case_selected() {
    let joined = "{perspective, select, you{You joined} other{{name} joined {where}}}!";
    assert_eq!(
        filled(
            joined,
            &[("perspective", "other"), ("name", "Ada"), ("where", "us")]
        ),
        "Ada joined us!"
    );
    assert_eq!(filled(joined, &[("perspective", "you")]), "You joined!");
}

#[test]
fn what_an_argument_says_is_not_read_as_a_message() {
    assert_eq!(
        filled(
            "{sender}: {message}",
            &[("sender", "{message}"), ("message", "hi")]
        ),
        "{message}: hi"
    );
    assert_eq!(filled("{unknown} and {", &[]), "{unknown} and {");
}

/// The app's translations have every string used here, so none falls back
/// to English or to nothing unnoticed.
#[test]
fn every_string_is_translated() {
    for (name, _) in strings::ENGLISH {
        let translated = strings::SIMPLIFIED_CHINESE
            .iter()
            .any(|(translated, _)| translated == name);
        assert!(translated, "{name}");
    }
    for key in [
        "notificationGenericBody",
        "notificationNewMessage",
        "notificationSenderBody",
        "notificationMentionBody",
        "messageEmote",
        "messageCustomEmoji",
        "messagePreviewReaction",
        "roomTileInvitedYou",
        "roomEventGeneric",
    ] {
        assert!(!english().template(key).is_empty(), "{key}");
    }
}

const KINDS: [RoomEventKind; 29] = [
    RoomEventKind::MemberJoined,
    RoomEventKind::MemberLeft,
    RoomEventKind::MemberInvited,
    RoomEventKind::InvitationAccepted,
    RoomEventKind::InvitationRejected,
    RoomEventKind::InvitationRevoked,
    RoomEventKind::MemberKicked,
    RoomEventKind::MemberBanned,
    RoomEventKind::MemberUnbanned,
    RoomEventKind::MemberKickedAndBanned,
    RoomEventKind::KnockRequested,
    RoomEventKind::KnockAccepted,
    RoomEventKind::KnockRetracted,
    RoomEventKind::KnockDenied,
    RoomEventKind::DisplayNameChanged,
    RoomEventKind::DisplayNameRemoved,
    RoomEventKind::AvatarChanged,
    RoomEventKind::AvatarRemoved,
    RoomEventKind::RoomCreated,
    RoomEventKind::RoomNameChanged,
    RoomEventKind::RoomNameRemoved,
    RoomEventKind::TopicChanged,
    RoomEventKind::TopicRemoved,
    RoomEventKind::RoomAvatarChanged,
    RoomEventKind::RoomAvatarRemoved,
    RoomEventKind::EncryptionEnabled,
    RoomEventKind::MessagePinned,
    RoomEventKind::MessageUnpinned,
    RoomEventKind::PinnedMessagesChanged,
];

fn previews() -> Vec<MessagePreviewData> {
    let mut previews = vec![
        text("hi there"),
        MessagePreviewData::Image {
            caption: Some("Sunset".to_owned()),
            thumbnail: None,
        },
        MessagePreviewData::Image {
            caption: None,
            thumbnail: None,
        },
        MessagePreviewData::Video {
            caption: Some("Launch".to_owned()),
            thumbnail: None,
        },
        MessagePreviewData::Video {
            caption: None,
            thumbnail: None,
        },
        MessagePreviewData::Audio,
        MessagePreviewData::VoiceMessage,
        MessagePreviewData::File {
            name: "report.pdf".to_owned(),
        },
        MessagePreviewData::Sticker {
            body: Some("👍".to_owned()),
            thumbnail: None,
        },
        MessagePreviewData::Sticker {
            body: None,
            thumbnail: None,
        },
        MessagePreviewData::Poll {
            question: "Lunch?".to_owned(),
        },
        MessagePreviewData::UnableToDecrypt,
        MessagePreviewData::Encrypted,
        MessagePreviewData::Deleted,
        MessagePreviewData::IncomingCall,
        MessagePreviewData::Call { is_video: true },
        MessagePreviewData::Call { is_video: false },
        MessagePreviewData::Sending,
        MessagePreviewData::Invitation,
        MessagePreviewData::Message,
        MessagePreviewData::Reaction {
            key: "👍".to_owned(),
            shortcode: None,
            message: Box::new(text("hi")),
        },
        MessagePreviewData::Reaction {
            key: "mxc://localhost/party".to_owned(),
            shortcode: Some(":party:".to_owned()),
            message: Box::new(MessagePreviewData::Audio),
        },
        MessagePreviewData::Reaction {
            key: "mxc://localhost/party".to_owned(),
            shortcode: None,
            message: Box::new(text("hi")),
        },
    ];
    for kind in KINDS {
        for (sender_is_me, target_is_me) in [(false, false), (true, false), (false, true)] {
            for previous_value in [None, Some("Countess".to_owned())] {
                previews.push(MessagePreviewData::RoomEvent {
                    event: RoomEventData {
                        kind,
                        sender_name: "Ada".to_owned(),
                        sender_is_me,
                        target_name: Some("Grace".to_owned()),
                        target_is_me,
                        target_id: None,
                        value: Some("Engines".to_owned()),
                        previous_value,
                    },
                });
            }
        }
    }
    previews
}

fn worded() -> Result<Value, serde_json::Error> {
    let mut samples = Vec::new();
    for (locale, wording) in [("en", english()), ("zh_Hans", chinese())] {
        for preview in previews() {
            samples.push(json!({
                "locale": locale,
                "described": wording.describe(&preview),
                "preview": serde_json::to_value(&preview)?,
            }));
        }
    }
    Ok(Value::Array(samples))
}

#[test]
fn previews_read_as_the_golden_wording_shared_with_the_app()
-> Result<(), Box<dyn std::error::Error>> {
    let worded = worded()?;
    if std::env::var_os("UPDATE_NOTIFICATION_WORDING").is_some() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/src/notify/fixtures/wording.json"
        );
        std::fs::write(path, serde_json::to_string_pretty(&worded)? + "\n")?;
        return Ok(());
    }
    let golden: Value = serde_json::from_str(GOLDEN)?;
    assert_eq!(worded, golden);
    Ok(())
}

#[test]
fn every_kind_of_room_event_is_worded_in_every_language() {
    for wording in [english(), chinese()] {
        for preview in previews() {
            let described = wording.describe(&preview);
            assert!(!described.is_empty(), "{preview:?}");
            assert!(!described.contains(['{', '}']), "{preview:?}: {described}");
        }
    }
}
