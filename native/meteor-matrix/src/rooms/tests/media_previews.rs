use super::*;
use crate::rooms::media_previews::{
    MEDIA_PREVIEW_CONFIG, MediaPreviewConfig, UNSTABLE_MEDIA_PREVIEW_CONFIG,
};
use meteor_dto::{MediaPreviewConfigData, MediaPreviewsData};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn join_rule(rule: &str) -> Value {
    state_event("m.room.join_rules", "", json!({ "join_rule": rule }))
}

fn room_with_rule(rule: &str) -> Value {
    let mut room = joined_room(Vec::new());
    if let Some(state) = room["required_state"].as_array_mut() {
        state.push(join_rule(rule));
    }
    room
}

fn image_by(sender: &str, id: &str) -> Value {
    event(
        sender,
        id,
        "m.room.message",
        json!({ "msgtype": "m.image", "body": "cat.png", "url": "mxc://localhost/cat" }),
    )
}

fn shows(fixture: &Fixture, room: &str) -> Result<bool, Box<dyn std::error::Error>> {
    Ok(fixture.row(room)?["showsMediaPreviews"]
        .as_bool()
        .ok_or("no showsMediaPreviews")?)
}

#[test]
fn content_reads_the_values_element_writes() {
    let config = MediaPreviewConfig::of_content(&json!({
        "media_previews": "private",
        "invite_avatars": "off",
    }));

    assert_eq!(
        config.applied(),
        MediaPreviewConfigData {
            media_previews: MediaPreviewsData::Private,
            hides_invite_avatars: true,
        }
    );
}

/// Element ignores what it does not know and falls back to its defaults.
#[test]
fn missing_and_unknown_values_fall_back_to_the_defaults() {
    for content in [
        json!({}),
        json!({ "media_previews": "sometimes", "invite_avatars": 1 }),
        json!("not an object"),
    ] {
        let config = MediaPreviewConfig::of_content(&content);
        assert_eq!(config, MediaPreviewConfig::default());
        assert_eq!(
            config.applied(),
            MediaPreviewConfigData {
                media_previews: MediaPreviewsData::On,
                hides_invite_avatars: false,
            }
        );
    }
}

#[test]
fn a_room_overrides_only_what_it_says() {
    let room = MediaPreviewConfig::of_content(&json!({ "media_previews": "off" }));
    let global = MediaPreviewConfig::of_content(&json!({
        "media_previews": "on",
        "invite_avatars": "off",
    }));

    assert_eq!(
        room.over(global).applied(),
        MediaPreviewConfigData {
            media_previews: MediaPreviewsData::Off,
            hides_invite_avatars: true,
        }
    );
}

