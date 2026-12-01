//! Which accounts are open, which one is in front, and how that changes.

use super::qr_login::QrLogins;
use super::{
    Account, AccountOpenError, GlobalSettings,
    events::{AccountSwitching, AppEvent, EventSink},
    layout::{self, AccountCard, AccountDir},
    removal, standalone,
};
use crate::error::OpError;
use crate::search::BackfillTurns;
use futures_util::future::BoxFuture;
use meteor_dto::{AccountId, AccountSummaryData, AccountUnreadData, AccountsData, ErrorCode};
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
    sync::{Arc, Mutex as StdMutex, MutexGuard, OnceLock, PoisonError, RwLock, Weak},
};
use tokio::{sync::Mutex, task::JoinHandle};
use tokio_util::sync::CancellationToken;

/// How long a switch waits for the account it stops to tell the other sides
/// of its verifications that they are cancelled.
const CANCELS_BEFORE_STOPPING: std::time::Duration = std::time::Duration::from_secs(3);

/// Where an account behind the one in front caught up, before it leaves.
pub(crate) const BEHIND_CAUGHT_UP: &str = "accounts.behind.caught_up";

/// Which accounts stay online while another one is in front.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SyncPolicy {
    /// Every account that can start runs at once.
    AllOnline,
    /// Only the foreground account stays connected; the others hear of news
    /// through push. Each of them comes up behind it when the app starts,
    /// comes back or signs another account in, and leaves again once it has
    /// what the server held for it, so that switching to it finds its rooms.
    ForegroundOnly,
}

impl SyncPolicy {
    /// Phones hear of other accounts through push, and neither their battery
    /// nor their background limits leave room for more connections.
    pub fn for_os(os: &str) -> Self {
        match os {
            "android" | "ios" => Self::ForegroundOnly,
            _ => Self::AllOnline,
        }
    }

    pub fn of_this_device() -> Self {
        Self::for_os(std::env::consts::OS)
    }
}

/// What brings an open [`Account`] to life, in the two steps Dart sits
/// between: it hears of the account after the first, so it can show what is
/// stored while the second connects.
pub trait AccountRuntime: Send + Sync {
    /// Restores the account from its files, which must not need the network.
    /// [`ErrorCode::NeedsSignIn`] says that only a new login brings it back,
    /// after marking the account so; any other failure may pass by itself. A
    /// failure leaves the files as they are.
    fn restore<'a>(&'a self, account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), OpError>>;

    /// Starts the account's sync and background work, as its tasks.
    fn run<'a>(&'a self, account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), OpError>>;

    /// Returns once the running account has all the server held for it. Takes
    /// as long as the server stays out of reach.
    fn caught_up<'a>(&'a self, account: &'a Arc<Account>) -> BoxFuture<'a, ()>;

    /// Disconnects the account that caught up and returns its unread total,
    /// counted from its rooms once all it took in is dealt with, so that
    /// nothing is under way when it ends. `None` if more came up meanwhile
    /// than it has: then it is connected again and has yet to catch up.
    fn wind_down<'a>(
        &'a self,
        account: &'a Arc<Account>,
    ) -> BoxFuture<'a, Option<AccountUnreadData>>;
}

/// The open accounts. A std lock: it is only ever held to clone or swap an
/// `Arc`, never across an `.await`, and synchronous FFI reads need it too.
#[derive(Default)]
struct Open {
    accounts: HashMap<AccountId, Arc<Account>>,
    foreground: Option<AccountId>,
    /// Those that ran in this process and no longer do. A command still on
    /// its way to one of them outlived its session, which is not the same as
    /// naming an account nobody ever heard of.
    ended: HashSet<AccountId>,
    /// Changes with every change of the foreground account, so that a switch
    /// can tell that the user was looking at something else when asking.
    generation: u64,
}

/// What a command runs on, fixed where it is issued: by the time it runs, the
/// foreground may be another account, which it must not act on.
pub struct Issued {
    target: Target,
    generation: u64,
}

enum Target {
    Account(Arc<Account>),
    NoAccount,
    EndedAccount,
    UnknownAccount,
}

