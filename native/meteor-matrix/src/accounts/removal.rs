//! Taking an account off the disk, and finishing what a crash interrupted.

use super::layout::{
    self, AccountDir, DATA_DIR, DOOMED_DATA_DIR, DOOMED_NATIVE_DIR, NATIVE_DIR, REPLACED_STORES_DIR,
};
use std::{io, path::Path};

/// Removes `account` with everything stored of it. The account must be closed.
/// A notification process using the account finishes first, or it would write
/// the session back into a directory that is gone. Blocks, for seconds with a
/// large store.
pub fn remove_account(account: &AccountDir) {
    let layout = account.app_dir().map(layout::take_layout).transpose();
    if let Err(error) = &layout {
        eprintln!("meteor: locking the data directory failed: {error}");
    }
    discard_account(account);
    drop(layout);
}

/// Marked first: an interruption anywhere from here on is finished by the next
/// start, which would otherwise take the account for one that lost its
/// session. Call under [`layout::take_layout`].
fn discard_account(account: &AccountDir) {
    if let Err(error) = account.mark_for_discard() {
        eprintln!("meteor: marking the account for removal failed: {error}");
    }
    let lock = account.lock_session_file();
    if let Err(error) = &lock {
        eprintln!("meteor: locking the session file failed: {error}");
    }
    let _ = std::fs::remove_file(account.session_file());
    drop(lock);
    remove_stores(account.path());
    remove_chat_backgrounds(account);
    remove_media_cache_without_accounts(account);
    layout::remove_if_empty(account);
}

/// The media cache is shared between accounts, so it goes once the last of
/// them is gone. Only for directories in the app's own layout.
fn remove_media_cache_without_accounts(account: &AccountDir) {
    let Some(app_dir) = account.app_dir() else {
        return;
    };
    if layout::account_dirs(app_dir)
        .iter()
        .any(AccountDir::has_session)
    {
        return;
    }
    remove_dir_if_present(&layout::media_cache_dir(app_dir));
}

fn remove_stores(dir: &Path) {
    remove_dir_if_present(&dir.join(REPLACED_STORES_DIR));
    remove_by_moving_away(&dir.join(DATA_DIR), &dir.join(DOOMED_DATA_DIR));
    remove_by_moving_away(&dir.join(NATIVE_DIR), &dir.join(DOOMED_NATIVE_DIR));
}

/// A connection that outlived the account's end could still recreate a
/// database file inside a directory that is being deleted in place. Moving the
/// directory away first makes such connections fail instead, so nothing can
/// refill it. Whatever is left over is removed on the next start by
/// [`settle_account`].
fn remove_by_moving_away(directory: &Path, doomed: &Path) {
    remove_dir_if_present(doomed);
    match std::fs::rename(directory, doomed) {
        Ok(()) => remove_dir_if_present(doomed),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => {
            eprintln!(
                "meteor: moving {} away failed: {error}",
                directory.display()
            );
            remove_dir_if_present(directory);
        }
    }
}

/// Dart may still be writing here, as an account can end without it knowing
/// beforehand. It never creates the directory, so once this is moved away its
/// writes fail instead of bringing the directory back.
fn remove_chat_backgrounds(account: &AccountDir) {
    remove_by_moving_away(
        &account.chat_backgrounds(),
        &account.doomed_chat_backgrounds(),
    );
}

fn remove_dir_if_present(path: &Path) {
    match std::fs::remove_dir_all(path) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => eprintln!("meteor: removing {} failed: {error}", path.display()),
    }
}

/// Finishes what a crash, or a file another process held open, interrupted:
/// a removal or a login, which the marker tells. Without it a missing session
/// file is an accident, and the stores may hold the only copy of the keys.
fn settle_account(account: &AccountDir) {
    remove_dir_if_present(&account.path().join(DOOMED_DATA_DIR));
    remove_dir_if_present(&account.path().join(DOOMED_NATIVE_DIR));
    if account.is_marked_for_discard() {
        discard_account(account);
    } else if account.lost_its_session() {
        if let Err(error) = account.set_needs_sign_in(true) {
            eprintln!("meteor: marking the account as signed out failed: {error}");
        }
    } else {
        layout::remove_if_empty(account);
    }
}

