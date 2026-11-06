//! An account whose stores are damaged: what can be rebuilt is, and whatever
//! can't be stays in the switcher waiting for a new login, with its files
//! untouched, instead of going away with the account's keys.

use super::account_switch_tests::{
    UNREACHABLE_HOMESERVER, active_account_marker, pending_client, run, running_account, signed_in,
    stop_everything,
};
use super::{
    AccountCard, MAIN_PROCESS_LOCK_HOLDER, MAIN_SESSION_TESTS, SESSION_SWITCH, account_summary,
    accounts_of_user, client_restored_at, install_session_persistence_at, remove_account_in,
    start_main_account_in, start_new_account, switch_account_in,
};
use crate::client::session::{
    card_identity,
    layout::{self, AccountDir},
    registry,
    store_repair::{SdkStore, rebuild_damaged_stores},
    validity::RestoreFailure,
};
use crate::client::testing::scratch_dir;
use crate::error::{ErrorCode, HubResult};
use crate::ffi::events::posted_events_for_tests;
use matrix_sdk::{
    SessionMeta, SessionTokens,
    authentication::matrix::MatrixSession,
    ruma::{OwnedUserId, owned_device_id},
};
use std::path::{Path, PathBuf};

const SQLITE_HEADER: &[u8] = b"SQLite format 3\0";

fn database(account: &AccountDir, store: SdkStore) -> PathBuf {
    account.store().join(store.database_name())
}

/// Leaves the file SQLite refuses as not being a database, whatever the
/// account last wrote to it.
fn damage(account: &AccountDir, store: SdkStore) {
    let file = database(account, store);
    for sidecar in ["-wal", "-shm"] {
        let mut path = file.clone().into_os_string();
        path.push(sidecar);
        let _ = std::fs::remove_file(path);
    }
    let written = std::fs::write(&file, [0x5a_u8; 4096]);
    assert!(written.is_ok(), "{written:?}");
}

fn contents(file: &Path) -> Vec<u8> {
    match std::fs::read(file) {
        Ok(contents) => contents,
        Err(error) => panic!("reading {} failed: {error}", file.display()),
    }
}

async fn identity_key() -> Option<String> {
    let client = registry::current().client()?.clone();
    client.encryption().ed25519_key().await
}

/// The accounts `first` and `second`, each with stores it wrote while
/// running, `first` running now. Returns `second`'s identity key.
async fn two_accounts_that_ran(app: &Path) -> (AccountDir, AccountDir, Option<String>) {
    let first = signed_in(app, "first");
    let second = signed_in(app, "second");
    run(&second).await;
    let key = identity_key().await;
    assert!(key.is_some());
    let switched = switch_account_in(app, "first".to_owned()).await;
    assert!(switched.is_ok(), "{switched:?}");
    (first, second, key)
}

fn assert_needs_sign_in(result: HubResult<()>) {
    match result {
        Err(error) => assert_eq!(error.code, ErrorCode::NeedsSignIn, "{error:?}"),
        Ok(()) => panic!("a lost session started"),
    }
}

async fn assert_switch_rebuilds(store: SdkStore) {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("rebuild");
    let (_, second, key) = two_accounts_that_ran(&app).await;
    let session_before = contents(&second.session_file());
    damage(&second, store);

    let switched = switch_account_in(&app, "second".to_owned()).await;

    let running = running_account();
    let key_after = identity_key().await;
    let session_after = contents(&second.session_file());
    let rebuilt = contents(&database(&second, store));
    let marked = second.card().needs_sign_in;
    stop_everything(&app).await;
    assert!(switched.is_ok(), "{switched:?}");
    assert_eq!(running, Some(second));
    assert_eq!(key_after, key, "the device identity must survive");
    assert_eq!(session_after, session_before);
    assert!(rebuilt.starts_with(SQLITE_HEADER));
    assert!(!marked);
}