impl Issued {
    /// What was in front when the command was issued, see
    /// [`AccountManager::generation`].
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// Whether the command has no running account to act on, because the
    /// account ended or none was named. An account nobody knows does not
    /// count: that is a wrong id rather than a late command.
    pub fn has_no_account_left(&self) -> bool {
        match &self.target {
            Target::Account(account) => !account.is_running(),
            Target::NoAccount | Target::EndedAccount => true,
            Target::UnknownAccount => false,
        }
    }

    /// The account the command was issued for, as long as it has not ended.
    pub fn account(&self) -> Result<&Arc<Account>, OpError> {
        match &self.target {
            Target::Account(account) => account.ensure_running().map(|()| account),
            Target::NoAccount => Err(OpError::not_logged_in()),
            Target::EndedAccount => Err(OpError::new(
                ErrorCode::SessionEnded,
                "The account the command was issued for has ended",
            )),
            Target::UnknownAccount => Err(OpError::new(ErrorCode::NotFound, "No such account")),
        }
    }
}

/// How a background start ended without failing.
enum CameUp {
    Yes(Arc<Account>),
    CalledOff,
}

/// An account coming up behind the one in front, until it did or was called
/// off.
struct BackgroundStart {
    called_off: CancellationToken,
    finished: JoinHandle<()>,
}

/// Holds every open account and owns the moves between them. See the
/// [module documentation](super).
pub struct AccountManager {
    /// What a background start keeps running on.
    pub(super) this: Weak<Self>,
    pub(super) sink: Arc<dyn EventSink>,
    pub(super) runtime: Arc<dyn AccountRuntime>,
    policy: SyncPolicy,
    pub(super) settings: Arc<GlobalSettings>,
    pub(super) backfill_turns: Arc<BackfillTurns>,
    /// Where every account's data lives, set once by Dart.
    app_dir: OnceLock<PathBuf>,
    open: RwLock<Open>,
    /// Serializes what starts or ends accounts. Held across the await of a
    /// restore, so a tokio lock, and never by anything an account's task
    /// waits for.
    pub(super) moves: Mutex<()>,
    /// These hold no [`Self::moves`] while they wait, for as long as that
    /// takes: another process can keep an account's crypto store to itself,
    /// and that must hold up neither the account in front nor the others.
    background_starts: StdMutex<HashMap<AccountDir, BackgroundStart>>,
    pub(super) qr_logins: QrLogins,
}

impl AccountManager {
    pub fn new(
        sink: Arc<dyn EventSink>,
        runtime: Arc<dyn AccountRuntime>,
        policy: SyncPolicy,
    ) -> Arc<Self> {
        Arc::new_cyclic(|this| Self {
            this: this.clone(),
            sink,
            runtime,
            policy,
            settings: Arc::default(),
            backfill_turns: Arc::default(),
            app_dir: OnceLock::new(),
            open: RwLock::default(),
            moves: Mutex::new(()),
            background_starts: StdMutex::default(),
            qr_logins: QrLogins::default(),
        })
    }

    pub fn settings(&self) -> &GlobalSettings {
        &self.settings
    }

    /// `None` until [`Self::configure`] was called.
    pub fn app_dir(&self) -> Option<&Path> {
        self.app_dir.get().map(PathBuf::as_path)
    }

    pub fn emit_app(&self, event: AppEvent) {
        self.sink.emit_app(event);
    }

    /// Sets where the accounts live and starts them; the first call of a
    /// process does. Later ones come from a Flutter hot restart: the accounts
    /// kept running and only Dart lost what it knew, so they just tell it.
    pub async fn configure(&self, app_dir: PathBuf) {
        let _moves = self.moves.lock().await;
        if self.app_dir.set(app_dir.clone()).is_err() {
            self.report_state();
            return;
        }
        self.start_accounts(app_dir).await;
    }

    fn report_state(&self) {
        let open = self.read_open();
        let restored = open.foreground.is_some();
        let foreground = open.foreground.clone();
        let accounts: Vec<Arc<Account>> = open.accounts.values().cloned().collect();
        drop(open);
        self.emit_app(AppEvent::ForegroundAccount(foreground));
        self.emit_app(AppEvent::SessionRestored(restored));
        for account in accounts {
            account.report_state();
        }
    }

