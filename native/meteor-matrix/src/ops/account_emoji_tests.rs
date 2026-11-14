//! Recent emoji follow both of Element's account data types.

use super::*;

fn stable(entries: &[(&str, u64)]) -> Value {
    let list: Vec<Value> = entries
        .iter()
        .map(|(emoji, total)| json!({"emoji": emoji, "total": total}))
        .collect();
    json!({ "recent_emoji": list })
}

fn recent(entries: &[(&str, u64)]) -> Vec<RecentEmoji> {
    entries
        .iter()
        .map(|(emoji, total)| ((*emoji).to_owned(), *total))
        .collect()
}

#[test]
fn reads_the_spec_format_sorted_by_total_with_ties_by_recency() {
    let content = stable(&[("😀", 1), ("🎉", 3), ("👍", 1), ("❤️", 3)]);
    let merged = merged_recent_emoji(&content, &Value::Null);
    assert_eq!(by_total(&merged), ["🎉", "❤️", "😀", "👍"]);
}

#[test]
fn reads_the_legacy_element_format() {
    let content = json!({"recent_emoji": [["😀", 1], ["🎉", 3]]});
    let merged = merged_recent_emoji(&Value::Null, &content);
    assert_eq!(by_total(&merged), ["🎉", "😀"]);
}

#[test]
fn merges_like_element_web_keeping_the_higher_total() {
    let merged = merged_recent_emoji(
        &stable(&[("👍", 2), ("🎉", 1)]),
        &json!({"recent_emoji": [["😀", 4], ["🎉", 6], ["👍", 1]]}),
    );
    assert_eq!(merged, recent(&[("👍", 2), ("🎉", 6), ("😀", 4)]));
}

#[test]
fn malformed_entries_are_skipped() {
    let legacy = json!({
        "recent_emoji": [["😀"], [1, 2], "👍", ["🎉", -1], ["mxc://a/b", 2], ["😂", 2]],
    });
    let spec = json!({
        "recent_emoji": [{"emoji": "😀"}, {"total": 2}, ["👍", 1], {"emoji": "🎉", "total": -1}, {"emoji": "🙃", "total": 1}],
    });
    assert_eq!(by_total(&merged_recent_emoji(&spec, &legacy)), ["😂", "🙃"]);
    assert!(merged_recent_emoji(&json!({"recent_emoji": {}}), &json!([])).is_empty());
}

#[test]
fn counting_a_use_moves_it_to_the_front() {
    let mut list = recent(&[("😀", 2), ("🎉", 5)]);
    count_use(&mut list, "🎉");
    count_use(&mut list, "👍");
    assert_eq!(list, recent(&[("👍", 1), ("🎉", 6), ("😀", 2)]));
}

#[test]
fn the_list_is_capped_like_element() {
    let mut list: Vec<RecentEmoji> = (0..MAX_RECENT_EMOJI)
        .map(|index| (format!("e{index}"), 1))
        .collect();
    count_use(&mut list, "🆕");
    assert_eq!(list.len(), MAX_RECENT_EMOJI);
    assert_eq!(list[0], ("🆕".to_owned(), 1));
    assert_eq!(
        list[MAX_RECENT_EMOJI - 1],
        (format!("e{}", MAX_RECENT_EMOJI - 2), 1)
    );
}

#[test]
fn writing_keeps_unknown_fields_of_the_content_and_its_entries() {
    let mut spec = json!({
        "recent_emoji": [{"emoji": "😀", "total": 2, "x": true}],
        "other_client": {"kept": true},
    });
    put_stable_recent_emoji(&mut spec, &recent(&[("🎉", 1), ("😀", 3)]));
    assert_eq!(
        spec,
        json!({
            "recent_emoji": [{"emoji": "🎉", "total": 1}, {"emoji": "😀", "total": 3, "x": true}],
            "other_client": {"kept": true},
        })
    );
    let mut legacy = json!({"recent_emoji": [["😀", 2, "extra"]], "other": 1});
    put_legacy_recent_emoji(&mut legacy, &recent(&[("🎉", 1), ("😀", 3)]));
    assert_eq!(
        legacy,
        json!({"recent_emoji": [["🎉", 1], ["😀", 3, "extra"]], "other": 1})
    );
}

#[test]
fn written_content_parses_as_both_sdk_types() {
    use ruma::{
        UInt,
        events::recent_emoji::{RecentEmoji as SpecRecentEmoji, RecentEmojiEventContent},
    };
    #[derive(serde::Deserialize)]
    struct LegacyContent {
        recent_emoji: Vec<(String, UInt)>,
    }
    let list = recent(&[("😀", 2), ("🎉", 1)]);
    let mut spec = json!({});
    put_stable_recent_emoji(&mut spec, &list);
    let parsed: RecentEmojiEventContent = match serde_json::from_value(spec) {
        Ok(parsed) => parsed,
        Err(error) => panic!("not the spec's format: {error}"),
    };
    let mut expected = SpecRecentEmoji::new("😀".to_owned());
    expected.total = UInt::from(2u32);
    assert_eq!(
        parsed.recent_emoji,
        [expected, SpecRecentEmoji::new("🎉".to_owned())]
    );
    let mut legacy = json!({});
    put_legacy_recent_emoji(&mut legacy, &list);
    let parsed: LegacyContent = match serde_json::from_value(legacy) {
        Ok(parsed) => parsed,
        Err(error) => panic!("not Element's legacy format: {error}"),
    };
    assert_eq!(
        parsed.recent_emoji,
        [
            ("😀".to_owned(), UInt::from(2u32)),
            ("🎉".to_owned(), UInt::from(1u32))
        ]
    );
}

