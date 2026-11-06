//! Several accounts in one app data directory: which account a session ends,
//! what happens when the next one cannot start, what Dart hears of a session
//! that ended, OAuth logins replacing each other, and the layout an account
//! stored before several accounts were possible.

use super::browser_login::{
    complete_browser_login, discard_pending_browser_login, fail_browser_login,
};
use super::{
    MAIN_SESSION_TESTS, SESSION_SWITCH, StoredAuthSession, StoredSession, clear_per_account_state,
    install_client, logout, main_app_client_builder, read_stored_session_at,
    restore_stored_session_at, start_main_account_in, stop_running_sync, switch_account_in,
    write_stored_session_at,
};
use crate::client::session::{
    layout::{self, AccountDir},
    registry::{self, BrowserLoginFlow, PendingBrowserLogin},
};
use crate::client::testing::scratch_dir;
use crate::ffi::events::{self, posted_events_for_tests};
use matrix_sdk::{
    SessionMeta, SessionTokens,
    authentication::{matrix::MatrixSession, oauth::CsrfToken},
    ruma::{OwnedUserId, owned_device_id},
};
use std::{
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

/// Nothing listens on port 1: accounts start from their stores and stay
/// offline.
pub(super) const UNREACHABLE_HOMESERVER: &str = "http://127.0.0.1:1/";

/// An account of `app` named after its directory.
pub(super) fn signed_in(app: &Path, name: &str) -> AccountDir {
    let account = AccountDir::at(layout::accounts_dir(app).join(name));
    let user_id = match OwnedUserId::try_from(format!("@{name}:localhost")) {
        Ok(user_id) => user_id,
        Err(error) => panic!("{name} makes no user ID: {error}"),
    };
    let stored = StoredSession {
        homeserver_url: UNREACHABLE_HOMESERVER.to_owned(),
        session: StoredAuthSession::Matrix(MatrixSession {
            meta: SessionMeta {
                user_id,
                device_id: owned_device_id!("DEVICE"),
            },
            tokens: SessionTokens {
                access_token: format!("token-of-{name}"),
                refresh_token: None,
            },
        }),
        replaced_tokens: None,
    };
    let written = write_stored_session_at(account.path(), &stored);
    assert!(written.is_ok(), "{written:?}");
    account
}

/// Keeps the account's store from opening, as a corrupt one would, without
/// proving that the session is gone.
fn break_store(account: &AccountDir) {
    let written = std::fs::write(account.store(), "not a directory");
    assert!(written.is_ok(), "{written:?}");
}

/// Keeps the marker of the active account from being written.
fn block_active_account_marker(app: &Path) {
    let created = std::fs::create_dir_all(app.join("active_account").join("in-the-way"));
    assert!(created.is_ok(), "{created:?}");
}

pub(super) fn active_account_marker(app: &Path) -> Option<String> {
    std::fs::read_to_string(app.join("active_account")).ok()
}

pub(super) async fn run(account: &AccountDir) {
    let _switch = SESSION_SWITCH.lock().await;
    let restored = restore_stored_session_at(account.path().to_path_buf()).await;
    assert!(restored.is_ok(), "{restored:?}");
}

pub(super) fn running_account() -> Option<AccountDir> {
    registry::current().account_dir().cloned()
}

fn running_user() -> Option<String> {
    let session = registry::current();
    Some(session.client()?.user_id()?.to_string())
}

pub(super) async fn stop_everything(app: &Path) {
    let _switch = SESSION_SWITCH.lock().await;
    stop_running_sync(&registry::current()).await;
    clear_per_account_state(None, None).await;
    let _ = std::fs::remove_dir_all(app);
}

#[tokio::test]
async fn a_switch_that_cannot_record_the_account_leaves_the_running_one_alone() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("marker-fails");
    let first = signed_in(&app, "first");
    signed_in(&app, "second");
    run(&first).await;
    let session = registry::current().id();
    block_active_account_marker(&app);

    let switched = switch_account_in(&app, "second".to_owned()).await;

    let still_running = (registry::current().id(), running_account());
    stop_everything(&app).await;
    assert!(switched.is_err());
    assert_eq!(still_running, (session, Some(first)));
}

