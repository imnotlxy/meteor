use super::super::account_testing::{account_data_arrives, answer, server_error, signed_in};
use super::*;
use serde_json::Value;

const PUT_DATA: &str = "PUT /_matrix/client/v3/user/";

/// The bodies written to `event_type`, oldest first.
fn written(app: &crate::runtime::testing::App, event_type: &str) -> Vec<Value> {
    let path = format!("/account_data/{event_type}");
    let state = app.server.state();
    let puts = state
        .requests
        .iter()
        .filter(|(line, _)| line.starts_with(PUT_DATA) && line.contains(&path));
    puts.map(|(_, body)| body.clone()).collect()
}

fn store_on_server(app: &crate::runtime::testing::App, event_type: &str, content: Value) {
    app.server
        .state()
        .account_data
        .insert(event_type.to_owned(), content);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_without_settings_previews_everything() -> Result<(), HubError> {
    let (app, account) = signed_in("media_previews_never_set").await;

    assert_eq!(
        media_preview_config(&account).await?,
        MediaPreviewConfigData::default()
    );
    drop(app);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn another_devices_change_shows_without_a_restart() {
    let (app, _account) = signed_in("media_previews_live").await;
    let event =
        |content: Value| json!({ "type": UNSTABLE_MEDIA_PREVIEW_CONFIG, "content": content });

    account_data_arrives(&app, vec![event(json!({ "media_previews": "private" }))]).await;
    account_data_arrives(
        &app,
        vec![event(
            json!({ "media_previews": "off", "invite_avatars": "off" }),
        )],
    )
    .await;

    assert_eq!(
        app.heard.named("media_preview_config"),
        [
            json!({ "mediaPreviews": "private", "hidesInviteAvatars": false }),
            json!({ "mediaPreviews": "off", "hidesInviteAvatars": true }),
        ]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_change_is_written_to_the_unstable_type_keeping_the_rest() -> Result<(), HubError> {
    let (app, account) = signed_in("media_previews_write").await;
    store_on_server(
        &app,
        UNSTABLE_MEDIA_PREVIEW_CONFIG,
        json!({ "invite_avatars": "off", "io.example.extra": 1 }),
    );

    set_media_preview_config(&account, Some(MediaPreviewsData::Private), None).await?;

    assert_eq!(
        written(&app, UNSTABLE_MEDIA_PREVIEW_CONFIG),
        [json!({ "media_previews": "private", "invite_avatars": "off", "io.example.extra": 1 })]
    );
    assert!(written(&app, MEDIA_PREVIEW_CONFIG).is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_first_change_writes_only_what_it_changes() -> Result<(), HubError> {
    let (app, account) = signed_in("media_previews_first_write").await;

    set_media_preview_config(&account, None, Some(true)).await?;

    assert_eq!(
        written(&app, UNSTABLE_MEDIA_PREVIEW_CONFIG),
        [json!({ "invite_avatars": "off" })]
    );
    Ok(())
}

/// The stable type is read first, so leaving it behind would undo the change;
/// each copy gets only the change, on what it holds itself.
#[tokio::test(crate = "crate::testing::scoped")]
async fn each_copy_gets_the_change_on_what_it_holds() -> Result<(), HubError> {
    let (app, account) = signed_in("media_previews_stable_write").await;
    store_on_server(
        &app,
        MEDIA_PREVIEW_CONFIG,
        json!({ "media_previews": "on", "io.example.stable": 1 }),
    );
    store_on_server(
        &app,
        UNSTABLE_MEDIA_PREVIEW_CONFIG,
        json!({ "media_previews": "private", "invite_avatars": "off", "io.example.extra": 2 }),
    );

    set_media_preview_config(&account, Some(MediaPreviewsData::Off), None).await?;

    assert_eq!(
        written(&app, UNSTABLE_MEDIA_PREVIEW_CONFIG),
        [json!({ "media_previews": "off", "invite_avatars": "off", "io.example.extra": 2 })]
    );
    assert_eq!(
        written(&app, MEDIA_PREVIEW_CONFIG),
        [json!({ "media_previews": "off", "io.example.stable": 1 })]
    );
    Ok(())
}

/// Clients that read only the unstable type then see what the user saw.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_unstable_copy_starts_from_the_stable_one() -> Result<(), HubError> {
    let (app, account) = signed_in("media_previews_stable_only").await;
    store_on_server(
        &app,
        MEDIA_PREVIEW_CONFIG,
        json!({ "media_previews": "private", "invite_avatars": "off" }),
    );

    set_media_preview_config(&account, None, Some(false)).await?;

    let expected = [json!({ "media_previews": "private", "invite_avatars": "on" })];
    assert_eq!(written(&app, UNSTABLE_MEDIA_PREVIEW_CONFIG), expected);
    assert_eq!(written(&app, MEDIA_PREVIEW_CONFIG), expected);
    Ok(())
}

/// With a stable copy, the unstable one must still be read before it is
/// written, and a failure leaves both as they are.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unreadable_unstable_copy_next_to_a_stable_one_stops_the_change() {
    let (app, account) = signed_in("media_previews_unstable_unreadable").await;
    store_on_server(
        &app,
        MEDIA_PREVIEW_CONFIG,
        json!({ "media_previews": "on" }),
    );
    answer(&app, UNSTABLE_MEDIA_PREVIEW_CONFIG, server_error());

    let result = set_media_preview_config(&account, Some(MediaPreviewsData::Off), None).await;

    assert!(result.is_err());
    assert!(written(&app, UNSTABLE_MEDIA_PREVIEW_CONFIG).is_empty());
    assert!(written(&app, MEDIA_PREVIEW_CONFIG).is_empty());
}

/// Writing what could not be read would drop what other clients keep there.
#[tokio::test(crate = "crate::testing::scoped")]
async fn settings_that_cannot_be_read_are_not_overwritten() {
    let (app, account) = signed_in("media_previews_unreadable").await;
    answer(&app, MEDIA_PREVIEW_CONFIG, server_error());

    let result = set_media_preview_config(&account, Some(MediaPreviewsData::Off), None).await;

    assert!(result.is_err());
    assert!(written(&app, UNSTABLE_MEDIA_PREVIEW_CONFIG).is_empty());
}
