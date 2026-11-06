//! The app's one [`AccountManager`].

use super::events::DartEvents;
use meteor_dto::{AccountId, LoginResponse};
use meteor_matrix::accounts::{AccountManager, AppEvent, SyncPolicy, events::LoginCompleted};
use meteor_matrix::runtime::MatrixRuntime;
use meteor_net::{BrowserLoginHost, BrowserLogins, Installing, LoggedIn};
use std::sync::{
    Arc, LazyLock,
    atomic::{AtomicBool, Ordering},
};

/// `ForegroundOnly` everywhere until accounts can run in the background: Dart
/// tells their events apart, but nothing shows them yet.
static MANAGER: LazyLock<AccountManager> = LazyLock::new(|| {
    let runtime = MatrixRuntime::new(Arc::new(end_session));
    let runtime = match SYNC_ON_REQUEST.load(Ordering::Relaxed) {
        true => runtime.with_sync_on_request(),
        false => runtime,
    };
    AccountManager::new(
        Arc::new(DartEvents),
        Arc::new(runtime),
        SyncPolicy::ForegroundOnly,
    )
});

/// Only read when [`MANAGER`] comes up, so it is set before anything else.
static SYNC_ON_REQUEST: AtomicBool = AtomicBool::new(false);

static LOGIN_HOST: LazyLock<Arc<AppLogins>> = LazyLock::new(Arc::default);

static BROWSER_LOGINS: LazyLock<Arc<BrowserLogins>> =
    LazyLock::new(|| BrowserLogins::new(LOGIN_HOST.clone()));

/// Accounts of this process connect only when told to.
#[cfg(feature = "headless")]
pub(super) fn sync_on_request() {
    SYNC_ON_REQUEST.store(true, Ordering::Relaxed);
}

pub(super) fn manager() -> &'static AccountManager {
    &MANAGER
}

pub(super) fn browser_logins() -> &'static Arc<BrowserLogins> {
    &BROWSER_LOGINS
}

/// Not awaited by whoever found out, which is one of the tasks this ends.
fn end_session(account: AccountId) {
    tokio::spawn(async move { manager().session_over(&account).await });
}

/// What takes up the browser logins.
#[derive(Default)]
struct AppLogins;

impl BrowserLoginHost for AppLogins {
    fn finishing(&self, attempt: u64) {
        manager().emit_app(AppEvent::BrowserLoginFinishing(attempt));
    }

    fn accepts_logins(&self, started_in: u64) -> bool {
        manager().generation() == started_in
    }

    fn install(
        &self,
        login: LoggedIn,
        expected_user_id: Option<String>,
        started_in: u64,
    ) -> Installing<'_> {
        Box::pin(manager().take_up_browser_login(login, expected_user_id, started_in))
    }

    fn report(&self, attempt: u64, response: LoginResponse) {
        manager().emit_app(AppEvent::LoginCompleted(LoginCompleted::new(
            response,
            Some(attempt),
        )));
    }
}
