//! Recently used emoji, kept in global account data so they follow the
//! account across devices.
//!
//! Recent emoji are shared with Element. The spec's `m.recent_emoji`
//! (`{"recent_emoji": [{"emoji": …, "total": …}, …]}`, most recently used
//! first) is what Element Web reads and writes; Element X and older Element
//! Web still use Element's `io.element.recent_emoji`
//! (`{"recent_emoji": [[emoji, total], …]}`). Both are read and merged the
//! way Element Web merges them: the entries of `m.recent_emoji` in their
//! order, then those only the legacy list has, each with the higher of its
//! two totals. A use is written to `m.recent_emoji` as that merged list, like
//! Element Web does, and to the legacy type too when the account has it, so
//! clients that only know the legacy type keep seeing the same list. Element
//! shows them sorted by total, ties in recency order.

use super::data::{
    ACCOUNT_DATA_EDIT, fetched_account_data, fetched_account_data_if_any, save_account_data,
    stored_account_data,
};
use crate::client::session::lifecycle::{
    check_issuing_session, check_session, current_client, current_session, issuing_session,
    run_in_session,
};
use crate::client::session::registry;
use crate::client::session::registry::{SessionGuard, SessionLocal};
use crate::client::session::sync::command_tasks;
use crate::client::session::tasks::SessionTasks;
use crate::error::HubResult;
use crate::ffi::events;
use matrix_sdk::{
    Client,
    ruma::{events::AnyGlobalAccountDataEvent, serde::Raw},
};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use std::sync::Arc;

const RECENT_EMOJI: &str = "m.recent_emoji";
const LEGACY_RECENT_EMOJI: &str = "io.element.recent_emoji";
const RECENT_EMOJI_FIELD: &str = "recent_emoji";

/// The spec's recommended limit, which Element keeps as well.
const MAX_RECENT_EMOJI: usize = 100;

/// Longer keys are not emoji; this keeps a stray reaction key from turning
/// up in the picker.
const MAX_EMOJI_LEN: usize = 64;

pub async fn recent_emoji() -> HubResult<Vec<String>> {
    let client = current_client().await?;
    Ok(stored_recent_emoji(&client).await)
}

async fn stored_recent_emoji(client: &Client) -> Vec<String> {
    let stable = stored_account_data(client, RECENT_EMOJI).await;
    let legacy = stored_account_data(client, LEGACY_RECENT_EMOJI).await;
    by_total(&merged_recent_emoji(&stable, &legacy))
}

/// Counts one use of each of `emoji`, e.g. a reaction or the emoji of a sent
/// message. Uses that come in while a write is running are written together
/// once it finishes, so a burst of reactions costs two writes, not one each.
pub fn record_recent_emoji(emoji: Vec<String>) -> HubResult<()> {
    let emoji = valid_emoji(emoji);
    if emoji.is_empty() {
        return Ok(());
    }
    check_issuing_session()?;
    let session = issuing_session().unwrap_or_else(current_session);
    let tasks = command_tasks()?;
    let start_writer = {
        let mut pending = lock_pending();
        // The writer of an ended session ended with it; this session gets a
        // writer of its own.
        if pending.session != session {
            *pending = PendingRecentEmoji {
                session,
                ..PendingRecentEmoji::default()
            };
        }
        pending.uses.extend(emoji);
        !std::mem::replace(&mut pending.is_writing, true)
    };
    if start_writer {
        tasks.spawn(run_in_session(session, write_pending_recent_emoji(session)));
    }
    Ok(())
}

#[derive(Default)]
struct PendingRecentEmoji {
    session: u64,
    uses: Vec<String>,
    is_writing: bool,
}

static PENDING_RECENT_EMOJI: SessionLocal<parking_lot::Mutex<PendingRecentEmoji>> =
    SessionLocal::new(parking_lot::Mutex::default);

fn lock_pending() -> SessionGuard<PendingRecentEmoji> {
    PENDING_RECENT_EMOJI.current().lock_arc()
}

/// Runs as a task of `session`, which ending the session drops.
async fn write_pending_recent_emoji(session: u64) {
    loop {
        let uses = {
            let mut pending = lock_pending();
            if pending.session != session || pending.uses.is_empty() {
                if pending.session == session {
                    pending.is_writing = false;
                }
                return;
            }
            std::mem::take(&mut pending.uses)
        };
        // Recent emoji are a convenience: a failed write drops these uses
        // rather than retrying, and the next use writes again.
        if let Err(error) = write_recent_emoji(session, &uses).await {
            eprintln!("meteor: failed to save recent emoji: {}", error.message);
        }
    }
}

