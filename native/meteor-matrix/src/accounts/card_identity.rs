//! Copies each account's user ID and homeserver from its stored session into
//! its card, where accounts added since keep them from their login on, so that
//! an account stays recognizable should its session file be lost.
//!
//! Temporary: delete this module, and its call, before the first release
//! (tracked in #314). Nobody outside development builds has such a card.

use super::{layout, stored_session::StoredIdentity};
use std::path::Path;

pub(super) fn record_identities(app_dir: &Path) {
    for (dir, mut card) in layout::signed_in_account_dirs(app_dir) {
        if card.user_id.is_some() {
            continue;
        }
        let Some(identity) = StoredIdentity::read(&dir) else {
            continue;
        };
        card.user_id = Some(identity.user_id);
        card.homeserver_url = Some(identity.homeserver_url);
        if let Err(error) = dir.write_card(&card) {
            eprintln!("meteor: recording the account for the account switcher failed: {error}");
        }
    }
}
