//! Taking an account off the disk, and finishing what a crash interrupted.

use super::layout::{
    self, AccountDir, AccountLockError, DATA_DIR, DOOMED_DATA_DIR, DOOMED_NATIVE_DIR, NATIVE_DIR,
    REPLACED_STORES_DIR,
};
use crate::notify::{AVATAR_CACHE_DIR, COUNTED_DIR, INBOX_DIR, TOLD_DIR, WANTED_KEYS_DIR};
use std::{io, path::Path};

/// Removes `account` with everything stored of it if `wanted` says so of the
/// account as it is under the locks, which nothing can change any more, and
/// returns whether it did. An account open in this process or another one
/// stays. A notification process using the account finishes first, or it would
/// write the session back into a directory that is gone. Blocks, for seconds
/// with a large store.
pub(super) fn remove_account_if(
    account: &AccountDir,
    wanted: impl FnOnce(&AccountDir) -> bool,
) -> Result<bool, AccountLockError> {
    let _layout = account
        .app_dir()
        .map(layout::take_layout)
        .transpose()
        .map_err(AccountLockError::Io)?;
    let _open = account.lock()?;
    if !wanted(account) {
        return Ok(false);
    }
    discard_account(account).map_err(AccountLockError::Io)?;
    Ok(true)
}

/// Marked first: an interruption anywhere from here on is finished by the next
/// start, which would otherwise take the account for one that lost its
/// session. Call under [`layout::take_layout`], holding the account's `.lock`.
fn discard_account(account: &AccountDir) -> io::Result<()> {
    #[cfg(test)]
    crate::testing::scope::part::<StoresOpenAtRemoval>().note(account);
    account.mark_for_discard()?;
    let session = account.lock_session_file()?;
    let _ = std::fs::remove_file(account.session_file());
    drop(session);
    remove_stores(account.path());
    remove_dir_if_present(&account.path().join(INBOX_DIR));
    remove_dir_if_present(&account.path().join(WANTED_KEYS_DIR));
    remove_dir_if_present(&account.path().join(TOLD_DIR));
    remove_dir_if_present(&account.path().join(COUNTED_DIR));
    remove_chat_backgrounds(account);
    remove_shared_caches_without_accounts(account);
    layout::remove_if_empty(account);
    Ok(())
}

/// The databases of an account that were still open, or were dropped without
/// being closed, when this process began removing the account, for tests to
/// see that the account closed them before it ended.
#[cfg(test)]
#[derive(Default)]
pub(crate) struct StoresOpenAtRemoval(std::sync::Mutex<Vec<std::path::PathBuf>>);

#[cfg(test)]
impl StoresOpenAtRemoval {
    fn note(&self, account: &AccountDir) {
        let open = meteor_net::testing::OpenStores::of_this_scope().under(account.path());
        self.found().extend(open);
    }

    fn found(&self) -> std::sync::MutexGuard<'_, Vec<std::path::PathBuf>> {
        self.0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub(crate) fn all(&self) -> Vec<std::path::PathBuf> {
        self.found().clone()
    }
}