    /// The caller holds [`Self::moves`].
    async fn start_accounts(&self, app_dir: PathBuf) {
        let settled_dir = app_dir.clone();
        let settled = tokio::task::spawn_blocking(move || {
            layout::keep_private(&settled_dir);
            removal::settle_accounts(&settled_dir);
            layout::main_account_dir(&settled_dir)
        })
        .await;
        let main = match settled {
            Ok(main) => main,
            Err(error) => {
                eprintln!("meteor: settling the accounts failed: {error}");
                self.emit_app(AppEvent::SessionRestored(false));
                return;
            }
        };
        // Where none is recorded, or the one recorded can't start, the one
        // started here stays in front from then on.
        let remembered = tokio::task::spawn_blocking({
            let (app_dir, main) = (app_dir.clone(), main.clone());
            move || {
                if main.has_session() {
                    layout::set_active_account(&app_dir, &main)
                } else {
                    Ok(())
                }
            }
        })
        .await
        .map_err(std::io::Error::other)
        .flatten();
        if let Err(error) = remembered {
            eprintln!("meteor: remembering the active account failed: {error}");
        }
        let restored = self.bring_to_front(&main).await;
        let lost = matches!(&restored, Err(error) if error.code == ErrorCode::NeedsSignIn);
        let continued = lost && self.continue_with_any_of(other_accounts(&main)).await;
        if restored.is_err() && !continued {
            self.emit_app(AppEvent::SessionRestored(false));
        }
        self.start_in_background(&app_dir);
    }

    /// Lets the accounts behind the one in front catch up where they do not
    /// stay connected, which is what coming back to the app asks for. Those
    /// that stay connected need nothing.
    pub async fn catch_up_behind(&self) {
        let _moves = self.moves.lock().await;
        self.let_others_catch_up();
    }

    /// Refreshes the tokens of every running account whose access token is
    /// past half its life, as the app comes back to the foreground, see
    /// [`meteor_net::TokenExpiry::is_past_half_life`]. Returns before that.
    pub fn refresh_tokens_ahead(&self) {
        for account in self.accounts() {
            let Some(session) = account.session() else {
                continue;
            };
            let net = session.net.clone();
            account
                .tasks()
                .spawn(async move { crate::runtime::refresh_ahead(&net).await });
        }
    }

    /// The caller holds [`Self::moves`].
    pub(super) fn let_others_catch_up(&self) {
        if self.policy == SyncPolicy::ForegroundOnly
            && let Some(app_dir) = self.app_dir()
        {
            self.start_in_background(app_dir);
        }
    }

    /// The account in front cannot be held up by these, and one failing or
    /// waiting says nothing about the others. Coming up is also what upgrades
    /// an account's stores, so no account waits for its turn in front with
    /// that. The caller holds [`Self::moves`], as whoever needs the files of
    /// an account calls its start off under it.
    fn start_in_background(&self, app_dir: &Path) {
        let Some(this) = self.this.upgrade() else {
            return;
        };
        // Held throughout, so that a start ending at once finds itself listed.
        let mut starts = self.lock_background_starts();
        for (dir, card) in layout::signed_in_account_dirs(app_dir) {
            if dir.waits_for_sign_in(&card) || self.is_open(&dir) || starts.contains_key(&dir) {
                continue;
            }
            let called_off = CancellationToken::new();
            let finished = tokio::spawn(this.clone().start_behind(dir.clone(), called_off.clone()));
            starts.insert(
                dir,
                BackgroundStart {
                    called_off,
                    finished,
                },
            );
        }
    }

    async fn start_behind(self: Arc<Self>, dir: AccountDir, called_off: CancellationToken) {
        match self.come_up_behind(&dir, &called_off).await {
            Ok(CameUp::Yes(account)) => {
                if self.policy == SyncPolicy::ForegroundOnly {
                    self.leave_once_caught_up(&account, &called_off).await;
                }
            }
            Ok(CameUp::CalledOff) => {}
            Err(error) => {
                eprintln!("meteor: starting an account failed: {}", error.message);
                self.tell_of_failed_start(&called_off).await;
            }
        }
        self.lock_background_starts().remove(&dir);
    }