pub(in crate::client) async fn write_recent_emoji(session: u64, uses: &[String]) -> HubResult<()> {
    let client = current_client().await?;
    let _edit = ACCOUNT_DATA_EDIT.current().lock_owned().await;
    check_session(Some(session))?;
    let mut stable = fetched_account_data(&client, RECENT_EMOJI).await?;
    let mut legacy = fetched_account_data_if_any(&client, LEGACY_RECENT_EMOJI).await?;
    let mut merged = merged_recent_emoji(&stable, legacy.as_ref().unwrap_or(&Value::Null));
    for emoji in uses {
        count_use(&mut merged, emoji);
    }
    put_stable_recent_emoji(&mut stable, &merged);
    check_session(Some(session))?;
    save_account_data(&client, RECENT_EMOJI, &stable).await?;
    if let Some(legacy) = legacy.as_mut() {
        put_legacy_recent_emoji(legacy, &merged);
        check_session(Some(session))?;
        save_account_data(&client, LEGACY_RECENT_EMOJI, legacy).await?;
    }
    check_session(Some(session))?;
    events::recent_emoji(&registry::running(), &by_total(&merged));
    Ok(())
}

/// Passes changes from other devices and clients on to Dart as sync
/// delivers them, every event in sync order.
pub(in crate::client) fn spawn_emoji_preferences_listener(
    client: Arc<Client>,
    tasks: &SessionTasks,
) {
    let session = registry::running();
    let handle = client.add_event_handler(
        move |event: Raw<AnyGlobalAccountDataEvent>, client: Client| {
            registry::run_in(session.clone(), async move {
                if let Ok(event) = event.deserialize_as_unchecked::<RawAccountDataEvent>() {
                    publish_change(&client, &event).await;
                }
            })
        },
    );
    let handler_guard = client.event_handler_drop_guard(handle);
    tasks.spawn(async move {
        let _handler_guard = handler_guard;
        std::future::pending::<()>().await;
    });
}

/// The event's own content stands in for its type's stored copy, which the
/// handler may run before.
async fn publish_change(client: &Client, event: &RawAccountDataEvent) {
    match event.event_type.as_str() {
        RECENT_EMOJI => {
            let legacy = stored_account_data(client, LEGACY_RECENT_EMOJI).await;
            events::recent_emoji(
                &registry::running(),
                &by_total(&merged_recent_emoji(&event.content, &legacy)),
            );
        }
        LEGACY_RECENT_EMOJI => {
            let stable = stored_account_data(client, RECENT_EMOJI).await;
            events::recent_emoji(
                &registry::running(),
                &by_total(&merged_recent_emoji(&stable, &event.content)),
            );
        }
        _ => {}
    }
}

#[derive(Deserialize)]
struct RawAccountDataEvent {
    #[serde(rename = "type")]
    event_type: String,
    #[serde(default)]
    content: Value,
}

fn is_valid_emoji(emoji: &str) -> bool {
    !emoji.is_empty() && emoji.len() <= MAX_EMOJI_LEN && !emoji.starts_with("mxc://")
}

fn valid_emoji(emoji: Vec<String>) -> Vec<String> {
    let mut valid: Vec<String> = Vec::with_capacity(emoji.len());
    for emoji in emoji {
        let emoji = emoji.trim();
        if is_valid_emoji(emoji) && !valid.iter().any(|seen| seen == emoji) {
            valid.push(emoji.to_owned());
        }
    }
    valid
}

/// A recently used emoji and how often it was used in total.
type RecentEmoji = (String, u64);

fn recent_list(content: &Value) -> &[Value] {
    content
        .get(RECENT_EMOJI_FIELD)
        .and_then(Value::as_array)
        .map_or(&[], Vec::as_slice)
}

/// `{"emoji": …, "total": …}`, as `m.recent_emoji` keeps it.
fn stable_entry(entry: &Value) -> Option<(&str, u64)> {
    let emoji = entry.get("emoji")?.as_str()?;
    let total = entry.get("total")?.as_u64()?;
    is_valid_emoji(emoji).then_some((emoji, total))
}