#[tokio::test]
async fn logging_out_ends_the_account_that_runs_whatever_the_marker_says() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("stale-marker");
    let first = signed_in(&app, "first");
    let second = signed_in(&app, "second");
    let marked = layout::set_active_account(&app, &first);
    assert!(marked.is_ok(), "{marked:?}");
    run(&second).await;

    logout().await;

    let first_kept = read_stored_session_at(first.path()).is_some();
    let second_left = second.path().exists();
    let running = running_account();
    stop_everything(&app).await;
    assert!(first_kept);
    assert!(!second_left);
    assert_eq!(running, Some(first));
}

#[tokio::test]
async fn a_switch_to_an_account_that_cannot_start_goes_back_to_the_one_it_left() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("switch-fails");
    let first = signed_in(&app, "first");
    let second = signed_in(&app, "second");
    break_store(&second);
    run(&first).await;

    let switched = switch_account_in(&app, "second".to_owned()).await;

    let running = running_account();
    let marker = active_account_marker(&app);
    let second_kept = second.has_session();
    let second_marked = second.card().needs_sign_in;
    stop_everything(&app).await;
    assert!(switched.is_err());
    assert_eq!(running, Some(first));
    assert_eq!(marker.as_deref(), Some("first"));
    assert!(second_kept);
    assert!(!second_marked, "a store that may recover asks for no login");
}

#[tokio::test]
async fn a_sign_out_goes_on_with_any_account_that_can_start() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("next-fails");
    let leaving = signed_in(&app, "a-leaving");
    let broken = signed_in(&app, "b-broken");
    signed_in(&app, "c-working");
    break_store(&broken);
    run(&leaving).await;

    logout().await;

    let user = running_user();
    let marker = active_account_marker(&app);
    stop_everything(&app).await;
    assert_eq!(user.as_deref(), Some("@c-working:localhost"));
    assert_eq!(marker.as_deref(), Some("c-working"));
}

#[tokio::test]
async fn a_sign_out_with_no_account_that_can_start_keeps_them_for_the_login_page() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("nothing-starts");
    let leaving = signed_in(&app, "a-leaving");
    let broken = signed_in(&app, "b-broken");
    break_store(&broken);
    run(&leaving).await;
    let reported_before = posted_events_for_tests("session_restored").len();

    logout().await;

    let reported = posted_events_for_tests("session_restored");
    let kept = broken.has_session();
    let running = running_account();
    let fixed = std::fs::remove_file(broken.store());
    let recovered = switch_account_in(&app, "b-broken".to_owned()).await;
    let recovered_user = running_user();
    stop_everything(&app).await;

    assert_eq!(reported[reported_before..], [serde_json::json!(false)]);
    assert!(kept);
    assert_eq!(running, None);
    assert!(fixed.is_ok(), "{fixed:?}");
    assert!(recovered.is_ok(), "{recovered:?}");
    assert_eq!(recovered_user.as_deref(), Some("@b-broken:localhost"));
}

#[tokio::test]
async fn nothing_of_the_account_that_ran_follows_the_announcement_of_its_end() {
    struct SetOnDrop(Arc<AtomicBool>);
    impl Drop for SetOnDrop {
        fn drop(&mut self) {
            self.0.store(true, Ordering::SeqCst);
        }
    }

    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("late-events");
    let first = signed_in(&app, "first");
    let second = signed_in(&app, "second");
    run(&first).await;
    let ended = registry::current();
    let stopped = Arc::new(AtomicBool::new(false));
    let guard = SetOnDrop(stopped.clone());
    let mut producer = None;
    registry::run_in(ended.clone(), async {
        producer = Some(registry::spawn(async move {
            let _guard = guard;
            std::future::pending::<()>().await;
        }));
    })
    .await;
    tokio::task::yield_now().await;

    let switched = switch_account_in(&app, second.id().unwrap_or_default().to_owned()).await;
    let posted_before = posted_events_for_tests("ignored_users").len();
    events::ignored_users(&ended, &["@late:localhost".to_owned()]);
    let posted_after = posted_events_for_tests("ignored_users").len();
    let producer_stopped =
        stopped.load(Ordering::SeqCst) && producer.is_some_and(|task| task.is_finished());
    stop_everything(&app).await;

    assert!(switched.is_ok(), "{switched:?}");
    assert!(producer_stopped);
    assert_eq!(posted_after, posted_before);
}