#[tokio::test]
async fn a_damaged_state_store_is_rebuilt_and_the_account_goes_on() {
    assert_switch_rebuilds(SdkStore::State).await;
}

#[tokio::test]
async fn a_damaged_event_cache_is_rebuilt_and_the_account_goes_on() {
    assert_switch_rebuilds(SdkStore::EventCache).await;
}

#[tokio::test]
async fn a_damaged_media_store_is_rebuilt_and_the_account_goes_on() {
    assert_switch_rebuilds(SdkStore::Media).await;
}

/// Compared by what it holds, not by its bytes: every open by the SDK may
/// rewrite the file's statistics pages.
#[tokio::test]
async fn a_rebuild_keeps_the_device_identity_in_the_crypto_store() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("rebuild-crypto");
    let (_, second, key) = two_accounts_that_ran(&app).await;
    damage(&second, SdkStore::State);

    let rebuilt = rebuild_damaged_stores(&second, None).await;

    let state_left = database(&second, SdkStore::State).exists();
    let switched = switch_account_in(&app, "second".to_owned()).await;
    let key_after = identity_key().await;
    stop_everything(&app).await;
    assert!(matches!(rebuilt, Ok(true)), "{rebuilt:?}");
    assert!(!state_left);
    assert!(switched.is_ok(), "{switched:?}");
    assert_eq!(key_after, key);
}

#[tokio::test]
async fn a_damaged_crypto_store_keeps_the_account_for_a_new_login() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("crypto-damaged");
    let (first, second, _) = two_accounts_that_ran(&app).await;
    damage(&second, SdkStore::Crypto);
    let crypto_before = contents(&database(&second, SdkStore::Crypto));

    let switched = switch_account_in(&app, "second".to_owned()).await;

    let running = running_account();
    let marker = active_account_marker(&app);
    let crypto_after = contents(&database(&second, SdkStore::Crypto));
    let summary = account_summary(&second, second.card(), None);
    let has_session = second.has_session();
    stop_everything(&app).await;
    assert_needs_sign_in(switched);
    assert_eq!(running, Some(first));
    assert_eq!(marker.as_deref(), Some("first"));
    assert_eq!(crypto_after, crypto_before);
    assert!(has_session);
    assert!(summary.is_some_and(|summary| summary.needs_sign_in));
}

#[tokio::test]
async fn nothing_is_rebuilt_while_the_crypto_store_is_damaged_too() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("both-damaged");
    let (_, second, _) = two_accounts_that_ran(&app).await;
    damage(&second, SdkStore::Crypto);
    damage(&second, SdkStore::State);
    let state_before = contents(&database(&second, SdkStore::State));

    let switched = switch_account_in(&app, "second".to_owned()).await;

    let state_after = contents(&database(&second, SdkStore::State));
    stop_everything(&app).await;
    assert_needs_sign_in(switched);
    assert_eq!(state_after, state_before);
}

#[tokio::test]
async fn an_unreadable_session_keeps_the_account_under_the_identity_on_its_card() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("session-unreadable");
    let (_, second, _) = two_accounts_that_ran(&app).await;
    card_identity::record_identities(&app);
    let written = std::fs::write(second.session_file(), "{ not a session");
    assert!(written.is_ok(), "{written:?}");

    let switched = switch_account_in(&app, "second".to_owned()).await;

    let crypto_kept = database(&second, SdkStore::Crypto).exists();
    let summary = account_summary(&second, second.card(), None);
    let found = accounts_of_user(&app, "@second:localhost");
    stop_everything(&app).await;
    assert_needs_sign_in(switched);
    assert!(crypto_kept);
    assert_eq!(found.len(), 1);
    let Some(summary) = summary else {
        panic!("the account left the switcher");
    };
    assert!(summary.needs_sign_in);
    assert_eq!(summary.user_id, "@second:localhost");
    assert_eq!(summary.homeserver_url, UNREACHABLE_HOMESERVER);
}