/// In every account directory, removing the directories left empty. Only
/// those take the layout, so that a start with nothing to clean up never waits
/// for a notification process. Run it while no account is open.
pub(super) fn settle_accounts(app_dir: &Path) {
    let dirs = layout::account_dirs(app_dir);
    let _layout = if dirs.iter().all(AccountDir::is_signed_in) {
        None
    } else {
        match layout::take_layout(app_dir) {
            Ok(layout) => Some(layout),
            Err(error) => {
                eprintln!("meteor: locking the data directory failed: {error}");
                return;
            }
        }
    };
    for dir in dirs {
        settle_account(&dir);
    }
}

#[cfg(test)]
mod tests {
    use super::{remove_account, settle_accounts};
    use crate::accounts::layout::{self, AccountDir, DOOMED_DATA_DIR, SESSION_FILE};
    use crate::testing::scratch_dir;
    use std::path::Path;

    fn account(app: &Path, id: &str) -> AccountDir {
        let account = AccountDir::at(app.join("accounts").join(id));
        let created = std::fs::create_dir_all(account.store())
            .and_then(|()| std::fs::create_dir_all(account.native()))
            .and_then(|()| std::fs::create_dir_all(account.chat_backgrounds()))
            .and_then(|()| std::fs::write(account.path().join(SESSION_FILE), "{}"));
        assert!(created.is_ok(), "{created:?}");
        account
    }

    #[test]
    fn a_removed_account_leaves_nothing_behind() {
        let app = scratch_dir("remove-account");
        let gone = account(&app, "gone");
        let kept = account(&app, "kept");

        remove_account(&gone);

        assert!(!gone.path().exists());
        assert!(kept.has_session() && kept.store().exists());
    }

    #[test]
    fn the_media_cache_goes_with_the_last_account_only() {
        let app = scratch_dir("remove-media");
        let first = account(&app, "first");
        let second = account(&app, "second");
        let cache = layout::media_cache_dir(&app);
        assert!(std::fs::create_dir_all(&cache).is_ok());

        remove_account(&first);
        assert!(cache.exists());

        remove_account(&second);
        assert!(!cache.exists());
    }

    #[test]
    fn a_removal_cut_short_is_finished_by_the_next_start() {
        let app = scratch_dir("settle-discard");
        let interrupted = account(&app, "interrupted");
        let marked = interrupted.mark_for_discard();
        assert!(marked.is_ok(), "{marked:?}");

        settle_accounts(&app);

        assert!(!interrupted.path().exists());
    }

    #[test]
    fn a_login_that_never_finished_goes_at_the_next_start() {
        let app = scratch_dir("settle-login");
        let unfinished = layout::new_login_dir(&app);

        settle_accounts(&app);

        assert!(!unfinished.path().exists());
    }

    #[test]
    fn a_session_file_lost_by_accident_keeps_the_stores_and_asks_for_a_sign_in() {
        let app = scratch_dir("settle-lost");
        let lost = account(&app, "lost");
        assert!(std::fs::remove_file(lost.session_file()).is_ok());

        settle_accounts(&app);

        assert!(lost.store().exists());
        assert!(lost.card().needs_sign_in);
    }

    #[test]
    fn a_store_on_its_way_out_is_gone_after_the_next_start() {
        let app = scratch_dir("settle-doomed");
        let kept = account(&app, "kept");
        let doomed = kept.path().join(DOOMED_DATA_DIR);
        assert!(std::fs::create_dir_all(&doomed).is_ok());

        settle_accounts(&app);

        assert!(!doomed.exists());
        assert!(kept.has_session());
    }
}
