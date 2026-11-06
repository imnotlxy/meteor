//! Copies each account's user ID and homeserver from its stored session into
//! its card, where accounts added since keep them from their login on, so that
//! an account stays recognizable should its session file be lost.
//!
//! Temporary: delete this module, and its call, before the first release
//! (tracked in #314). Nobody outside development builds has such a card.

use super::{
    layout::{self, AccountDir},
    stored_session::StoredIdentity,
};
use std::path::Path;

pub(super) fn record_identities(app_dir: &Path) {
    let unrecorded: Vec<AccountDir> = layout::signed_in_account_dirs(app_dir)
        .into_iter()
        .filter(|(_, card)| card.user_id.is_none())
        .map(|(dir, _)| dir)
        .collect();
    if unrecorded.is_empty() {
        return;
    }
    // Another process may be removing one of them.
    let _layout = match layout::hold_layout(app_dir) {
        Ok(layout) => layout,
        Err(error) => {
            eprintln!("meteor: locking the data directory failed: {error}");
            return;
        }
    };
    for dir in unrecorded {
        let Some(identity) = StoredIdentity::read(&dir) else {
            continue;
        };
        let recorded = dir.update_card(|card| {
            card.user_id = Some(identity.user_id);
            card.homeserver_url = Some(identity.homeserver_url);
            Ok(())
        });
        if let Err(error) = recorded {
            eprintln!("meteor: recording the account for the account switcher failed: {error}");
        }
    }
}