#[tokio::test]
async fn a_launch_goes_on_with_another_account_when_the_active_one_lost_its_session() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("launch-damaged");
    let (first, second, _) = two_accounts_that_ran(&app).await;
    {
        let _switch = SESSION_SWITCH.lock().await;
        super::stop_running_sync(&registry::current()).await;
        super::clear_per_account_state(None, None).await;
    }
    damage(&second, SdkStore::Crypto);
    let marked = layout::set_active_account(&app, &second);
    assert!(marked.is_ok(), "{marked:?}");

    {
        let _switch = SESSION_SWITCH.lock().await;
        start_main_account_in(app.to_path_buf()).await;
    }

    let running = running_account();
    let needs_sign_in = second.card().needs_sign_in;
    stop_everything(&app).await;
    assert_eq!(running, Some(first));
    assert!(needs_sign_in);
}

#[tokio::test]
async fn a_launch_of_only_lost_accounts_ends_on_the_login_page_with_them_kept() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("launch-lost");
    let only = signed_in(&app, "only");
    run(&only).await;
    {
        let _switch = SESSION_SWITCH.lock().await;
        super::stop_running_sync(&registry::current()).await;
        super::clear_per_account_state(None, None).await;
    }
    damage(&only, SdkStore::Crypto);
    let reported_before = posted_events_for_tests("session_restored").len();

    {
        let _switch = SESSION_SWITCH.lock().await;
        start_main_account_in(app.to_path_buf()).await;
    }

    let reported = posted_events_for_tests("session_restored");
    let kept = only.has_session() && database(&only, SdkStore::Crypto).exists();
    stop_everything(&app).await;
    assert_eq!(reported[reported_before..], [serde_json::json!(false)]);
    assert!(kept);
}

#[tokio::test]
async fn a_restore_that_succeeds_after_all_clears_the_mark() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("mark-cleared");
    let (_, second, _) = two_accounts_that_ran(&app).await;
    let marked = second.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");

    let switched = switch_account_in(&app, "second".to_owned()).await;

    let still_marked = second.card().needs_sign_in;
    stop_everything(&app).await;
    assert!(switched.is_ok(), "{switched:?}");
    assert!(!still_marked);
}

/// A client of `user`, on a new device, as a login leaves it in `account`.
async fn logged_in_client(account: &AccountDir, user: &str) -> std::sync::Arc<matrix_sdk::Client> {
    let client = pending_client(account).await;
    let user_id = match OwnedUserId::try_from(user) {
        Ok(user_id) => user_id,
        Err(error) => panic!("{user} is no user ID: {error}"),
    };
    let session = MatrixSession {
        meta: SessionMeta {
            user_id,
            device_id: owned_device_id!("NEWDEVICE"),
        },
        tokens: SessionTokens {
            access_token: "new-token".to_owned(),
            refresh_token: None,
        },
    };
    let persisting = install_session_persistence_at(
        &client,
        account.path().to_path_buf(),
        MAIN_PROCESS_LOCK_HOLDER,
    )
    .await;
    assert!(persisting.is_ok(), "{persisting:?}");
    let restored = client.restore_session(session).await;
    assert!(restored.is_ok(), "{restored:?}");
    client
}

/// The clock of the earlier login is ahead of this one's, which a login in the
/// same second only ties with: neither may put the new account first.
#[tokio::test]
async fn a_new_account_comes_after_the_others_whatever_the_clock_says() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("added-last");
    let earlier = signed_in(&app, "z-earlier");
    let card = AccountCard {
        added_at: layout::now_in_seconds() + 3600,
        ..AccountCard::default()
    };
    let written = earlier.write_card(&card);
    assert!(written.is_ok(), "{written:?}");

    let new = AccountDir::at(layout::accounts_dir(&app).join("a-new"));
    let client = logged_in_client(&new, "@new:localhost").await;
    let started = {
        let _switch = SESSION_SWITCH.lock().await;
        start_new_account(client, new.clone(), None).await
    };

    let order: Vec<AccountDir> = layout::signed_in_account_dirs(&app)
        .into_iter()
        .map(|(dir, _)| dir)
        .collect();
    stop_everything(&app).await;
    assert!(started.is_ok(), "{started:?}");
    assert_eq!(order, [earlier, new]);
}