    /// Said between moves, so that what Dart hears of a move is the same
    /// whatever happens behind it. A move that calls the start off deals with
    /// the account, and tells of it, itself.
    async fn tell_of_failed_start(&self, called_off: &CancellationToken) {
        let _moves = tokio::select! {
            biased;
            () = called_off.cancelled() => return,
            moves = self.moves.lock() => moves,
        };
        if !called_off.is_cancelled() {
            self.emit_app(AppEvent::AccountsChanged(()));
        }
    }

    /// Ends soon once `called_off`: whoever does that holds [`Self::moves`]
    /// and waits. Opening is not cut short, as it may be taking the account's
    /// lock, which the caller is about to need.
    async fn come_up_behind(
        &self,
        dir: &AccountDir,
        called_off: &CancellationToken,
    ) -> Result<CameUp, OpError> {
        let account = self.open_account(dir).await?;
        let restored = tokio::select! {
            biased;
            () = called_off.cancelled() => None,
            restored = self.restore(&account) => Some(restored),
        };
        match restored {
            Some(restored) => restored?,
            None => {
                account.end().await;
                return Ok(CameUp::CalledOff);
            }
        }
        let moves = tokio::select! {
            biased;
            () = called_off.cancelled() => None,
            moves = self.moves.lock() => Some(moves),
        };
        let Some(_moves) = moves else {
            account.end().await;
            return Ok(CameUp::CalledOff);
        };
        if called_off.is_cancelled() || self.is_open(dir) || !still_signed_in(dir).await {
            account.end().await;
            return Ok(CameUp::CalledOff);
        }
        account.record_card(|card| card.needs_sign_in = false).await;
        self.install(&account, false);
        self.run(&account).await?;
        self.emit_app(AppEvent::AccountsChanged(()));
        Ok(CameUp::Yes(account))
    }

    /// Ends `account`, which came up behind the one in front, once it has
    /// what the server held for it, unless the user brought it to the front
    /// meanwhile: then it just stays connected. Whoever calls this off or
    /// ends the account deals with it from there.
    async fn leave_once_caught_up(&self, account: &Arc<Account>, called_off: &CancellationToken) {
        let ended = account.tasks().token();
        loop {
            tokio::select! {
                biased;
                () = called_off.cancelled() => return,
                () = ended.cancelled() => return,
                () = self.runtime.caught_up(account) => {}
            }
            crate::crypto::pause::at(BEHIND_CAUGHT_UP).await;
            // Nothing can bring the account to the front under this, and
            // winding down waits for nothing the server has to answer.
            let _moves = tokio::select! {
                biased;
                () = called_off.cancelled() => return,
                moves = self.moves.lock() => moves,
            };
            if self.is_in_front(account) || !account.is_running() {
                return;
            }
            if let Some(unread) = self.runtime.wind_down(account).await {
                account.keep_on_card(unread).await;
                self.end(account).await;
                self.emit_app(AppEvent::AccountsChanged(()));
                return;
            }
        }
    }

    /// For a caller holding [`Self::moves`] that needs the files of `dir`:
    /// nothing of a background start is left of it afterwards.
    pub(super) async fn call_off_background_start(&self, dir: &AccountDir) {
        let start = self.lock_background_starts().remove(dir);
        if let Some(start) = start {
            start.called_off.cancel();
            if let Err(error) = start.finished.await {
                eprintln!("meteor: starting an account failed: {error}");
            }
        }
    }

    fn lock_background_starts(&self) -> MutexGuard<'_, HashMap<AccountDir, BackgroundStart>> {
        self.background_starts
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    /// Returns once no background start is left, however each one ended.
    #[cfg(test)]
    pub(crate) async fn background_starts_finished(&self) {
        let starts: Vec<BackgroundStart> = self
            .lock_background_starts()
            .drain()
            .map(|(_, start)| start)
            .collect();
        for start in starts {
            assert!(start.finished.await.is_ok());
        }
    }

