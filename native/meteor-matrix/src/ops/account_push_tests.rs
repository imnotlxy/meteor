use super::super::account_testing::{answer, requests, server_error, session, signed_in};
use super::*;
use crate::runtime::testing::{App, member, new_room};
use meteor_net::testing::Route;
use ruma::{owned_room_id, push::Ruleset, room_id};
use serde_json::{Value, json};

const ROOM: &str = "!room:localhost";

fn rule(room: &str, kind: &str) -> String {
    format!("/pushrules/global/{kind}/{room}")
}

async fn joined(app: &App) {
    let room = new_room(vec![member("@alice:localhost", "join", None)], false);
    app.sync_rooms(json!({ ROOM: room })).await;
}

fn mode_on_screen(account: &Account) -> Option<Value> {
    let snapshot = session(account).rooms.snapshot();
    let row = snapshot.rows.iter().find(|row| row.room_id == ROOM)?;
    let row: Value = serde_json::from_slice(&row.encoded).ok()?;
    Some(row["notificationMode"].clone())
}

#[test]
fn every_mode_has_the_rule_that_reads_back_as_it() {
    use RoomNotificationModeData::{AllMessages, MentionsOnly, Mute};
    let room_id = room_id!("!room:localhost");
    for mode in [AllMessages, MentionsOnly, Mute] {
        let empty = Ruleset::default();
        let ruleset = ModeChange::of(&empty, room_id, mode).applied_to(empty);
        assert_eq!(user_defined_mode(&ruleset, room_id), Some(mode), "{mode:?}");
    }
}

#[test]
fn a_new_mode_takes_the_place_of_the_rules_of_before() {
    use RoomNotificationModeData::{AllMessages, Mute};
    let room_id = room_id!("!room:localhost");
    let empty = Ruleset::default();
    let muted = ModeChange::of(&empty, room_id, Mute).applied_to(empty);

    let change = ModeChange::of(&muted, room_id, AllMessages);
    assert_eq!(change.replaced, [(RuleKind::Override, room_id.to_string())]);

    let ruleset = change.applied_to(muted);
    assert_eq!(user_defined_mode(&ruleset, room_id), Some(AllMessages));
    assert!(ruleset.override_.is_empty());
}

#[test]
fn the_rules_of_other_rooms_stay() {
    use RoomNotificationModeData::{AllMessages, Mute};
    let (room_id, other) = (
        room_id!("!room:localhost"),
        owned_room_id!("!other:localhost"),
    );
    let empty = Ruleset::default();
    let other_muted = ModeChange::of(&empty, &other, Mute).applied_to(empty);

    let change = ModeChange::of(&other_muted, room_id, AllMessages);

    assert!(change.replaced.is_empty());
    let ruleset = change.applied_to(other_muted);
    assert_eq!(user_defined_mode(&ruleset, &other), Some(Mute));
}