#[tokio::test]
async fn a_new_login_replaces_the_account_waiting_for_it_and_keeps_its_stores() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("sign-in-again");
    let (_, second, _) = two_accounts_that_ran(&app).await;
    damage(&second, SdkStore::Crypto);
    let crypto_before = contents(&database(&second, SdkStore::Crypto));
    let card = AccountCard {
        added_at: 7,
        needs_sign_in: true,
        ..AccountCard::default()
    };
    let written = second.write_card(&card);
    assert!(written.is_ok(), "{written:?}");

    let new = AccountDir::at(layout::accounts_dir(&app).join("new"));
    let client = logged_in_client(&new, "@second:localhost").await;
    let started = {
        let _switch = SESSION_SWITCH.lock().await;
        start_new_account(client, new.clone(), None).await
    };

    let running = running_account();
    let old_left = second.path().exists();
    let kept = std::fs::read(
        new.path()
            .join("replaced-stores")
            .join("second")
            .join(SdkStore::Crypto.database_name()),
    )
    .ok();
    let new_card = new.card();
    stop_everything(&app).await;
    assert!(started.is_ok(), "{started:?}");
    assert_eq!(running, Some(new));
    assert!(!old_left);
    assert_eq!(kept, Some(crypto_before));
    assert_eq!(new_card.added_at, 7, "it keeps its place in the switcher");
    assert_eq!(new_card.user_id.as_deref(), Some("@second:localhost"));
    assert!(!new_card.needs_sign_in);
}

/// Ends the running account the way quitting does, leaving every file as it
/// is for the next launch.
async fn quit() {
    let _switch = SESSION_SWITCH.lock().await;
    super::stop_running_sync(&registry::current()).await;
    super::clear_per_account_state(None, None).await;
}

async fn launch(app: &Path) {
    let _switch = SESSION_SWITCH.lock().await;
    start_main_account_in(app.to_path_buf()).await;
}

async fn start_login_of(app: &Path, id: &str, user: &str) -> (AccountDir, HubResult<()>) {
    let new = AccountDir::at(layout::accounts_dir(app).join(id));
    let client = logged_in_client(&new, user).await;
    let _switch = SESSION_SWITCH.lock().await;
    let started = start_new_account(client, new.clone(), None).await;
    (new, started)
}

#[tokio::test]
async fn a_session_file_gone_missing_keeps_the_account_for_a_new_login() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("session-missing");
    let (first, second, _) = two_accounts_that_ran(&app).await;
    card_identity::record_identities(&app);
    quit().await;
    let crypto_before = contents(&database(&second, SdkStore::Crypto));
    let removed = std::fs::remove_file(second.session_file());
    assert!(removed.is_ok(), "{removed:?}");

    launch(&app).await;

    let running = running_account();
    let crypto_after = contents(&database(&second, SdkStore::Crypto));
    let summary = account_summary(&second, second.card(), None);
    let listed = layout::signed_in_account_dirs(&app)
        .iter()
        .any(|(dir, _)| *dir == second);
    let switched = switch_account_in(&app, "second".to_owned()).await;
    stop_everything(&app).await;
    assert_eq!(running, Some(first));
    assert_eq!(crypto_after, crypto_before);
    assert!(listed);
    assert!(summary.is_some_and(|summary| summary.needs_sign_in));
    assert_needs_sign_in(switched);
}