mod on_the_account {
    use super::super::super::account_testing::{
        account_data_arrives, requests, session, signed_in,
    };
    use super::*;
    use crate::runtime::testing::App;
    use meteor_dto::ErrorCode;

    fn put_bodies(app: &App, event_type: &str) -> Vec<Value> {
        let state = app.server.state();
        let puts = state
            .requests
            .iter()
            .filter(|(line, _)| line.starts_with("PUT") && line.contains(event_type));
        puts.map(|(_, body)| body.clone()).collect()
    }

    fn server_has(app: &App, event_type: &str, content: Value) {
        let mut state = app.server.state();
        state.account_data.insert(event_type.to_owned(), content);
    }

    /// The account ended with the use still to be written, and whoever holds
    /// on to it gets to know.
    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_use_on_an_ended_account_saves_nothing() {
        let (app, account) = signed_in("emoji_ended").await;
        let bob = app.login("bob").await;
        assert_ne!(account.id(), bob.id());

        let recorded = record_recent_emoji(&account, vec!["😀".to_owned()]);

        let code = recorded.err().map(|error| error.code);
        assert_eq!(code, Some(ErrorCode::SessionEnded));
        assert!(put_bodies(&app, RECENT_EMOJI).is_empty());
    }

    /// Ending the account drops the writer where it waits, so nothing is
    /// written after the end and the edit lock is nobody's.
    #[tokio::test(crate = "crate::testing::scoped")]
    async fn the_writer_stops_when_its_account_ends() -> Result<(), HubError> {
        let (app, account) = signed_in("emoji_writer_stops").await;
        let running = session(&account);
        let edit = running.account.edits.lock().await;
        record_recent_emoji(&account, vec!["😀".to_owned()])?;

        account.tasks().end().await;
        drop(edit);

        assert!(running.account.edits.try_lock().is_ok());
        assert!(put_bodies(&app, RECENT_EMOJI).is_empty());
        Ok(())
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_use_is_written_to_both_types_merged_like_element_web() -> Result<(), HubError> {
        let (app, account) = signed_in("emoji_both_types").await;
        let stable = json!({
            "recent_emoji": [{"emoji": "🎉", "total": 2, "x": 1}],
            "other": true,
        });
        server_has(&app, RECENT_EMOJI, stable);
        let legacy = json!({"recent_emoji": [["😀", 3], ["🎉", 5]]});
        server_has(&app, LEGACY_RECENT_EMOJI, legacy);

        write_recent_emoji(&account, &session(&account), &["😀".to_owned()]).await?;

        assert_eq!(
            put_bodies(&app, RECENT_EMOJI),
            [json!({
                "recent_emoji": [{"emoji": "😀", "total": 4}, {"emoji": "🎉", "total": 5, "x": 1}],
                "other": true,
            })]
        );
        assert_eq!(
            put_bodies(&app, LEGACY_RECENT_EMOJI),
            [json!({"recent_emoji": [["😀", 4], ["🎉", 5]]})]
        );
        assert_eq!(
            app.heard.named("recent_emoji").last(),
            Some(&json!(["🎉", "😀"]))
        );
        Ok(())
    }

    /// Element Web has stopped writing the legacy type; an account that never
    /// had it does not get it.
    #[tokio::test(crate = "crate::testing::scoped")]
    async fn the_legacy_type_is_only_kept_up_to_date_where_it_exists() -> Result<(), HubError> {
        let (app, account) = signed_in("emoji_legacy").await;

        write_recent_emoji(&account, &session(&account), &["😀".to_owned()]).await?;

        assert_eq!(
            put_bodies(&app, RECENT_EMOJI),
            [json!({"recent_emoji": [{"emoji": "😀", "total": 1}]})]
        );
        assert!(put_bodies(&app, LEGACY_RECENT_EMOJI).is_empty());
        assert!(!requests(&app, RECENT_EMOJI).is_empty());
        Ok(())
    }

    /// The acceptance of the listener: another device's change reaches the
    /// picker, whichever of the two types it came in.
    #[tokio::test(crate = "crate::testing::scoped")]
    async fn another_devices_use_shows_without_a_restart() {
        let (app, _account) = signed_in("emoji_live_update").await;
        let stable = json!({
            "type": RECENT_EMOJI,
            "content": {"recent_emoji": [{"emoji": "🎉", "total": 1}]},
        });
        let legacy = json!({
            "type": LEGACY_RECENT_EMOJI,
            "content": {"recent_emoji": [["😀", 3]]},
        });

        account_data_arrives(&app, vec![stable]).await;
        account_data_arrives(&app, vec![legacy]).await;

        assert_eq!(
            app.heard.named("recent_emoji"),
            [json!(["🎉"]), json!(["😀", "🎉"])]
        );
    }

    /// Both in one batch make one change: the merge of the two, not a list
    /// that shows one of them for a moment.
    #[tokio::test(crate = "crate::testing::scoped")]
    async fn both_types_in_one_batch_tell_their_merge() {
        let (app, _account) = signed_in("emoji_one_batch").await;
        let stable = json!({
            "type": RECENT_EMOJI,
            "content": {"recent_emoji": [{"emoji": "🎉", "total": 1}]},
        });
        let legacy = json!({
            "type": LEGACY_RECENT_EMOJI,
            "content": {"recent_emoji": [["😀", 3]]},
        });

        account_data_arrives(&app, vec![stable, legacy]).await;

        assert_eq!(app.heard.named("recent_emoji"), [json!(["😀", "🎉"])]);
    }
}
