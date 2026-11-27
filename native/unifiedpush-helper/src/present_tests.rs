//! Which resolved pushes show, by the app's rules.

use super::{Shown, Target, shown};
use crate::{settings::Settings, wording::Wording};
use meteor_dto::{
    GatewayPushData, MessagePreviewData, PushNotificationData, PushNotificationStatus,
};

fn push(account: Option<&str>) -> GatewayPushData {
    GatewayPushData {
        room_id: "!room:localhost".to_owned(),
        event_id: "$event".to_owned(),
        account_id: account.map(str::to_owned),
        unread_count: None,
    }
}

fn resolved(status: PushNotificationStatus, is_mention: bool) -> PushNotificationData {
    let mut data = PushNotificationData::failed("!room:localhost", "$event", "test");
    data.status = status;
    data.error = None;
    data.room_name = Some("Launch".to_owned());
    data.sender_name = Some("Ada".to_owned());
    data.preview = Some(MessagePreviewData::Text {
        body: "Lift-off".to_owned(),
        spans: Vec::new(),
        is_emote: false,
    });
    data.is_mention = is_mention;
    data
}

fn english() -> Wording {
    Wording::for_language(Some("en"), None)
}

#[test]
fn shows_an_event_in_its_rooms_place_with_what_opens_it() {
    let shown = shown(
        &push(Some("acc")),
        &resolved(PushNotificationStatus::Event, false),
        &Settings::default(),
        &english(),
    );

    assert_eq!(
        shown,
        Some(Shown {
            id: "room:acc:!room:localhost".to_owned(),
            title: "Launch".to_owned(),
            body: "Ada: Lift-off".to_owned(),
            target: Target {
                account: "acc".to_owned(),
                room: "!room:localhost".to_owned(),
                event: "$event".to_owned(),
            },
        })
    );
}

#[test]
fn rooms_of_different_accounts_are_kept_apart() {
    let data = resolved(PushNotificationStatus::Event, false);
    let settings = Settings::default();
    let first = shown(&push(Some("one")), &data, &settings, &english()).map(|shown| shown.id);
    let second = shown(&push(Some("two")), &data, &settings, &english()).map(|shown| shown.id);

    assert_ne!(first, second);
}

#[test]
fn mentions_only_keeps_back_what_does_not_mention_the_user() {
    let settings = Settings {
        notify_mentions_only: true,
        ..Settings::default()
    };
    let quiet = resolved(PushNotificationStatus::Event, false);
    let mention = resolved(PushNotificationStatus::Event, true);

    assert_eq!(shown(&push(None), &quiet, &settings, &english()), None);
    assert_eq!(
        shown(&push(None), &mention, &settings, &english()).map(|shown| shown.body),
        Some("@ Ada: Lift-off".to_owned())
    );
}

#[test]
fn a_push_that_failed_still_tells_of_a_message() {
    for settings in [
        Settings::default(),
        Settings {
            notify_mentions_only: true,
            ..Settings::default()
        },
    ] {
        let shown = shown(
            &push(None),
            &resolved(PushNotificationStatus::Failed, false),
            &settings,
            &english(),
        );

        assert_eq!(
            shown.map(|shown| (shown.title, shown.body)),
            Some(("Launch".to_owned(), "You have a new message".to_owned()))
        );
    }
}

#[test]
fn what_push_rules_leave_out_or_is_gone_shows_nothing() {
    for status in [
        PushNotificationStatus::FilteredOut,
        PushNotificationStatus::Redacted,
        PushNotificationStatus::NotFound,
    ] {
        let data = resolved(status, true);
        assert_eq!(
            shown(&push(None), &data, &Settings::default(), &english()),
            None
        );
    }
}

#[test]
fn an_event_whose_key_is_missing_shows_as_encrypted() {
    let mut data = resolved(PushNotificationStatus::Event, false);
    data.preview = Some(MessagePreviewData::Encrypted);
    data.awaiting_key = true;

    let shown = shown(&push(None), &data, &Settings::default(), &english());

    assert_eq!(
        shown.map(|shown| shown.body),
        Some("Ada: Encrypted message".to_owned())
    );
}