#[tokio::test]
async fn an_account_that_lost_its_session_file_can_be_signed_in_again() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("session-missing-login");
    let (_, second, _) = two_accounts_that_ran(&app).await;
    card_identity::record_identities(&app);
    let crypto_before = contents(&database(&second, SdkStore::Crypto));
    let removed = std::fs::remove_file(second.session_file());
    assert!(removed.is_ok(), "{removed:?}");

    let (new, started) = start_login_of(&app, "new", "@second:localhost").await;

    let kept = contents(
        &new.path()
            .join("replaced-stores")
            .join("second")
            .join(SdkStore::Crypto.database_name()),
    );
    let old_left = second.path().exists();
    stop_everything(&app).await;
    assert!(started.is_ok(), "{started:?}");
    assert_eq!(kept, crypto_before);
    assert!(!old_left);
}

#[tokio::test]
async fn a_removal_interrupted_after_its_marker_is_finished_by_the_next_launch() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("removal-interrupted");
    let (_, second, _) = two_accounts_that_ran(&app).await;
    card_identity::record_identities(&app);
    quit().await;
    let marked = second.mark_for_discard();
    assert!(marked.is_ok(), "{marked:?}");

    launch(&app).await;

    let left = second.path().exists();
    stop_everything(&app).await;
    assert!(!left);
}

#[tokio::test]
async fn a_login_that_never_finished_leaves_nothing_after_the_next_launch() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("login-interrupted");
    let first = signed_in(&app, "first");
    let unfinished = layout::new_login_dir(&app);
    let created = std::fs::create_dir_all(unfinished.store());
    assert!(created.is_ok(), "{created:?}");

    launch(&app).await;

    let running = running_account();
    let left = unfinished.path().exists();
    stop_everything(&app).await;
    assert_eq!(running, Some(first));
    assert!(!left);
}

#[tokio::test]
async fn a_finished_login_survives_the_next_launch() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("login-finished");
    let new = AccountDir::at(layout::accounts_dir(&app).join("new"));
    let marked = new.mark_for_discard();
    assert!(marked.is_ok(), "{marked:?}");
    let client = logged_in_client(&new, "@new:localhost").await;
    let started = {
        let _switch = SESSION_SWITCH.lock().await;
        start_new_account(client, new.clone(), None).await
    };
    assert!(started.is_ok(), "{started:?}");
    quit().await;

    launch(&app).await;

    let running = running_account();
    stop_everything(&app).await;
    assert_eq!(running, Some(new));
}

#[tokio::test]
async fn a_failed_archive_keeps_the_replaced_account_with_its_session_and_store() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("archive-fails");
    let (_, second, _) = two_accounts_that_ran(&app).await;
    card_identity::record_identities(&app);
    let marked = second.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");
    let crypto_before = contents(&database(&second, SdkStore::Crypto));
    let blocked = std::fs::write(second.path().join("replaced-stores"), "not a directory");
    assert!(blocked.is_ok(), "{blocked:?}");

    let (_, started) = start_login_of(&app, "new", "@second:localhost").await;

    let session_kept = second.has_session();
    let crypto_after = contents(&database(&second, SdkStore::Crypto));
    let marked_for_discard = second.is_marked_for_discard();
    stop_everything(&app).await;
    assert!(started.is_ok(), "{started:?}");
    assert!(session_kept);
    assert_eq!(crypto_after, crypto_before);
    assert!(!marked_for_discard);
}

/// Not UTF-8, which reads as a file that can't be read if the read decides.
const GARBLED_SESSION: &[u8] = &[0xff, 0xfe, 0x00, 0x9c, 0x80, 0xc1];

async fn account_with_garbled_session(app: &Path) -> AccountDir {
    let (_, second, _) = two_accounts_that_ran(app).await;
    card_identity::record_identities(app);
    let written = std::fs::write(second.session_file(), GARBLED_SESSION);
    assert!(written.is_ok(), "{written:?}");
    second
}

