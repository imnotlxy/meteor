//! How accounts come and go through the server: taking up a login and ending
//! a session. The network stays outside of `moves`, except for telling the
//! server of a logout, which is bounded: a login that takes its time must not
//! keep the running account from switching or stopping.

use super::{
    Account, AccountManager, Issued,
    events::{AccountSwitching, AppEvent},
    layout::{self, AccountCard, AccountDir},
    manager::other_accounts,
    removal,
};
use crate::runtime::Session;
use matrix_sdk_crypto::types::SecretsBundle;
use meteor_dto::{AccountId, ErrorCode, HubError, HubResult};
use meteor_faults::crash_point;
use meteor_net::{AuthFlow, LoggedIn, Net, NetError, SendOptions, StoredAuthSession};
use ruma::api::client::{
    session::logout,
    uiaa::{AuthData, MatrixUserIdentifier, Password, UserIdentifier},
};
use std::{fs::File, path::Path, sync::Arc, time::Duration};

const REMOTE_LOGOUT_TIMEOUT: Duration = Duration::from_secs(10);

/// What a password login gets from its user.
pub struct PasswordLogin {
    pub homeserver_url: String,
    pub username: String,
    pub password: String,
    /// Only `meteor-headless` names a device.
    pub device_id: Option<String>,
    /// Who the login has to turn out to be, when it brings back an account.
    pub expected_user_id: Option<String>,
}

/// A directory made for a login, locked since before it held anything.
struct LockedDir {
    dir: AccountDir,
    lock: File,
}

/// The accounts of the user a login turned out to be, and how it fits them.
struct Identified {
    same_user: Vec<(AccountDir, AccountCard)>,
    added_at: u64,
}

impl AccountManager {
    /// Signs in to an account of its own directory and switches to it. The
    /// account running until then goes on if this fails, and stays signed in
    /// either way.
    pub async fn password_login(&self, issued: &Issued, login: PasswordLogin) -> HubResult<()> {
        self.ensure_foreground_unchanged(issued)?;
        self.configured_app_dir()?;
        let flow = AuthFlow::at(&login.homeserver_url)?;
        flow.ensure_sliding_sync_supported().await?;
        let logged_in = flow
            .password_login(&login.username, &login.password, login.device_id.as_deref())
            .await?;
        let auth = password_auth(&logged_in, login.password);
        let kept = logged_in.clone();
        let taken_up = self
            .take_up_login(
                logged_in,
                login.expected_user_id,
                Handed::auth(auth),
                issued.generation(),
            )
            .await;
        if taken_up.is_err()
            && let Err(error) = flow.sign_out(&kept).await
        {
            eprintln!("meteor: signing out a login that can't go on failed: {error}");
        }
        taken_up
    }

    /// [`Self::take_up_login`] for a login that came back from the browser,
    /// which `started_in` may have stopped waiting for by then. Whatever
    /// replaced that session reports for itself, so to a page still showing
    /// the attempt it only ended.
    pub async fn take_up_browser_login(
        &self,
        login: LoggedIn,
        expected_user_id: Option<String>,
        started_in: u64,
    ) -> HubResult<()> {
        let taken_up = self
            .take_up_login(login, expected_user_id, Handed::default(), started_in)
            .await;
        taken_up.map_err(replaced_while_finishing)
    }

    /// [`Self::take_up_login`] for a login another device let in with a QR
    /// code, with the secrets it handed over, if it got that far.
    pub(super) async fn take_up_qr_login(
        &self,
        login: LoggedIn,
        secrets: Option<Box<SecretsBundle>>,
        started_in: u64,
    ) -> HubResult<()> {
        let handed = Handed {
            auth: None,
            secrets,
        };
        let taken_up = self.take_up_login(login, None, handed, started_in).await;
        taken_up.map_err(replaced_while_finishing)
    }

