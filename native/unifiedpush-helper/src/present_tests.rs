//! Which resolved pushes show, and where.

use super::{Shown, shown};
use meteor_dbus::portal::MessageTarget;
use meteor_dto::{GatewayPushData, PushNotificationData, PushNotificationStatus};

fn push(account: Option<&str>) -> GatewayPushData {
    GatewayPushData {
        room_id: "!room:localhost".to_owned(),
        event_id: "$event".to_owned(),
        account_id: account.map(str::to_owned),
        unread_count: None,
    }
}

/// A push as `meteor_matrix::notify` resolves it, which words what shows.
fn resolved(status: PushNotificationStatus) -> PushNotificationData {
    let mut data = PushNotificationData::empty(status, "!room:localhost", "$event");
    let shows = matches!(
        status,
        PushNotificationStatus::Event | PushNotificationStatus::Failed
    );
    if shows {
        data.title = Some("Launch".to_owned());
        data.body = Some("Ada: Lift-off".to_owned());
    }
    data
}

#[test]
fn shows_an_event_in_its_rooms_place_with_what_opens_it() {
    let shown = shown(&push(Some("acc")), &resolved(PushNotificationStatus::Event));

    assert_eq!(
        shown,
        Some(Shown {
            id: "room:acc:!room:localhost".to_owned(),
            title: "Launch".to_owned(),
            body: "Ada: Lift-off".to_owned(),
            picture: None,
            target: MessageTarget {
                account: "acc".to_owned(),
                room: "!room:localhost".to_owned(),
                event: "$event".to_owned(),
            },
        })
    );
}

#[test]
fn rooms_of_different_accounts_are_kept_apart() {
    let data = resolved(PushNotificationStatus::Event);
    let first = shown(&push(Some("one")), &data).map(|shown| shown.id);
    let second = shown(&push(Some("two")), &data).map(|shown| shown.id);

    assert_ne!(first, second);
}

#[test]
fn a_push_that_failed_shows_with_the_words_it_came_with() {
    let shown = shown(&push(None), &resolved(PushNotificationStatus::Failed));

    assert_eq!(
        shown.map(|shown| (shown.title, shown.body)),
        Some(("Launch".to_owned(), "Ada: Lift-off".to_owned()))
    );
}

#[test]
fn what_the_rules_or_settings_leave_out_or_is_gone_shows_nothing() {
    for status in [
        PushNotificationStatus::FilteredOut,
        PushNotificationStatus::Redacted,
        PushNotificationStatus::NotFound,
    ] {
        assert_eq!(shown(&push(None), &resolved(status)), None);
    }
}

#[test]
fn what_came_without_words_shows_nothing() {
    let wordless =
        PushNotificationData::empty(PushNotificationStatus::Event, "!room:localhost", "$event");

    assert_eq!(shown(&push(None), &wordless), None);
}

#[test]
fn shows_the_picture_of_the_room_the_push_came_with() {
    let mut data = resolved(PushNotificationStatus::Event);
    data.room_avatar_path = Some("/avatars/room.png".to_owned());

    let picture = shown(&push(Some("acc")), &data).and_then(|shown| shown.picture);

    assert_eq!(picture.as_deref(), Some("/avatars/room.png"));
}