#[test]
fn writing_keeps_the_fields_it_does_not_change() {
    let mut content = json!({ "invite_avatars": "off", "io.example.extra": true });
    let change = MediaPreviewConfig {
        media_previews: Some(MediaPreviewsData::Private),
        hides_invite_avatars: None,
    };

    change.write_into(&mut content);

    assert_eq!(
        content,
        json!({
            "media_previews": "private",
            "invite_avatars": "off",
            "io.example.extra": true,
        })
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn previews_show_everywhere_without_account_data() -> TestResult {
    let fixture = Fixture::new("media_previews_default").await?;
    fixture.sync_room(ROOM, room_with_rule("public")).await?;

    assert!(shows(&fixture, ROOM)?);
    Ok(())
}

/// Element X counts every rule that keeps strangers out as private; a room
/// whose rule is unknown counts as public, as in Element.
#[tokio::test(crate = "crate::testing::scoped")]
async fn private_shows_previews_only_where_strangers_cannot_join() -> TestResult {
    let fixture = Fixture::new("media_previews_private").await?;
    let rooms = [
        ("!public:localhost", Some("public"), false),
        ("!invite:localhost", Some("invite"), true),
        ("!knock:localhost", Some("knock"), true),
        ("!restricted:localhost", Some("restricted"), true),
        (
            "!knock_restricted:localhost",
            Some("knock_restricted"),
            true,
        ),
        ("!unknown:localhost", None, false),
    ];
    for (room, rule, _) in rooms {
        let entry = match rule {
            Some(rule) => room_with_rule(rule),
            None => joined_room(Vec::new()),
        };
        fixture.sync_room(room, entry).await?;
    }

    fixture
        .global_data(
            UNSTABLE_MEDIA_PREVIEW_CONFIG,
            json!({ "media_previews": "private" }),
        )
        .await?;

    for (room, _, expected) in rooms {
        assert_eq!(shows(&fixture, room)?, expected, "{room}");
    }
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_change_of_the_join_rule_shows_in_the_row() -> TestResult {
    let fixture = Fixture::new("media_previews_join_rule").await?;
    fixture
        .global_data(
            UNSTABLE_MEDIA_PREVIEW_CONFIG,
            json!({ "media_previews": "private" }),
        )
        .await?;
    fixture.sync_room(ROOM, room_with_rule("invite")).await?;
    assert!(shows(&fixture, ROOM)?);

    fixture
        .sync_room(ROOM, json!({ "required_state": [join_rule("public")] }))
        .await?;

    assert!(!shows(&fixture, ROOM)?);
    Ok(())
}

/// Element X reads the stable type first; the unstable one then says
/// nothing.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_stable_type_settles_it_once_there_is_one() -> TestResult {
    let fixture = Fixture::new("media_previews_stable").await?;
    fixture.sync_room(ROOM, room_with_rule("invite")).await?;
    fixture
        .global_data(
            UNSTABLE_MEDIA_PREVIEW_CONFIG,
            json!({ "media_previews": "off" }),
        )
        .await?;
    assert!(!shows(&fixture, ROOM)?);

    fixture
        .global_data(MEDIA_PREVIEW_CONFIG, json!({ "media_previews": "on" }))
        .await?;

    assert!(shows(&fixture, ROOM)?);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn room_account_data_overrides_the_account_for_its_room() -> TestResult {
    let fixture = Fixture::new("media_previews_room").await?;
    let other = "!other:localhost";
    fixture.sync_room(ROOM, room_with_rule("invite")).await?;
    fixture.sync_room(other, room_with_rule("invite")).await?;

    fixture
        .room_data(
            ROOM,
            UNSTABLE_MEDIA_PREVIEW_CONFIG,
            json!({ "media_previews": "off" }),
        )
        .await?;

    assert!(!shows(&fixture, ROOM)?);
    assert!(shows(&fixture, other)?);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_room_list_shows_no_thumbnail_of_others_hidden_media() -> TestResult {
    let fixture = Fixture::new("media_previews_thumbnail").await?;
    let own_room = "!own:localhost";
    fixture.joined(ROOM, vec![image_by(BOB, "$bobs")]).await?;
    fixture
        .joined(own_room, vec![image_by(ME, "$mine")])
        .await?;
    let thumbnail = |fixture: &Fixture, room: &str| -> Result<Value, Box<dyn std::error::Error>> {
        Ok(fixture.row(room)?["lastMessage"]["preview"]["thumbnail"].clone())
    };
    assert!(thumbnail(&fixture, ROOM)?.is_object());

    fixture
        .global_data(
            UNSTABLE_MEDIA_PREVIEW_CONFIG,
            json!({ "media_previews": "off" }),
        )
        .await?;

    assert!(thumbnail(&fixture, ROOM)?.is_null());
    assert!(thumbnail(&fixture, own_room)?.is_object());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn hiding_invite_avatars_leaves_invites_without_one() -> TestResult {
    let fixture = Fixture::new("media_previews_invite_avatars").await?;
    let invite = "!invite:localhost";
    fixture
        .sync_room(
            invite,
            json!({ "initial": true, "invite_state": [
                {
                    "type": "m.room.avatar",
                    "state_key": "",
                    "sender": BOB,
                    "content": { "url": "mxc://localhost/avatar" },
                },
                {
                    "type": "m.room.member",
                    "state_key": ME,
                    "sender": BOB,
                    "content": { "membership": "invite" },
                },
                {
                    "type": "m.room.member",
                    "state_key": BOB,
                    "sender": BOB,
                    "content": { "membership": "join", "avatar_url": "mxc://localhost/bob" },
                },
            ] }),
        )
        .await?;
    fixture
        .sync_room(
            ROOM,
            json!({ "initial": true, "required_state": [
            member(ME, "join", None),
            state_event("m.room.avatar", "", json!({ "url": "mxc://localhost/joined" })),
        ] }),
        )
        .await?;
    assert_eq!(
        fixture.row(invite)?["avatarUrl"],
        json!("mxc://localhost/avatar")
    );
    assert_eq!(
        fixture.row(invite)?["inviter"]["avatarUrl"],
        json!("mxc://localhost/bob")
    );

    fixture
        .global_data(
            UNSTABLE_MEDIA_PREVIEW_CONFIG,
            json!({ "invite_avatars": "off" }),
        )
        .await?;

    assert_eq!(fixture.row(invite)?["avatarUrl"], Value::Null);
    assert_eq!(fixture.row(invite)?["inviter"]["avatarUrl"], Value::Null);
    assert_eq!(
        fixture.row(ROOM)?["avatarUrl"],
        json!("mxc://localhost/joined")
    );
    Ok(())
}

fn invited_with_avatar() -> Value {
    json!({ "initial": true, "invite_state": [
        {
            "type": "m.room.avatar",
            "state_key": "",
            "sender": BOB,
            "content": { "url": "mxc://localhost/avatar" },
        },
        {
            "type": "m.room.member",
            "state_key": ME,
            "sender": BOB,
            "content": { "membership": "invite" },
        },
    ] })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_overrides_the_accounts_invite_avatars_both_ways() -> TestResult {
    let fixture = Fixture::new("media_previews_invite_avatar_room").await?;
    let hidden_here = "!hidden:localhost";
    let shown_here = "!shown:localhost";
    fixture
        .sync_room(hidden_here, invited_with_avatar())
        .await?;
    fixture.sync_room(shown_here, invited_with_avatar()).await?;

    fixture
        .room_data(
            hidden_here,
            UNSTABLE_MEDIA_PREVIEW_CONFIG,
            json!({ "invite_avatars": "off" }),
        )
        .await?;
    assert_eq!(fixture.row(hidden_here)?["avatarUrl"], Value::Null);
    assert_eq!(
        fixture.row(shown_here)?["avatarUrl"],
        json!("mxc://localhost/avatar")
    );

    fixture
        .room_data(
            shown_here,
            UNSTABLE_MEDIA_PREVIEW_CONFIG,
            json!({ "invite_avatars": "on" }),
        )
        .await?;
    fixture
        .global_data(
            UNSTABLE_MEDIA_PREVIEW_CONFIG,
            json!({ "invite_avatars": "off" }),
        )
        .await?;
    assert_eq!(fixture.row(hidden_here)?["avatarUrl"], Value::Null);
    assert_eq!(
        fixture.row(shown_here)?["avatarUrl"],
        json!("mxc://localhost/avatar")
    );
    Ok(())
}

async fn known_avatar(
    fixture: &Fixture,
    room: &str,
) -> Result<Option<ruma::OwnedMxcUri>, Box<dyn std::error::Error>> {
    let known = fixture.model.known_rooms(vec![room_id(room)]).await?;
    Ok(known
        .get(&room_id(room))
        .and_then(|room| room.avatar.clone()))
}

/// Spaces list invites from the store too, apart from the room list.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_space_lists_an_invite_without_the_avatar_the_settings_hide() -> TestResult {
    let fixture = Fixture::new("media_previews_space_invite").await?;
    let invite = "!invite:localhost";
    fixture.sync_room(invite, invited_with_avatar()).await?;
    assert!(known_avatar(&fixture, invite).await?.is_some());

    fixture
        .global_data(
            UNSTABLE_MEDIA_PREVIEW_CONFIG,
            json!({ "invite_avatars": "off" }),
        )
        .await?;
    assert!(known_avatar(&fixture, invite).await?.is_none());

    fixture
        .room_data(
            invite,
            UNSTABLE_MEDIA_PREVIEW_CONFIG,
            json!({ "invite_avatars": "on" }),
        )
        .await?;
    assert!(known_avatar(&fixture, invite).await?.is_some());
    Ok(())
}