    /// Stores `login` as an account of its own and brings that to the front,
    /// as long as what is in front is still `started_in`: a move that finished
    /// while this waited for its turn wins. A login for `expected_user_id`
    /// brings an account back, and is only taken up while that account is
    /// still here. A failure leaves nothing of the
    /// login on disk, so its session can end on the server without the two
    /// disagreeing.
    async fn take_up_login(
        &self,
        login: LoggedIn,
        expected_user_id: Option<String>,
        handed: Handed,
        started_in: u64,
    ) -> HubResult<()> {
        let _moves = self.moves.lock().await;
        self.ensure_generation(started_in)?;
        let app_dir = self.configured_app_dir()?;
        let user_id = login.session.meta().user_id.to_string();
        // Only the server knows which account a username or a browser login
        // ends up in, so this can't be told before the login.
        let signs_in_again = expected_user_id.is_some();
        if let Some(expected) = expected_user_id
            && expected != user_id
        {
            return Err(HubError::new(
                ErrorCode::WrongAccount,
                format!("This login is not {expected}"),
            ));
        }
        let identified = identify(app_dir.clone(), user_id.clone()).await?;
        // Checked here, behind `moves`, as a removal takes that too: the
        // user may have given up on the account while the server answered,
        // and storing the login now would bring it back as a new one.
        if signs_in_again && identified.same_user.is_empty() {
            return Err(HubError::new(
                ErrorCode::NotFound,
                "The account this login was for is gone",
            ));
        }
        if identified
            .same_user
            .iter()
            .any(|(dir, card)| !dir.waits_for_sign_in(card))
        {
            return Err(HubError::new(
                ErrorCode::AccountExists,
                "This account is already signed in",
            ));
        }
        let new = store_login(app_dir, login, user_id, identified.added_at).await?;

        let dir = new.dir.clone();
        let left = self.foreground().map(|left| left.dir().clone());
        // Before anything stops: failing here leaves the running account as
        // it is.
        if let Err(error) = self.remember_as_active(&dir).await {
            remove_failed_login(dir).await;
            return Err(error);
        }
        self.leave_foreground().await;
        if left.is_some() {
            self.emit_switching(false);
        }
        if let Err(error) = self.start_new_login(new, handed).await {
            remove_failed_login(dir.clone()).await;
            if left.is_some() {
                self.fall_back_from(&dir, left).await;
            }
            return Err(error);
        }
        for (replaced, _) in identified.same_user {
            self.call_off_background_start(&replaced).await;
            retire_replaced_account(replaced, dir.clone()).await;
        }
        if let Some(account) = self.open_account_at(&dir) {
            account.took_replaced_stores();
        }
        self.let_others_catch_up();
        Ok(())
    }

    async fn start_new_login(&self, new: LockedDir, handed: Handed) -> HubResult<()> {
        let (settings, sink) = (self.settings.clone(), self.sink.clone());
        let turns = self.backfill_turns.clone();
        let account = Account::open_new_login(new.dir, new.lock, settings, turns, sink)?;
        account.set_login_auth(handed.auth);
        account.set_login_secrets(handed.secrets);
        if let Err(error) = self.runtime.restore(&account).await {
            account.end().await;
            return Err(error);
        }
        self.install(&account, true);
        self.run(&account).await
    }

    /// The account `issued` runs on signs out, here and on the server. A
    /// logout that waited behind a switch finds that account gone, and must
    /// leave whatever replaced it as it is.
    pub async fn logout(&self, issued: &Issued) {
        let _moves = self.moves.lock().await;
        if self.ensure_foreground_unchanged(issued).is_err() {
            return;
        }
        let Ok(account) = issued.account() else {
            self.emit_app(AppEvent::LoggedOut(()));
            return;
        };
        let account = account.clone();
        let was_in_front = self.is_in_front(&account);
        if let Some(session) = account.session() {
            leave_the_server(&account, &session).await;
        }
        self.end(&account).await;
        self.forget_ended_account(account.dir(), was_in_front).await;
    }

    /// The server ended the session of `account_id` and no other tokens
    /// are left to try, so nothing remains to tell it. More than one part of
    /// a running account may report it, and the later reports find the
    /// account ended already.
    ///
    /// Nothing of the account is removed, also when it was in front: its
    /// stores may hold the only copy of its keys, and a session can end
    /// without the user wanting it to, such as when a server turns down a
    /// refresh token whose answer never arrived. The account then waits for a
    /// sign-in, which takes its stores over, or for the user to give up on it.
    pub async fn session_over(&self, account_id: &AccountId) {
        let _moves = self.moves.lock().await;
        let Some(account) = self.account(account_id) else {
            return;
        };
        let was_in_front = self.is_in_front(&account);
        self.end(&account).await;
        self.wait_for_sign_in(account.dir()).await;
        if was_in_front {
            self.continue_without(account.dir()).await;
        }
    }

    /// `account` was deactivated on the server, so nothing of it is of use
    /// any more. Its session ended with that, and whatever heard of it first
    /// may have ended the account already: it goes all the same.
    pub async fn account_deactivated(&self, account: &Arc<Account>) {
        let _moves = self.moves.lock().await;
        let running = self.account(account.id());
        let was_in_front = running
            .as_ref()
            .is_some_and(|running| self.is_in_front(running));
        if let Some(running) = running {
            self.end(&running).await;
        }
        self.call_off_background_start(account.dir()).await;
        self.forget_ended_account(account.dir(), was_in_front).await;
    }