#[tokio::test]
async fn a_garbled_session_needs_a_new_login_before_any_restore_tried() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("session-garbled");
    let second = account_with_garbled_session(&app).await;

    let summary = account_summary(&second, second.card(), None);
    let switched = switch_account_in(&app, "second".to_owned()).await;

    let marked = second.card().needs_sign_in;
    stop_everything(&app).await;
    assert!(summary.is_some_and(|summary| summary.needs_sign_in));
    assert_needs_sign_in(switched);
    assert!(marked);
}

#[tokio::test]
async fn a_garbled_session_can_be_removed() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("session-garbled-removed");
    let second = account_with_garbled_session(&app).await;

    let removed = remove_account_in(&app, "second".to_owned()).await;

    let left = second.path().exists();
    stop_everything(&app).await;
    assert!(removed.is_ok(), "{removed:?}");
    assert!(!left);
}

#[tokio::test]
async fn a_garbled_session_does_not_keep_its_user_from_signing_in_again() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("session-garbled-login");
    account_with_garbled_session(&app).await;

    let (new, started) = start_login_of(&app, "new", "@second:localhost").await;

    let running = running_account();
    stop_everything(&app).await;
    assert!(started.is_ok(), "{started:?}");
    assert_eq!(running, Some(new));
}

#[tokio::test]
async fn a_session_file_that_cannot_be_read_right_now_is_no_lost_session() {
    let app = scratch_dir("session-transient");
    let account = AccountDir::at(layout::accounts_dir(&app).join("blocked"));
    let created = std::fs::create_dir_all(account.session_file());
    assert!(created.is_ok(), "{created:?}");

    let restored = client_restored_at(account.path()).await;

    match restored {
        Err(failed) => assert_eq!(failed.failure, RestoreFailure::Transient),
        Ok(_) => panic!("a directory restored as a session"),
    }
}

#[tokio::test]
async fn signing_in_again_as_another_user_is_refused_and_leaves_the_waiting_account() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("sign-in-again-other-user");
    let (first, second, _) = two_accounts_that_ran(&app).await;
    let marked = second.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");

    let wrong = AccountDir::at(layout::accounts_dir(&app).join("wrong"));
    let client = logged_in_client(&wrong, "@third:localhost").await;
    let started = {
        let _switch = SESSION_SWITCH.lock().await;
        start_new_account(client, wrong.clone(), Some("@second:localhost".to_owned())).await
    };

    let running = running_account();
    let wrong_left = wrong.path().exists();
    let waiting = second.has_session() && second.card().needs_sign_in;
    stop_everything(&app).await;
    match started {
        Err(error) => assert_eq!(error.code, ErrorCode::WrongAccount, "{error:?}"),
        Ok(()) => panic!("another user took the place of the waiting account"),
    }
    assert_eq!(running, Some(first));
    assert!(!wrong_left);
    assert!(waiting);
}

#[tokio::test]
async fn signing_in_again_as_the_expected_user_replaces_the_waiting_account() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("sign-in-again-same-user");
    let (_, second, _) = two_accounts_that_ran(&app).await;
    card_identity::record_identities(&app);
    let marked = second.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");

    let new = AccountDir::at(layout::accounts_dir(&app).join("new"));
    let client = logged_in_client(&new, "@second:localhost").await;
    let started = {
        let _switch = SESSION_SWITCH.lock().await;
        start_new_account(client, new.clone(), Some("@second:localhost".to_owned())).await
    };

    let running = running_account();
    stop_everything(&app).await;
    assert!(started.is_ok(), "{started:?}");
    assert_eq!(running, Some(new));
}

#[tokio::test]
async fn signing_out_the_replacement_removes_the_stores_it_kept() {
    let app = scratch_dir("kept-stores-removed");
    let replaced = AccountDir::at(layout::accounts_dir(&app).join("replaced"));
    let new = signed_in(&app, "new");
    let created = std::fs::create_dir_all(replaced.store());
    assert!(created.is_ok(), "{created:?}");
    let taken = new.take_stores_of(&replaced);
    assert!(taken.is_ok(), "{taken:?}");

    super::remove_stored_session_at(new.path().to_path_buf()).await;

    assert!(!new.path().exists());
}