/// The media cache is shared between accounts, so it goes once the last of
/// them is gone. The notifications' avatars are shared too, and don't say
/// whose rooms and people they show: they all go with any account, and those
/// of the accounts that stay are fetched again when next shown. Only for
/// directories in the app's own layout.
fn remove_shared_caches_without_accounts(account: &AccountDir) {
    let Some(app_dir) = account.app_dir() else {
        return;
    };
    remove_dir_if_present(&app_dir.join(AVATAR_CACHE_DIR));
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
/// Call under [`layout::take_layout`], holding the account's `.lock`.
fn settle_account(account: &AccountDir) {
    remove_dir_if_present(&account.path().join(DOOMED_DATA_DIR));
    remove_dir_if_present(&account.path().join(DOOMED_NATIVE_DIR));
    if account.is_marked_for_discard() {
        if let Err(error) = discard_account(account) {
            eprintln!("meteor: removing an account failed: {error}");
        }
    } else if account.lost_its_session() {
        if let Err(error) = account.set_needs_sign_in(true) {
            eprintln!("meteor: marking the account as signed out failed: {error}");
        }
    } else {
        layout::remove_if_empty(account);
    }
}

fn needs_settling(account: &AccountDir) -> bool {
    !account.is_signed_in()
        || account.lost_its_session()
        || account.path().join(DOOMED_DATA_DIR).exists()
        || account.path().join(DOOMED_NATIVE_DIR).exists()
}

/// In every account directory that needs it, removing those left empty. An
/// account another process has open is that process's to look after. A start
/// with nothing to clean up takes no lock, so it never waits for a
/// notification process.
pub(super) fn settle_accounts(app_dir: &Path) {
    let unsettled: Vec<AccountDir> = layout::account_dirs(app_dir)
        .into_iter()
        .filter(needs_settling)
        .collect();
    if unsettled.is_empty() {
        return;
    }
    let _layout = match layout::take_layout(app_dir) {
        Ok(layout) => layout,
        Err(error) => {
            eprintln!("meteor: locking the data directory failed: {error}");
            return;
        }
    };
    for account in unsettled {
        match account.lock() {
            Ok(_open) => settle_account(&account),
            Err(AccountLockError::Held) => {}
            Err(AccountLockError::Io(error)) => {
                eprintln!("meteor: locking an account failed: {error}");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{remove_account_if, settle_accounts};
    use crate::accounts::layout::{
        self, AccountDir, AccountLockError, DOOMED_DATA_DIR, SESSION_FILE,
    };
    use crate::crypto::{
        Holder, new_identity_kept,
        test_server::{ALICE, TestDevice, TestServer},
    };
    use crate::notify::{AVATAR_CACHE_DIR, COUNTED_DIR, INBOX_DIR, TOLD_DIR, WANTED_KEYS_DIR};
    use crate::testing::{OtherProcess, scratch_dir};
    use std::path::{Path, PathBuf};

    fn remove_account(account: &AccountDir) -> Result<bool, AccountLockError> {
        remove_account_if(account, |_| true)
    }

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

        assert!(remove_account(&gone).is_ok());

        assert!(!gone.path().exists());
        assert!(kept.has_session() && kept.store().exists());
    }

    /// What `account` keeps of the identities its resets made, after
    /// keeping one more if `making_one` says so.
    async fn kept_identities(account: &AccountDir, making_one: bool) -> usize {
        let created = std::fs::create_dir_all(account.store());
        assert!(created.is_ok(), "{created:?}");
        let server = TestServer::start().await;
        let device = TestDevice::at(
            &account.store(),
            &server.url,
            ALICE,
            "DEVICE",
            Holder::MainApp,
        )
        .await;
        if making_one {
            new_identity_kept(&device.driver).await;
        }
        let kept = crate::crypto::kept_identities(&device.driver.machine()).await;
        device.close().await;
        kept
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_removed_account_leaves_none_of_the_identities_its_resets_made() {
        let app = scratch_dir("remove-kept-identities");
        let gone = account(&app, "gone");
        assert_eq!(kept_identities(&gone, true).await, 1);
        assert_eq!(kept_identities(&gone, false).await, 1);

        assert!(remove_account(&gone).is_ok());

        assert_eq!(kept_identities(&gone, false).await, 0);
    }

    #[test]
    fn a_removed_account_leaves_no_notification_action() {
        let app = scratch_dir("remove-leftovers");
        let gone = account(&app, "gone");
        let inbox = gone.path().join(INBOX_DIR);
        let prepared = std::fs::create_dir_all(&inbox)
            .and_then(|()| std::fs::write(inbox.join("reply.json"), "{}"));
        assert!(prepared.is_ok(), "{prepared:?}");

        assert!(remove_account(&gone).is_ok());

        assert!(!gone.path().exists());
    }

    #[test]
    fn a_removed_account_leaves_none_of_the_keys_its_pushes_lacked() {
        let app = scratch_dir("remove-wanted-keys");
        let gone = account(&app, "gone");
        let wanted = gone.path().join(WANTED_KEYS_DIR);
        let prepared = std::fs::create_dir_all(&wanted)
            .and_then(|()| std::fs::write(wanted.join("00.json"), "{}"));
        assert!(prepared.is_ok(), "{prepared:?}");

        assert!(remove_account(&gone).is_ok());

        assert!(!gone.path().exists());
    }

    #[test]
    fn a_removed_account_leaves_none_of_the_events_its_notifications_told_of() {
        let app = scratch_dir("remove-told");
        let gone = account(&app, "gone");
        for marks in [TOLD_DIR, COUNTED_DIR] {
            let marks = gone.path().join(marks);
            let prepared =
                std::fs::create_dir_all(&marks).and_then(|()| std::fs::write(marks.join("00"), ""));
            assert!(prepared.is_ok(), "{prepared:?}");
        }

        assert!(remove_account(&gone).is_ok());

        assert!(!gone.path().exists());
    }

    #[test]
    fn a_removal_takes_the_chat_backgrounds_out_of_dart_s_way_first() {
        let app = scratch_dir("remove-backgrounds");
        let gone = account(&app, "gone");
        assert!(std::fs::create_dir_all(gone.chat_backgrounds()).is_ok());
        assert!(std::fs::write(gone.chat_backgrounds().join("wall.png"), b"png").is_ok());

        super::remove_chat_backgrounds(&gone);

        assert!(!gone.chat_backgrounds().exists());
    }

    #[test]
    fn the_media_cache_goes_with_the_last_account_only() {
        let app = scratch_dir("remove-media");
        let first = account(&app, "first");
        let second = account(&app, "second");
        let cache = layout::media_cache_dir(&app);
        assert!(std::fs::create_dir_all(&cache).is_ok());

        assert!(remove_account(&first).is_ok());
        assert!(cache.exists());

        assert!(remove_account(&second).is_ok());
        assert!(!cache.exists());
    }

    #[test]
    fn notification_avatars_go_with_any_account() {
        let app = scratch_dir("remove-notification-avatars");
        let first = account(&app, "first");
        let second = account(&app, "second");
        let avatars = app.join(AVATAR_CACHE_DIR);
        let picture = avatars.join("0".repeat(64));
        let keep =
            || std::fs::create_dir_all(&avatars).and_then(|()| std::fs::write(&picture, b""));
        let kept = keep();
        assert!(kept.is_ok(), "{kept:?}");

        assert!(remove_account(&first).is_ok());
        assert!(!avatars.exists());

        let kept = keep();
        assert!(kept.is_ok(), "{kept:?}");
        assert!(remove_account(&second).is_ok());
        assert!(!avatars.exists());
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

    #[test]
    fn an_account_open_in_another_process_is_not_removed() {
        let app = scratch_dir("remove-held");
        let held = account(&app, "held");
        let other_process = OtherProcess::holding_open(&held);

        let refused = remove_account(&held);

        assert!(
            matches!(refused, Err(AccountLockError::Held)),
            "{refused:?}"
        );
        assert!(held.has_session() && held.store().exists() && held.native().exists());
        assert!(!held.is_marked_for_discard());
        assert!(matches!(held.lock(), Err(AccountLockError::Held)));
        drop(other_process);
        assert!(remove_account(&held).is_ok());
        assert!(!held.path().exists());
    }

    #[test]
    fn a_start_leaves_alone_what_another_process_has_open() {
        let app = scratch_dir("settle-held");
        let discarded = account(&app, "discarded");
        let doomed_store = discarded.path().join(DOOMED_DATA_DIR);
        let lost = account(&app, "lost");
        let prepared = discarded
            .mark_for_discard()
            .and_then(|()| std::fs::create_dir_all(&doomed_store))
            .and_then(|()| std::fs::remove_file(lost.session_file()));
        assert!(prepared.is_ok(), "{prepared:?}");
        let holding_discarded = OtherProcess::holding_open(&discarded);
        let holding_lost = OtherProcess::holding_open(&lost);

        settle_accounts(&app);

        assert!(discarded.store().exists() && doomed_store.exists());
        assert!(!lost.card().needs_sign_in);
        drop((holding_discarded, holding_lost));
        settle_accounts(&app);
        assert!(!discarded.path().exists());
        assert!(lost.card().needs_sign_in);
    }

    #[test]
    fn a_removal_sees_the_account_as_it_is_under_the_locks() {
        let app = scratch_dir("remove-if");
        let kept = account(&app, "kept");

        let removed = remove_account_if(&kept, |_| false);

        assert!(matches!(removed, Ok(false)), "{removed:?}");
        assert!(kept.has_session());
    }

    #[test]
    fn a_removal_that_cannot_lock_the_layout_removes_nothing() {
        let app = scratch_dir("remove-no-layout");
        let kept = account(&app, "kept");
        let layout_lock = app.join(layout::LAYOUT_LOCK_FILE);
        assert!(std::fs::create_dir(&layout_lock).is_ok());

        let refused = remove_account(&kept);

        assert!(
            matches!(refused, Err(AccountLockError::Io(_))),
            "{refused:?}"
        );
        assert!(kept.has_session() && kept.store().exists());
    }

    /// Files of builds from before the first release, which no build writes
    /// or knows any more.
    fn with_what_earlier_builds_left(account: &AccountDir) {
        let unknown = account.path().join("unknown").join("deeper");
        let written = std::fs::write(account.path().join("migration.lock"), "")
            .and_then(|()| std::fs::write(account.path().join("avatar"), b"picture"))
            .and_then(|()| std::fs::create_dir_all(&unknown))
            .and_then(|()| std::fs::write(unknown.join("file"), b"left"));
        assert!(written.is_ok(), "{written:?}");
    }

    /// Every path under `root` but `except`, with the contents of the files.
    fn tree(root: &Path, except: &Path) -> Vec<(PathBuf, Option<Vec<u8>>)> {
        let mut found = Vec::new();
        let mut pending = vec![root.to_path_buf()];
        while let Some(directory) = pending.pop() {
            let entries = std::fs::read_dir(&directory);
            assert!(entries.is_ok(), "{entries:?}");
            for path in entries.into_iter().flatten().flatten().map(|e| e.path()) {
                if path == except {
                    continue;
                }
                let metadata = std::fs::symlink_metadata(&path);
                if metadata.is_ok_and(|metadata| metadata.is_dir()) {
                    pending.push(path.clone());
                    found.push((path, None));
                } else {
                    let contents = std::fs::read(&path).ok();
                    found.push((path, contents));
                }
            }
        }
        found.sort();
        found
    }

    #[test]
    fn signing_out_takes_the_directory_with_whatever_else_is_in_it() {
        let app = scratch_dir("remove-unknown-files");
        let gone = account(&app, "gone");
        let kept = account(&app, "kept");
        with_what_earlier_builds_left(&gone);
        with_what_earlier_builds_left(&kept);
        let written = std::fs::write(app.join("active_account"), "kept")
            .and_then(|()| std::fs::write(app.join("unknown"), b"of the app"))
            .and_then(|()| layout::take_layout(&app).map(drop));
        assert!(written.is_ok(), "{written:?}");
        #[cfg(unix)]
        {
            let linked = std::os::unix::fs::symlink(kept.path(), gone.path().join("to-kept"))
                .and_then(|()| {
                    std::os::unix::fs::symlink(app.join("unknown"), gone.path().join("to-file"))
                });
            assert!(linked.is_ok(), "{linked:?}");
        }
        let before = tree(&app, gone.path());

        assert!(remove_account(&gone).is_ok());

        assert!(!gone.path().exists());
        assert_eq!(tree(&app, gone.path()), before);
    }

    #[test]
    fn a_discarded_directory_whose_stores_are_still_there_keeps_everything() {
        let app = scratch_dir("remove-unknown-with-store");
        let discarded = account(&app, "discarded");
        with_what_earlier_builds_left(&discarded);
        let prepared = discarded
            .mark_for_discard()
            .and_then(|()| std::fs::remove_file(discarded.session_file()))
            .and_then(|()| std::fs::remove_dir_all(discarded.native()))
            .and_then(|()| std::fs::write(discarded.store().join("crypto.sqlite3"), b"keys"));
        assert!(prepared.is_ok(), "{prepared:?}");
        let before = tree(&app, &app.join("none"));

        layout::remove_if_empty(&discarded);

        assert_eq!(tree(&app, &app.join("none")), before);
    }

    /// The lock of a notification process, which a start with nothing to
    /// settle doesn't wait for: with one waiting, this test would never end.
    #[test]
    fn a_start_after_signing_out_with_files_of_earlier_builds_takes_no_lock() {
        let app = scratch_dir("settle-nothing-left");
        let gone = account(&app, "gone");
        let kept = account(&app, "kept");
        with_what_earlier_builds_left(&gone);
        assert!(remove_account(&gone).is_ok());
        let notification_process = layout::hold_layout(&app);
        assert!(notification_process.is_ok(), "{notification_process:?}");

        settle_accounts(&app);

        assert!(kept.has_session() && kept.store().exists());
        drop(notification_process);
    }
}
