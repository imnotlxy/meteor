use super::super::account_testing::{account_data_arrives, signed_in};
use serde_json::json;

/// Sync brings all account data again on every new connection. What did not
/// change is no news, or each reconnect would rebuild the pickers.
#[tokio::test(crate = "crate::testing::scoped")]
async fn what_sync_brings_again_tells_nothing_new() {
    let (app, _account) = signed_in("changes_repeats").await;
    let ignored = json!({
        "type": "m.ignored_user_list",
        "content": { "ignored_users": { "@bob:localhost": {} } },
    });
    let emoji = json!({
        "type": "m.recent_emoji",
        "content": { "recent_emoji": [{ "emoji": "😀", "total": 1 }] },
    });
    let pack = json!({
        "type": "im.ponies.user_emotes",
        "content": { "images": {} },
    });
    let all = vec![ignored, emoji, pack];

    account_data_arrives(&app, all.clone()).await;
    account_data_arrives(&app, all).await;

    assert_eq!(app.heard.named("ignored_users").len(), 1);
    assert_eq!(app.heard.named("recent_emoji").len(), 1);
    assert_eq!(app.heard.named("image_packs_changed").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn other_account_data_tells_nothing() {
    let (app, _account) = signed_in("changes_other").await;

    let unrelated = json!({ "type": "m.unrelated", "content": {} });
    account_data_arrives(&app, vec![unrelated]).await;

    assert!(app.heard.named("ignored_users").is_empty());
    assert!(app.heard.named("recent_emoji").is_empty());
    assert!(app.heard.named("image_packs_changed").is_empty());
}