    /// Returns once the background start of `dir` is over, with all that
    /// follows from it.
    #[cfg(test)]
    pub(crate) async fn background_start_finished(&self, dir: &AccountDir) {
        let start = self.lock_background_starts().remove(dir);
        if let Some(start) = start {
            assert!(start.finished.await.is_ok());
        }
    }

    /// Fixes what a command issued now runs on: the account it names, or the
    /// one in front. Call synchronously where the command is issued.
    pub fn issue(&self, named: Option<&AccountId>) -> Issued {
        let open = self.read_open();
        let target = match named {
            Some(id) => match open.accounts.get(id) {
                Some(account) => Target::Account(account.clone()),
                None if open.ended.contains(id) => Target::EndedAccount,
                None => Target::UnknownAccount,
            },
            None => open
                .foreground
                .as_ref()
                .and_then(|id| open.accounts.get(id))
                .map_or(Target::NoAccount, |account| {
                    Target::Account(account.clone())
                }),
        };
        Issued {
            target,
            generation: open.generation,
        }
    }

    /// Fixes what a command that names no account runs on: none, whichever
    /// is in front. Such a command is either about the app as a whole, or
    /// comes from a user interface that has nothing in front, and it must not
    /// reach an account it has not heard of yet.
    pub fn issue_without_account(&self) -> Issued {
        Issued {
            target: Target::NoAccount,
            generation: self.read_open().generation,
        }
    }

    /// Changes with every change of what is in front.
    pub fn generation(&self) -> u64 {
        self.read_open().generation
    }

    pub fn account(&self, id: &AccountId) -> Option<Arc<Account>> {
        self.read_open().accounts.get(id).cloned()
    }

    pub fn foreground(&self) -> Option<Arc<Account>> {
        let open = self.read_open();
        open.accounts.get(open.foreground.as_ref()?).cloned()
    }

    /// Every open account, in no particular order.
    pub fn accounts(&self) -> Vec<Arc<Account>> {
        self.read_open().accounts.values().cloned().collect()
    }

    /// The signed-in accounts, as the account switcher shows them.
    pub async fn list_accounts(&self) -> AccountsData {
        let Some(app_dir) = self.app_dir().map(Path::to_path_buf) else {
            return AccountsData::default();
        };
        let foreground = self.foreground().map(|account| account.dir().clone());
        let unread: HashMap<AccountDir, AccountUnreadData> = self
            .accounts()
            .iter()
            .filter_map(|account| Some((account.dir().clone(), account.unread()?)))
            .collect();
        tokio::task::spawn_blocking(move || {
            let accounts = layout::signed_in_account_dirs(&app_dir)
                .into_iter()
                .filter_map(|(dir, card)| {
                    let unread = unread.get(&dir).copied();
                    account_summary(&dir, card, foreground.as_ref(), unread)
                })
                .collect();
            AccountsData { accounts }
        })
        .await
        .unwrap_or_default()
    }

    /// Brings `account_id` to the front. Under [`SyncPolicy::ForegroundOnly`]
    /// the account in front ends, with nothing of it removed: it is restored
    /// just the same when switched back to. A switch to the account in front
    /// does nothing. One that fails goes back to the account it left, or to
    /// any other that can start.
    pub async fn switch_account(&self, issued: &Issued, account_id: &str) -> Result<(), OpError> {
        let _moves = self.moves.lock().await;
        self.ensure_foreground_unchanged(issued)?;
        let dir = self.signed_in_account(account_id).await?.0;
        let left = self.foreground();
        if left.as_ref().is_some_and(|left| *left.dir() == dir) {
            return Ok(());
        }
        // Before anything stops: failing here leaves the account in front.
        self.remember_as_active(&dir).await?;
        let left = left.map(|left| left.dir().clone());
        self.leave_foreground().await;
        self.emit_switching(false);
        let Err(error) = self.bring_to_front(&dir).await else {
            return Ok(());
        };
        eprintln!("meteor: switching accounts failed: {}", error.message);
        self.fall_back_from(&dir, left).await;
        Err(error)
    }