/// `[emoji, total]`, as `io.element.recent_emoji` keeps it.
fn legacy_entry(entry: &Value) -> Option<(&str, u64)> {
    let emoji = entry.get(0)?.as_str()?;
    let total = entry.get(1)?.as_u64()?;
    is_valid_emoji(emoji).then_some((emoji, total))
}

/// The two lists merged like Element Web merges them: `stable`'s entries in
/// their order, then those only `legacy` has, each emoji once with the
/// highest total either list gives it. Malformed entries are skipped.
fn merged_recent_emoji(stable: &Value, legacy: &Value) -> Vec<RecentEmoji> {
    let mut merged: Vec<RecentEmoji> = Vec::new();
    let stable_entries = recent_list(stable).iter().filter_map(stable_entry);
    let legacy_entries = recent_list(legacy).iter().filter_map(legacy_entry);
    for (emoji, total) in stable_entries.chain(legacy_entries) {
        match merged.iter_mut().find(|(seen, _)| seen == emoji) {
            Some((_, merged_total)) => *merged_total = (*merged_total).max(total),
            None => merged.push((emoji.to_owned(), total)),
        }
    }
    merged
}

/// The most used first, ties most recent first, like Element shows them.
fn by_total(recent: &[RecentEmoji]) -> Vec<String> {
    let mut sorted: Vec<&RecentEmoji> = recent.iter().take(MAX_RECENT_EMOJI).collect();
    sorted.sort_by_key(|(_, total)| std::cmp::Reverse(*total));
    sorted.into_iter().map(|(emoji, _)| emoji.clone()).collect()
}

/// Moves `emoji` to the front with its total increased, as Element does.
fn count_use(recent: &mut Vec<RecentEmoji>, emoji: &str) {
    let total = match recent.iter().position(|(seen, _)| seen == emoji) {
        Some(index) => recent.remove(index).1,
        None => 0,
    };
    recent.insert(0, (emoji.to_owned(), total.saturating_add(1)));
    recent.truncate(MAX_RECENT_EMOJI);
}

/// Writes `recent` into `content` with `entry` building each list entry from
/// the one `content` already has for that emoji, if any, so fields other
/// clients keep in the content or in an entry survive.
fn put_recent_emoji(
    content: &mut Value,
    recent: &[RecentEmoji],
    emoji_of: fn(&Value) -> Option<(&str, u64)>,
    entry: fn(Option<Value>, &str, u64) -> Value,
) {
    if !content.is_object() {
        *content = json!({});
    }
    let Some(object) = content.as_object_mut() else {
        return;
    };
    let mut previous: Vec<Value> = match object.remove(RECENT_EMOJI_FIELD) {
        Some(Value::Array(list)) => list,
        _ => Vec::new(),
    };
    let list = recent
        .iter()
        .map(|(emoji, total)| {
            let existing = previous
                .iter()
                .position(|entry| emoji_of(entry).is_some_and(|(seen, _)| seen == emoji))
                .map(|index| previous.swap_remove(index));
            entry(existing, emoji, *total)
        })
        .collect();
    object.insert(RECENT_EMOJI_FIELD.to_owned(), Value::Array(list));
}

fn put_stable_recent_emoji(content: &mut Value, recent: &[RecentEmoji]) {
    put_recent_emoji(content, recent, stable_entry, |existing, emoji, total| {
        let mut entry = match existing {
            Some(Value::Object(entry)) => entry,
            _ => Map::new(),
        };
        entry.insert("emoji".to_owned(), json!(emoji));
        entry.insert("total".to_owned(), json!(total));
        Value::Object(entry)
    });
}

fn put_legacy_recent_emoji(content: &mut Value, recent: &[RecentEmoji]) {
    put_recent_emoji(
        content,
        recent,
        legacy_entry,
        |existing, emoji, total| match existing {
            Some(Value::Array(mut entry)) if entry.len() >= 2 => {
                entry[1] = json!(total);
                Value::Array(entry)
            }
            _ => json!([emoji, total]),
        },
    );
}

#[cfg(test)]
mod tests {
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
        use matrix_sdk::ruma::{
            UInt,
            events::recent_emoji::{RecentEmoji as SpecRecentEmoji, RecentEmojiEventContent},
        };
        #[derive(Deserialize)]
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
}