#[tokio::test]
async fn removing_an_account_takes_its_chat_backgrounds_along() {
    let app = scratch_dir("chat-backgrounds");
    let account = signed_in(&app, "account");
    let other = signed_in(&app, "other");
    for dir in [&account, &other] {
        let created = std::fs::create_dir_all(dir.chat_backgrounds());
        assert!(created.is_ok(), "{created:?}");
        let written = std::fs::write(dir.chat_backgrounds().join("image"), b"image");
        assert!(written.is_ok(), "{written:?}");
    }

    super::remove_stored_session_at(account.path().to_path_buf()).await;

    assert!(!account.path().exists());
    assert!(other.chat_backgrounds().join("image").exists());
}

#[cfg(unix)]
#[tokio::test]
async fn chat_backgrounds_leave_their_path_even_when_their_files_cannot_go_yet() {
    use std::os::unix::fs::PermissionsExt;

    let app = scratch_dir("chat-backgrounds-stuck");
    let account = signed_in(&app, "account");
    let stuck = account.chat_backgrounds().join("stuck");
    let created = std::fs::create_dir_all(&stuck);
    assert!(created.is_ok(), "{created:?}");
    let written = std::fs::write(stuck.join("image"), b"image");
    assert!(written.is_ok(), "{written:?}");
    let locked = std::fs::set_permissions(&stuck, std::fs::Permissions::from_mode(0o555));
    assert!(locked.is_ok(), "{locked:?}");

    super::remove_chat_backgrounds(&account);

    let moved = account.doomed_chat_backgrounds().join("stuck");
    let unlocked = std::fs::set_permissions(
        if moved.exists() { &moved } else { &stuck },
        std::fs::Permissions::from_mode(0o755),
    );
    assert!(unlocked.is_ok(), "{unlocked:?}");
    assert!(!account.chat_backgrounds().exists());

    super::remove_chat_backgrounds(&account);
    assert!(!account.doomed_chat_backgrounds().exists());
}

#[tokio::test]
async fn removing_an_account_takes_the_users_word_for_it_only_while_it_needs_a_login() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("remove");
    let (first, second, _) = two_accounts_that_ran(&app).await;
    let refused = remove_account_in(&app, "second".to_owned()).await;
    let second_kept = second.path().exists();
    let marked = second.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");

    let removed = remove_account_in(&app, "second".to_owned()).await;

    let second_left = second.path().exists();
    let running = running_account();
    stop_everything(&app).await;
    assert!(refused.is_err());
    assert!(second_kept);
    assert!(removed.is_ok(), "{removed:?}");
    assert!(!second_left);
    assert_eq!(running, Some(first));
}

#[tokio::test]
async fn cards_from_before_they_held_the_identity_get_it_from_the_session() {
    let app = scratch_dir("card-identity");
    let account = signed_in(&app, "account");
    let card = AccountCard {
        added_at: 3,
        ..AccountCard::default()
    };
    let written = account.write_card(&card);
    assert!(written.is_ok(), "{written:?}");

    card_identity::record_identities(&app);

    let recorded = account.card();
    assert_eq!(recorded.added_at, 3);
    assert_eq!(recorded.user_id.as_deref(), Some("@account:localhost"));
    assert_eq!(
        recorded.homeserver_url.as_deref(),
        Some(UNREACHABLE_HOMESERVER)
    );
}

#[tokio::test]
async fn the_database_names_are_those_the_sdk_creates() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("database-names");
    let account = signed_in(&app, "account");

    let restored = client_restored_at(account.path()).await;

    let missing: Vec<SdkStore> = SdkStore::ALL
        .into_iter()
        .filter(|store| !database(&account, *store).is_file())
        .collect();
    assert!(restored.is_ok());
    assert_eq!(missing, []);
}