    /// Removes `account_id`, an account waiting for a new login, with
    /// everything stored of it: the user chose to give up on what its files
    /// may still hold. An account that runs leaves by signing out instead.
    pub async fn remove_account(&self, issued: &Issued, account_id: &str) -> Result<(), OpError> {
        let _moves = self.moves.lock().await;
        self.ensure_foreground_unchanged(issued)?;
        let (dir, card) = self.signed_in_account(account_id).await?;
        if !dir.waits_for_sign_in(&card) {
            return Err(not_waiting_for_sign_in());
        }
        self.call_off_background_start(&dir).await;
        let removed = tokio::task::spawn_blocking(move || {
            // Again under the locks: another process may have just signed it
            // back in.
            removal::remove_account_if(&dir, |dir| dir.waits_for_sign_in(&dir.card()))
        })
        .await??;
        removed.then_some(()).ok_or_else(not_waiting_for_sign_in)
    }

    /// Ends every account, as quitting does: nothing is signed out, and the
    /// next start finds them all again.
    pub async fn shutdown(&self) {
        let _moves = self.moves.lock().await;
        let starting: Vec<AccountDir> = self.lock_background_starts().keys().cloned().collect();
        for dir in starting {
            self.call_off_background_start(&dir).await;
        }
        for account in self.accounts() {
            self.end(&account).await;
        }
    }

    pub(super) fn ensure_foreground_unchanged(&self, issued: &Issued) -> Result<(), OpError> {
        self.ensure_generation(issued.generation)
    }

    pub(super) fn ensure_generation(&self, generation: u64) -> Result<(), OpError> {
        if self.read_open().generation == generation {
            Ok(())
        } else {
            Err(OpError::new(
                ErrorCode::SessionEnded,
                "The session the command was issued in has ended",
            ))
        }
    }

    async fn signed_in_account(
        &self,
        account_id: &str,
    ) -> Result<(AccountDir, AccountCard), OpError> {
        let app_dir = self.app_dir().map(Path::to_path_buf);
        let account_id = account_id.to_owned();
        tokio::task::spawn_blocking(move || {
            app_dir
                .into_iter()
                .flat_map(|app_dir| layout::signed_in_account_dirs(&app_dir))
                .find(|(dir, _)| dir.id() == Some(account_id.as_str()))
        })
        .await?
        .ok_or_else(|| OpError::new(ErrorCode::NotFound, "No such account"))
    }

    pub(super) async fn remember_as_active(&self, dir: &AccountDir) -> Result<(), OpError> {
        let Some(app_dir) = self.app_dir().map(Path::to_path_buf) else {
            return Ok(());
        };
        let dir = dir.clone();
        tokio::task::spawn_blocking(move || layout::set_active_account(&app_dir, &dir))
            .await
            .map_err(std::io::Error::other)
            .flatten()
            .map_err(|error| {
                OpError::new(
                    ErrorCode::Unknown,
                    format!("Failed to remember the active account: {error}"),
                )
            })
    }

    /// Nothing is in front afterwards. Under [`SyncPolicy::ForegroundOnly`]
    /// the account that was has ended by then.
    pub(super) async fn leave_foreground(&self) {
        let Some(left) = self.foreground() else {
            return;
        };
        match self.policy {
            SyncPolicy::AllOnline => {
                leave_calls(&left).await;
                self.set_foreground(None);
            }
            SyncPolicy::ForegroundOnly => {
                // The user interface cancels the flows of an account it
                // switches away from as the session it shows ends, which it
                // hears of only once this account has stopped.
                if let Some(session) = left.session() {
                    let security = session.security.clone();
                    drop(session);
                    security
                        .cancel_flows_before_stopping(CANCELS_BEFORE_STOPPING)
                        .await;
                }
                left.keep_unread_on_card().await;
                self.end(&left).await;
            }
        }
    }

    pub(super) fn emit_switching(&self, signed_out: bool) {
        self.emit_app(AppEvent::AccountSwitching(AccountSwitching { signed_out }));
    }