    /// The account in front can't go on: another one that can takes its
    /// place, and without one the app shows the login, which lists the
    /// accounts waiting for a sign-in.
    async fn continue_without(&self, dir: &AccountDir) {
        let others = other_accounts(dir);
        if others.is_empty() {
            self.emit_app(AppEvent::LoggedOut(()));
            return;
        }
        self.emit_app(AppEvent::AccountSwitching(AccountSwitching {
            signed_out: true,
        }));
        if !self.continue_with_any_of(others).await {
            self.emit_app(AppEvent::SessionRestored(false));
        }
    }

    /// Nothing of the account is removed: the switcher offers to sign in
    /// again, or to give up on what it holds.
    async fn wait_for_sign_in(&self, dir: &AccountDir) {
        let marking = dir.clone();
        let marked = tokio::task::spawn_blocking(move || marking.set_session_ended()).await;
        if !matches!(marked, Ok(Ok(()))) {
            eprintln!("meteor: marking the account as signed out failed");
        }
        self.emit_app(AppEvent::AccountsChanged(()));
    }

    async fn forget_ended_account(&self, dir: &AccountDir, was_in_front: bool) {
        let removing = dir.clone();
        let removed =
            tokio::task::spawn_blocking(move || removal::remove_account_if(&removing, |_| true))
                .await;
        match removed {
            Ok(Ok(_)) => {}
            Ok(Err(error)) => eprintln!("meteor: removing a signed-out account failed: {error:?}"),
            Err(error) => eprintln!("meteor: removing a signed-out account failed: {error}"),
        }
        if !was_in_front {
            self.emit_app(AppEvent::AccountsChanged(()));
            return;
        }
        self.continue_without(dir).await;
    }

    pub(super) fn configured_app_dir(&self) -> HubResult<std::path::PathBuf> {
        self.app_dir()
            .map(Path::to_path_buf)
            .ok_or_else(|| HubError::new(ErrorCode::Unknown, "No data directory yet"))
    }
}

/// Encryption is set up right after the login, and setting up cross-signing
/// is the one thing that may ask for the password again.
/// What a login brings for setting up its encryption.
#[derive(Default)]
struct Handed {
    auth: Option<AuthData>,
    secrets: Option<Box<SecretsBundle>>,
}

impl Handed {
    fn auth(auth: Option<AuthData>) -> Self {
        Self {
            auth,
            secrets: None,
        }
    }
}

/// Whatever replaced the session a login started in reports for itself, so
/// to a page still showing the attempt it only ended.
fn replaced_while_finishing(error: HubError) -> HubError {
    match error.code {
        ErrorCode::SessionEnded => HubError::new(
            ErrorCode::LoginCancelled,
            "The login was replaced while it finished",
        ),
        _ => error,
    }
}

fn password_auth(login: &LoggedIn, password: String) -> Option<AuthData> {
    let user_id = login.session.meta().user_id.to_string();
    let identifier = UserIdentifier::Matrix(MatrixUserIdentifier::new(user_id));
    Some(AuthData::Password(Password::new(identifier, password)))
}

async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> HubResult<T> + Send + 'static,
) -> HubResult<T> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?
}

fn not_persisted(error: impl std::fmt::Display) -> HubError {
    HubError::new(
        ErrorCode::Unknown,
        format!("Failed to store the session: {error}"),
    )
}

async fn identify(app_dir: std::path::PathBuf, user_id: String) -> HubResult<Identified> {
    blocking(move || {
        let same_user = accounts_of_user(&app_dir, &user_id);
        let added_at = same_user.first().map_or_else(
            || layout::added_at_for_new_account(&app_dir, layout::now_in_seconds()),
            |(_, card)| card.added_at,
        );
        Ok(Identified {
            same_user,
            added_at,
        })
    })
    .await
}

/// Every signed-in account of `user_id`, also one whose session file can only
/// be told from its card.
fn accounts_of_user(app_dir: &Path, user_id: &str) -> Vec<(AccountDir, AccountCard)> {
    layout::signed_in_account_dirs(app_dir)
        .into_iter()
        .filter(|(dir, card)| match dir.session_store().read() {
            Some(stored) => stored.session.meta().user_id.as_str() == user_id,
            None => card.user_id.as_deref() == Some(user_id),
        })
        .collect()
}

/// The marker a new directory starts with stays until everything is written,
/// so that a crash in between leaves something the next start cleans up.
async fn store_login(
    app_dir: std::path::PathBuf,
    login: LoggedIn,
    user_id: String,
    added_at: u64,
) -> HubResult<LockedDir> {
    blocking(move || {
        let dir = layout::new_login_dir(&app_dir);
        let lock = lock_new_dir(&app_dir, &dir)?;
        let stored = write_login(&dir, login, user_id, added_at);
        if let Err(error) = stored {
            // Nothing of it counts yet, and the next start removes what is
            // left should this fail too: the marker is still there.
            drop(lock);
            if let Err(removal) = removal::remove_account_if(&dir, |_| true) {
                eprintln!("meteor: removing a failed login failed: {removal:?}");
            }
            return Err(not_persisted(error));
        }
        Ok(LockedDir { dir, lock })
    })
    .await
}

