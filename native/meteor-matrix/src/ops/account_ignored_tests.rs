use super::super::account_testing::{
    BOB, CAROL, account_data_arrives, answer, requests, server_error, signed_in,
};
use super::*;
use crate::runtime::testing::member;
use meteor_dto::ErrorCode;
use meteor_net::testing::Route;

fn list(users: &[&str]) -> Value {
    let users = users.iter().map(|user| (user.to_string(), json!({})));
    json!({ "ignored_users": users.collect::<serde_json::Map<_, _>>() })
}

fn list_event(users: &[&str]) -> Value {
    json!({ "type": IGNORED_USER_LIST, "content": list(users) })
}

const PUT_LIST: &str = "PUT /_matrix/client/v3/user/";

fn written(app: &crate::runtime::testing::App) -> Vec<Value> {
    let bodies = requests(app, IGNORED_USER_LIST);
    let state = app.server.state();
    let lines = state
        .requests
        .iter()
        .filter(|(line, _)| line.contains(IGNORED_USER_LIST));
    let puts = lines.map(|(line, _)| line.starts_with(PUT_LIST));
    let bodies = bodies.into_iter().zip(puts);
    bodies
        .filter(|(_, put)| *put)
        .map(|(body, _)| body)
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn another_devices_change_shows_without_a_restart() {
    let (app, _account) = signed_in("ignored_live_update").await;

    account_data_arrives(&app, vec![list_event(&[BOB, CAROL])]).await;
    account_data_arrives(&app, vec![list_event(&[CAROL])]).await;

    assert_eq!(
        app.heard.named("ignored_users"),
        [json!([BOB, CAROL]), json!([CAROL])]
    );
}

fn text_from(sender: &str, event_id: &str, body: &str) -> Value {
    json!({
        "type": "m.room.message",
        "event_id": event_id,
        "sender": sender,
        "origin_server_ts": 1,
        "content": { "msgtype": "m.text", "body": body },
    })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn ignoring_the_last_sender_brings_the_preview_from_older_history() {
    let (app, _account) = signed_in("ignored_preview_history").await;
    let room = "!yard:localhost";
    app.sync_rooms(json!({ room: {
        "initial": true,
        "required_state": [member("@alice:localhost", "join", None)],
        "timeline": [text_from(BOB, "$noise", "Noise in the yard")],
        "limited": true,
        "prev_batch": "before-the-noise",
    }}))
    .await;
    app.heard.until_idle().await;
    let older = text_from(CAROL, "$crane", "Crane is free");
    answer(
        &app,
        "/messages",
        Route::ok(json!({ "start": "before-the-noise", "chunk": [older] })),
    );

    account_data_arrives(&app, vec![list_event(&[BOB])]).await;

    app.heard
        .until(|heard| {
            let rows = heard
                .iter()
                .filter(|heard| matches!(heard.name, "room_list" | "room_summary"));
            rows.into_iter()
                .any(|row| row.data.to_string().contains("$crane"))
        })
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_list_never_set_is_empty() -> Result<(), HubError> {
    let (app, account) = signed_in("ignored_never_set").await;

    assert!(ignored_users(&account).await?.is_empty());
    drop(app);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn ignoring_adds_to_what_the_server_has_and_keeps_the_rest() -> Result<(), HubError> {
    let (app, account) = signed_in("ignored_adds").await;
    let mut content = list(&[CAROL]);
    content["unknown_field"] = json!(1);
    let stored = content.clone();
    app.server
        .state()
        .account_data
        .insert(IGNORED_USER_LIST.to_owned(), stored);

    set_user_ignored(&account, BOB, true).await?;

    let mut expected = list(&[BOB, CAROL]);
    expected["unknown_field"] = json!(1);
    assert_eq!(written(&app), [expected]);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn unignoring_takes_the_user_off() -> Result<(), HubError> {
    let (app, account) = signed_in("ignored_removes").await;
    let content = list(&[BOB, CAROL]);
    app.server
        .state()
        .account_data
        .insert(IGNORED_USER_LIST.to_owned(), content);

    set_user_ignored(&account, BOB, false).await?;

    assert_eq!(written(&app), [list(&[CAROL])]);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_own_account_cannot_be_ignored() {
    let (app, account) = signed_in("ignored_self").await;

    let refused = set_user_ignored(&account, "@alice:localhost", true).await;

    assert_eq!(
        refused.err().map(|error| error.code),
        Some(ErrorCode::Invalid)
    );
    assert!(written(&app).is_empty());
}

/// Writing what could not be read would wipe the list on the server.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_list_that_cannot_be_read_is_not_overwritten() {
    let (app, account) = signed_in("ignored_unreadable").await;
    answer(&app, IGNORED_USER_LIST, server_error());

    assert!(set_user_ignored(&account, BOB, true).await.is_err());

    assert!(written(&app).is_empty());
}