    /// `failed` could not take over from `left`, the account that was in
    /// front before it. Nothing is in front, and Dart heard that `left` left.
    /// With nothing left behind the user is on the login page, and stays there.
    pub(super) async fn fall_back_from(&self, failed: &AccountDir, left: Option<AccountDir>) {
        self.emit_switching(false);
        let Some(left) = left else {
            self.emit_app(AppEvent::SessionRestored(false));
            return;
        };
        let mut accounts = other_accounts(failed);
        accounts.retain(|account| *account != left);
        accounts.insert(0, left);
        if !self.continue_with_any_of(accounts).await {
            self.emit_app(AppEvent::SessionRestored(false));
        }
    }

    /// Brings the first of `accounts` that can start to the front, one that
    /// runs before any that would have to come up, which can take as long as
    /// another process keeps it waiting. Nothing is in front and Dart heard
    /// that the last account left. Returns whether one started.
    pub(super) async fn continue_with_any_of(&self, mut accounts: Vec<AccountDir>) -> bool {
        accounts.sort_by_key(|account| !self.is_open(account));
        for account in accounts {
            // Nothing here is left to stop for: the marker only tells the next
            // launch which account to start, and any is better than none.
            if let Err(error) = self.remember_as_active(&account).await {
                eprintln!("meteor: {}", error.message);
            }
            match self.bring_to_front(&account).await {
                Ok(()) => return true,
                Err(error) => {
                    eprintln!("meteor: starting another account failed: {}", error.message);
                    self.emit_switching(false);
                }
            }
        }
        false
    }

    /// Makes `dir` the foreground account, starting it unless it runs. A
    /// success has told Dart through `session_restored(true)`. A failure
    /// leaves nothing of it running and the telling to the caller, who may
    /// have another account to go on with; Dart may have heard of it already,
    /// if it failed while starting.
    async fn bring_to_front(&self, dir: &AccountDir) -> Result<(), OpError> {
        if let Some(account) = self.open_account_at(dir) {
            self.set_foreground(Some(account.id().clone()));
            self.emit_app(AppEvent::SessionRestored(true));
            account.report_state();
            return Ok(());
        }
        self.call_off_background_start(dir).await;
        let account = self.open_account(dir).await?;
        self.restore(&account).await?;
        account.record_card(|card| card.needs_sign_in = false).await;
        // Installed before Dart hears of it, so the commands Dart sends in
        // response are issued for this account rather than the one it
        // replaces.
        self.install(&account, true);
        self.emit_app(AppEvent::SessionRestored(true));
        self.run(&account).await
    }

    async fn open_account(&self, dir: &AccountDir) -> Result<Arc<Account>, OpError> {
        loop {
            standalone::call_off_action(dir).await;
            let (dir, settings, sink) = (dir.clone(), self.settings.clone(), self.sink.clone());
            let turns = self.backfill_turns.clone();
            let held_by_action = dir.clone();
            let opened =
                tokio::task::spawn_blocking(move || Account::open(dir, settings, turns, sink))
                    .await?;
            match opened {
                Err(AccountOpenError::AlreadyOpen) if standalone::action_holds(&held_by_action) => {
                }
                opened => return Ok(opened?),
            }
        }
    }

    /// Leaves nothing of `account` running if it fails.
    async fn restore(&self, account: &Arc<Account>) -> Result<(), OpError> {
        if let Err(error) = self.runtime.restore(account).await {
            account.end().await;
            return Err(error);
        }
        Ok(())
    }

    pub(super) async fn run(&self, account: &Arc<Account>) -> Result<(), OpError> {
        let ran = self.runtime.run(account).await;
        if ran.is_err() {
            // Kept on disk like any account that failed to load for a
            // transient reason, but nothing of it may keep running behind the
            // login page.
            self.end(account).await;
        }
        ran
    }

    pub(super) fn install(&self, account: &Arc<Account>, to_front: bool) {
        {
            let mut open = self.write_open();
            open.accounts.insert(account.id().clone(), account.clone());
        }
        if to_front {
            self.set_foreground(Some(account.id().clone()));
        }
    }