#[test]
fn modes_use_camel_case_on_the_wire() -> Result<(), serde_json::Error> {
    let wire = |mode| serde_json::to_value(mode);
    assert_eq!(
        wire(RoomNotificationModeData::AllMessages)?,
        json!("allMessages")
    );
    assert_eq!(
        wire(RoomNotificationModeData::MentionsOnly)?,
        json!("mentionsOnly")
    );
    assert_eq!(wire(RoomNotificationModeData::Mute)?, json!("mute"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mode_the_server_took_shows_without_waiting_for_sync() -> Result<(), HubError> {
    let (app, account) = signed_in("push_mode").await;
    joined(&app).await;
    answer(&app, "/pushrules/", Route::ok(json!({})));

    set_room_notification_mode(&account, ROOM, RoomNotificationModeData::Mute).await?;

    assert!(!requests(&app, &rule(ROOM, "override")).is_empty());
    assert_eq!(mode_on_screen(&account), Some(json!("mute")));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mode_the_server_refused_changes_nothing() {
    let (app, account) = signed_in("push_mode_refused").await;
    joined(&app).await;
    let before = mode_on_screen(&account);
    answer(&app, "/pushrules/", server_error());

    let set = set_room_notification_mode(&account, ROOM, RoomNotificationModeData::Mute).await;

    assert!(set.is_err());
    assert_eq!(mode_on_screen(&account), before);
    let ruleset = session(&account).rooms.ruleset().await;
    let ruleset = ruleset.unwrap_or_else(|error| panic!("{error}"));
    let room_id = room_id!("!room:localhost");
    assert_eq!(user_defined_mode(&ruleset, room_id), None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mode_already_set_asks_the_server_nothing() -> Result<(), HubError> {
    let (app, account) = signed_in("push_mode_same").await;
    joined(&app).await;
    answer(&app, "/pushrules/", Route::ok(json!({})));
    let mode = RoomNotificationModeData::MentionsOnly;
    set_room_notification_mode(&account, ROOM, mode).await?;
    let asked = requests(&app, "/pushrules/").len();

    set_room_notification_mode(&account, ROOM, mode).await?;

    assert_eq!(requests(&app, "/pushrules/").len(), asked);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_not_joined_is_refused() {
    let (app, account) = signed_in("push_mode_unknown_room").await;

    let set = set_room_notification_mode(
        &account,
        "!nowhere:localhost",
        RoomNotificationModeData::Mute,
    )
    .await;

    assert_eq!(set.err().map(|error| error.code), Some(ErrorCode::NotFound));
    assert!(requests(&app, "/pushrules/").is_empty());
}

fn new_pusher(name: Option<&str>) -> NewPusher {
    NewPusher {
        pushkey: "key".to_owned(),
        app_id: "app".to_owned(),
        gateway_url: "https://push.localhost/_matrix/push/v1/notify".to_owned(),
        data_message: Some("message".to_owned()),
        device_display_name: name.map(str::to_owned),
        lang: "en".to_owned(),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_pusher_joins_those_of_other_accounts_on_the_device() -> Result<(), HubError> {
    let (app, account) = signed_in("push_pusher").await;
    answer(&app, "/pushers/set", Route::ok(json!({})));

    set_pusher(&account, new_pusher(Some("Phone"))).await?;

    let bodies = requests(&app, "/pushers/set");
    let [body] = bodies.as_slice() else {
        panic!("{bodies:?}");
    };
    assert_eq!(body["append"], true);
    assert_eq!(body["pushkey"], "key");
    assert_eq!(body["app_id"], "app");
    assert_eq!(body["kind"], "http");
    assert_eq!(body["device_display_name"], "Phone");
    assert_eq!(body["data"]["format"], "event_id_only");
    assert_eq!(body["data"]["data_message"], "message");
    let id = account.id().to_string();
    assert_eq!(body["data"]["default_payload"][ACCOUNT_PUSHER_DATA], id);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_pusher_without_a_name_takes_the_name_of_the_device() -> Result<(), HubError> {
    let (app, account) = signed_in("push_device_name").await;
    let device = json!({ "device_id": "DEVICE1", "display_name": "Laptop" });
    answer(&app, "/devices/", Route::ok(device));
    answer(&app, "/pushers/set", Route::ok(json!({})));

    set_pusher(&account, new_pusher(None)).await?;

    assert_eq!(
        requests(&app, "/pushers/set")[0]["device_display_name"],
        "Laptop"
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_pusher_on_a_device_without_a_name_goes_by_the_apps() -> Result<(), HubError> {
    let (app, account) = signed_in("push_app_name").await;
    answer(&app, "/devices/", server_error());
    answer(&app, "/pushers/set", Route::ok(json!({})));

    set_pusher(&account, new_pusher(Some("  "))).await?;

    let name = &requests(&app, "/pushers/set")[0]["device_display_name"];
    assert_eq!(name, APP_DISPLAY_NAME);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn deleting_a_pusher_names_it() -> Result<(), HubError> {
    let (app, account) = signed_in("push_delete").await;
    answer(&app, "/pushers/set", Route::ok(json!({})));

    delete_pusher(&account, "key".to_owned(), "app".to_owned()).await?;

    assert_eq!(
        requests(&app, "/pushers/set"),
        [json!({ "pushkey": "key", "app_id": "app", "kind": null })]
    );
    Ok(())
}
