//! What sync changed of the account, passed on as it is committed: another
//! device's edits show here without a restart.

use super::{
    account_data::stored_account_data,
    account_emoji::{LEGACY_RECENT_EMOJI, RECENT_EMOJI, stored_recent_emoji},
    account_ignored::{IGNORED_USER_LIST, ignored_in},
    account_packs::{
        EMOTE_ROOMS, USER_EMOTES, publish_all_packs_changed, publish_room_pack_changes,
    },
};
use crate::accounts::{Account, AccountEvent};
use crate::rooms::ApplyOutcome;
use crate::runtime::Session;
use meteor_sync::SyncBatch;

/// The store has what `batch` brought by now, so that is what gets read.
pub(crate) async fn publish_account_changes(
    account: &Account,
    session: &Session,
    batch: &SyncBatch,
    outcome: &ApplyOutcome,
) {
    let changed = |event_type: &str| {
        outcome
            .changed_account_data
            .iter()
            .any(|changed| changed.to_string() == event_type)
    };
    if changed(IGNORED_USER_LIST) {
        let content = stored_account_data(session, IGNORED_USER_LIST).await;
        account.emit(AccountEvent::IgnoredUsers(ignored_in(&content)));
        session.sync.settle_previews();
    }
    if changed(RECENT_EMOJI) || changed(LEGACY_RECENT_EMOJI) {
        let recent = stored_recent_emoji(session).await;
        account.emit(AccountEvent::RecentEmoji(recent));
    }
    if changed(USER_EMOTES) || changed(EMOTE_ROOMS) {
        publish_all_packs_changed(account, session);
    }
    publish_room_pack_changes(account, session, batch, outcome);
}

#[cfg(test)]
#[path = "account_changes_tests.rs"]
mod tests;