    fn set_foreground(&self, foreground: Option<AccountId>) {
        {
            let mut open = self.write_open();
            open.foreground = foreground.clone();
            open.generation += 1;
        }
        self.backfill_turns
            .set_foreground_account(foreground.clone());
        self.emit_app(AppEvent::ForegroundAccount(foreground));
    }

    /// Takes the account out before ending it, so that commands issued from
    /// here on find it gone rather than ending.
    pub(super) async fn end(&self, account: &Arc<Account>) {
        let was_in_front = {
            let mut open = self.write_open();
            open.accounts.remove(account.id());
            open.ended.insert(account.id().clone());
            open.foreground.as_ref() == Some(account.id())
        };
        if was_in_front {
            self.set_foreground(None);
        }
        leave_calls(account).await;
        account.end().await;
    }

    /// Leaves the calls of every account, as quitting the app does, which
    /// leaves the accounts running until the process ends.
    pub async fn leave_all_calls(&self) {
        let accounts = self.accounts();
        futures_util::future::join_all(accounts.iter().map(|account| leave_calls(account))).await;
    }

    pub(super) fn is_in_front(&self, account: &Account) -> bool {
        self.read_open().foreground.as_ref() == Some(account.id())
    }

    pub(super) fn open_account_at(&self, dir: &AccountDir) -> Option<Arc<Account>> {
        self.account(&AccountId::new(dir.id()?))
    }

    fn is_open(&self, dir: &AccountDir) -> bool {
        self.open_account_at(dir).is_some()
    }

    fn read_open(&self) -> std::sync::RwLockReadGuard<'_, Open> {
        self.open.read().unwrap_or_else(PoisonError::into_inner)
    }

    fn write_open(&self) -> std::sync::RwLockWriteGuard<'_, Open> {
        self.open.write().unwrap_or_else(PoisonError::into_inner)
    }
}

async fn still_signed_in(dir: &AccountDir) -> bool {
    let dir = dir.clone();
    tokio::task::spawn_blocking(move || dir.is_signed_in() && !dir.waits_for_sign_in(&dir.card()))
        .await
        .unwrap_or(false)
}

fn not_waiting_for_sign_in() -> OpError {
    OpError::invalid("Only an account that lost its session")
}

/// The signed-in accounts other than `account` that can start, the one to go
/// on with first.
pub(super) fn other_accounts(account: &AccountDir) -> Vec<AccountDir> {
    let Some(app_dir) = account.app_dir() else {
        return Vec::new();
    };
    let main = layout::main_account_dir(app_dir);
    let mut accounts: Vec<AccountDir> = layout::signed_in_account_dirs(app_dir)
        .into_iter()
        .filter(|(dir, card)| dir != account && !dir.waits_for_sign_in(card))
        .map(|(dir, _)| dir)
        .collect();
    accounts.sort_by_key(|dir| *dir != main);
    accounts
}

pub(crate) fn account_summary(
    dir: &AccountDir,
    card: AccountCard,
    foreground: Option<&AccountDir>,
    live_unread: Option<AccountUnreadData>,
) -> Option<AccountSummaryData> {
    let (user_id, homeserver_url) = dir
        .session_store()
        .read()
        .map(|stored| {
            (
                stored.session.meta().user_id.to_string(),
                stored.homeserver_url,
            )
        })
        .or_else(|| Some((card.user_id.clone()?, card.homeserver_url.clone()?)))?;
    let needs_sign_in = dir.waits_for_sign_in(&card);
    let unread = live_unread.unwrap_or(card.unread);
    let avatar_path = dir
        .kept_avatar(&card)
        .map(|file| file.to_string_lossy().into_owned());
    Some(AccountSummaryData {
        id: dir.id()?.to_owned(),
        user_id,
        homeserver_url,
        display_name: card.display_name,
        avatar_url: card.avatar_url,
        avatar_path,
        is_active: foreground == Some(dir),
        needs_sign_in,
        unread,
    })
}

#[cfg(test)]
#[path = "manager_tests.rs"]
mod tests;

/// The account's calls end with it, or with it leaving the front: the call
/// pages are of the account in front.
async fn leave_calls(account: &Account) {
    if let Some(session) = account.session() {
        crate::ops::leave_all_calls(&session).await;
    }
}
