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

use super::{
    account_data::{
        fetched_account_data, fetched_account_data_if_any, save_account_data, stored_account_data,
    },
    rooms_create::session_of,
};
use crate::accounts::{Account, AccountEvent};
use crate::runtime::Session;
use meteor_dto::HubError;
use serde_json::{Map, Value, json};
use std::sync::{Arc, PoisonError};

pub(super) const RECENT_EMOJI: &str = "m.recent_emoji";
pub(super) const LEGACY_RECENT_EMOJI: &str = "io.element.recent_emoji";
const RECENT_EMOJI_FIELD: &str = "recent_emoji";

/// The spec's recommended limit, which Element keeps as well.
const MAX_RECENT_EMOJI: usize = 100;

/// Longer keys are not emoji; this keeps a stray reaction key from turning
/// up in the picker.
const MAX_EMOJI_LEN: usize = 64;

pub async fn recent_emoji(account: &Account) -> Result<Vec<String>, HubError> {
    Ok(stored_recent_emoji(&*session_of(account)?).await)
}

pub(super) async fn stored_recent_emoji(session: &Session) -> Vec<String> {
    let stable = stored_account_data(session, RECENT_EMOJI).await;
    let legacy = stored_account_data(session, LEGACY_RECENT_EMOJI).await;
    by_total(&merged_recent_emoji(&stable, &legacy))
}

/// Counts one use of each of `emoji`, e.g. a reaction or the emoji of a sent
/// message. Uses that come in while a write is running are written together
/// once it finishes, so a burst of reactions costs two writes, not one each.
pub fn record_recent_emoji(account: &Arc<Account>, emoji: Vec<String>) -> Result<(), HubError> {
    let emoji = valid_emoji(emoji);
    if emoji.is_empty() {
        return Ok(());
    }
    let session = session_of(account)?;
    let start_writer = {
        let mut pending = lock_pending(&session);
        pending.uses.extend(emoji);
        !std::mem::replace(&mut pending.is_writing, true)
    };
    if start_writer {
        let writer = write_pending_recent_emoji(account.clone(), session);
        account.tasks().spawn(writer);
    }
    Ok(())
}

#[derive(Default)]
pub(super) struct PendingRecentEmoji {
    uses: Vec<String>,
    is_writing: bool,
}

fn lock_pending(session: &Session) -> std::sync::MutexGuard<'_, PendingRecentEmoji> {
    session
        .account
        .recent_emoji
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
}

/// Runs as a task of the account, which ending the account drops.
async fn write_pending_recent_emoji(account: Arc<Account>, session: Arc<Session>) {
    loop {
        let uses = {
            let mut pending = lock_pending(&session);
            if pending.uses.is_empty() {
                pending.is_writing = false;
                return;
            }
            std::mem::take(&mut pending.uses)
        };
        // Recent emoji are a convenience: a failed write drops these uses
        // rather than retrying, and the next use writes again.
        if let Err(error) = write_recent_emoji(&account, &session, &uses).await {
            eprintln!("meteor: failed to save recent emoji: {}", error.message);
        }
    }
}

async fn write_recent_emoji(
    account: &Account,
    session: &Session,
    uses: &[String],
) -> Result<(), HubError> {
    let _edit = session.account.edits.lock().await;
    let mut stable = fetched_account_data(account, session, RECENT_EMOJI).await?;
    let mut legacy = fetched_account_data_if_any(account, session, LEGACY_RECENT_EMOJI).await?;
    let mut merged = merged_recent_emoji(&stable, legacy.as_ref().unwrap_or(&Value::Null));
    for emoji in uses {
        count_use(&mut merged, emoji);
    }
    put_stable_recent_emoji(&mut stable, &merged);
    save_account_data(account, session, RECENT_EMOJI, &stable).await?;
    if let Some(legacy) = legacy.as_mut() {
        put_legacy_recent_emoji(legacy, &merged);
        save_account_data(account, session, LEGACY_RECENT_EMOJI, legacy).await?;
    }
    account.emit(AccountEvent::RecentEmoji(by_total(&merged)));
    Ok(())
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
#[path = "account_emoji_tests.rs"]
mod tests;