#[tokio::test]
async fn adding_an_account_announces_the_end_of_the_running_one_once_it_is_over() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("replaced-by-login");
    let first = signed_in(&app, "first");
    let second = signed_in(&app, "second");
    run(&first).await;
    let ended = registry::current();
    let client = pending_client(&second).await;
    let announced_before = posted_events_for_tests("account_switching").len();

    let _switch = SESSION_SWITCH.lock().await;
    let (_, tasks) = install_client(&client, second.clone()).await;
    drop(_switch);

    let announced = posted_events_for_tests("account_switching").len() - announced_before;
    let running = running_account();
    tasks.end().await;
    let mut late_spawn = None;
    registry::run_in(ended, async {
        late_spawn = Some(registry::spawn(async {}));
    })
    .await;
    let late_spawn = match late_spawn {
        Some(task) => task.await,
        None => Ok(()),
    };
    stop_everything(&app).await;
    assert_eq!(announced, 1);
    assert_eq!(running, Some(second));
    assert!(late_spawn.is_err_and(|error| error.is_cancelled()));
}

pub(super) async fn pending_client(account: &AccountDir) -> Arc<matrix_sdk::Client> {
    match main_app_client_builder(&account.store())
        .homeserver_url(UNREACHABLE_HOMESERVER)
        .build()
        .await
    {
        Ok(client) => Arc::new(client),
        Err(error) => panic!("building the client failed: {error:?}"),
    }
}

/// An OAuth login waiting for the browser, with its directory.
async fn pending_login(app: &Path, name: &str) -> (u64, AccountDir, CancellationToken) {
    let account = AccountDir::at(layout::accounts_dir(app).join(name));
    let created = std::fs::create_dir_all(account.store());
    assert!(created.is_ok(), "{created:?}");
    let id = registry::next_browser_login_id();
    let cancel = CancellationToken::new();
    registry::set_pending_browser_login(PendingBrowserLogin {
        id,
        flow: BrowserLoginFlow::OAuth,
        client: pending_client(&account).await,
        dir: account.path().to_path_buf(),
        expected_user_id: None,
        state: CsrfToken::new(format!("state-of-{name}")),
        cancel: cancel.clone(),
    });
    (id, account, cancel)
}

async fn discard_pending_login() {
    let _switch = SESSION_SWITCH.lock().await;
    discard_pending_browser_login().await;
}

fn redirect() -> url::Url {
    match url::Url::parse("http://127.0.0.1:1/callback?code=code&state=state") {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test]
async fn discarding_a_pending_login_stops_its_redirect_listener() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("oauth-discard");
    let (_, account, listener) = pending_login(&app, "login").await;

    discard_pending_login().await;

    let dir_left = account.path().exists();
    assert!(listener.is_cancelled());
    assert!(!dir_left);
}

#[tokio::test]
async fn a_redirect_of_a_replaced_login_leaves_the_login_that_replaced_it_alone() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("oauth-replaced");
    let (replaced, _, _) = pending_login(&app, "replaced").await;
    discard_pending_login().await;
    let (current, account, listener) = pending_login(&app, "current").await;

    complete_browser_login(replaced, redirect()).await;
    fail_browser_login(replaced, crate::error::HubError::invalid("redirect")).await;

    let still_pending = registry::pending_browser_login_id();
    let dir_kept = account.path().exists();
    let listening = !listener.is_cancelled();
    discard_pending_login().await;
    assert_eq!(still_pending, Some(current));
    assert!(dir_kept);
    assert!(listening);
}

/// The layout of a single account in `accounts/`: no marker of the active
/// account and nothing recorded for the switcher.
#[tokio::test]
async fn an_account_stored_before_several_accounts_starts_and_is_recorded_as_the_active_one() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("single-account-layout");
    let account = signed_in(&app, "0123456789abcdef");
    let store_file = account.store().join("kept");
    let created =
        std::fs::create_dir_all(account.store()).and_then(|()| std::fs::write(&store_file, "kept"));
    assert!(created.is_ok(), "{created:?}");

    for start in ["first", "second"] {
        {
            let _switch = SESSION_SWITCH.lock().await;
            start_main_account_in(app.to_path_buf()).await;
        }
        let running = running_account();
        let marker = active_account_marker(&app);
        {
            let _switch = SESSION_SWITCH.lock().await;
            stop_running_sync(&registry::current()).await;
            clear_per_account_state(None, None).await;
        }
        assert_eq!(running.as_ref(), Some(&account), "{start} start");
        assert_eq!(marker.as_deref(), account.id(), "{start} start");
    }

    let store_kept = store_file.exists();
    let accounts = layout::signed_in_account_dirs(&app);
    assert!(store_kept);
    assert_eq!(accounts.len(), 1);
}