fn lock_new_dir(app_dir: &Path, dir: &AccountDir) -> HubResult<File> {
    let _layout = layout::hold_layout(app_dir).map_err(not_persisted)?;
    Ok(dir.lock()?)
}

fn write_login(
    dir: &AccountDir,
    login: LoggedIn,
    user_id: String,
    added_at: u64,
) -> std::io::Result<()> {
    let homeserver_url = login.homeserver_url.clone();
    dir.session_store().save(&homeserver_url, login.session)?;
    crash_point!("accounts.login.session.after");
    dir.update_card(move |card| {
        card.added_at = added_at;
        card.user_id = Some(user_id);
        card.homeserver_url = Some(homeserver_url);
        Ok(())
    })?;
    crash_point!("accounts.login.card.after");
    dir.unmark_for_discard()
}

/// Marks it first: should the removal fail, the next start finishes it, and
/// no restore ever finds a session the server has ended.
async fn remove_failed_login(dir: AccountDir) {
    let removed = tokio::task::spawn_blocking(move || {
        if let Err(error) = dir.mark_for_discard() {
            eprintln!("meteor: marking a failed login failed: {error}");
        }
        removal::remove_account_if(&dir, |_| true)
    })
    .await;
    match removed {
        Ok(Ok(_)) => {}
        Ok(Err(error)) => eprintln!("meteor: removing a failed login failed: {error:?}"),
        Err(error) => eprintln!("meteor: removing a failed login failed: {error}"),
    }
}

/// Ends `replaced`, whose user just signed in again as `successor`. Only its
/// session goes: its stores may hold keys found nowhere else, so they move to
/// `successor` along with its drafts, and the account stays as it is if that
/// fails.
async fn retire_replaced_account(replaced: AccountDir, successor: AccountDir) {
    crate::runtime::keep_drafts_of(&replaced).await;
    let moved = tokio::task::spawn_blocking(move || {
        let moved = {
            let _layout = replaced.app_dir().map(layout::take_layout).transpose()?;
            successor.take_stores_of(&replaced)
        };
        moved?;
        removal::remove_account_if(&replaced, |_| true)
            .map(|_| ())
            .map_err(|error| std::io::Error::other(format!("{error:?}")))
    })
    .await;
    match moved {
        Ok(Ok(())) => {}
        Ok(Err(error)) => eprintln!("meteor: keeping the replaced stores failed: {error}"),
        Err(error) => eprintln!("meteor: keeping the replaced stores failed: {error}"),
    }
}

/// Before the account ends, as an access token that expired takes a refresh,
/// and that takes a live session. Everything else stops first: the server hears
/// nothing more from this device once it is told that the device is leaving.
/// Being signed out here is what matters, so a failure stays a log line.
async fn leave_the_server(account: &Account, session: &Session) {
    crate::ops::leave_all_calls(session).await;
    account.stop_work().await;
    let Some(stored) = account.dir().session_store().read() else {
        return;
    };
    if let Err(reason) = revoke_remote_session(&session.net, &stored.session).await {
        eprintln!("meteor: remote logout failed, signing out locally only: {reason}");
    }
}

async fn revoke_remote_session(net: &Net, session: &StoredAuthSession) -> Result<(), String> {
    let revoking = async {
        match session {
            // `/logout` ends the device whichever of its tokens it comes with,
            // so a refresh going on at the same time does it no harm.
            StoredAuthSession::Matrix(_) => net
                .send_last(logout::v3::Request::new(), SendOptions::until_cancelled())
                .await
                .map(|_| ())
                .map_err(|error: NetError| error.to_string()),
            // Revoking names a token, and one that was refreshed away is gone
            // already, leaving the session of its successor alive.
            StoredAuthSession::OAuth { .. } => net
                .with_last_session(async |session| revoke_oauth_session(net, session).await)
                .await
                .map_err(|error| error.to_string())?,
        }
    };
    match tokio::time::timeout(REMOTE_LOGOUT_TIMEOUT, revoking).await {
        Ok(revoked) => revoked,
        Err(_) => Err(format!("no answer within {REMOTE_LOGOUT_TIMEOUT:?}")),
    }
}

async fn revoke_oauth_session(net: &Net, session: StoredAuthSession) -> Result<(), String> {
    let login = LoggedIn {
        homeserver_url: net.homeserver().to_string(),
        session,
    };
    let flow = AuthFlow::at(&login.homeserver_url).map_err(|error| error.message)?;
    flow.sign_out(&login)
        .await
        .map_err(|error| error.to_string())
}

#[cfg(test)]
#[path = "sign_in_tests.rs"]
mod tests;
