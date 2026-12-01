//! One signed-in account while it is open.

use super::{
    AccountTasks, GlobalSettings,
    events::{AccountEvent, AppEvent, EventSink, MediaFileProgress},
    layout::{self, AccountCard, AccountDir, AccountLockError},
};
use crate::ops::IssueOrder;
use crate::runtime::{Session, room_list_changed};
use crate::search::BackfillTurns;
use crate::uninterrupted::AccountLease;
use matrix_sdk_crypto::types::SecretsBundle;
use meteor_dto::{AccountId, AccountUnreadData, ErrorCode, HubError, SyncStatusData};
use meteor_timeline::snapshot::SnapshotStore;
use ruma::api::client::uiaa::AuthData;
use std::{
    fmt,
    fs::File,
    io,
    sync::{Arc, Mutex, PoisonError, RwLock},
};
use tokio::sync::Notify;
use tokio_util::task::TaskTracker;

#[cfg(test)]
pub(crate) const CREATING_THE_CHAT_BACKGROUNDS: &str = "accounts.chat_backgrounds";

/// An open account: everything that belongs to it lives here and ends with it.
///
/// Commands reach the account they were issued for through this object, and
/// an account's tasks hold it, so nothing has to look up "the current client"
/// and no work of one account can touch another's state.
pub struct Account {
    id: AccountId,
    dir: AccountDir,
    settings: Arc<GlobalSettings>,
    backfill_turns: Arc<BackfillTurns>,
    sink: Arc<dyn EventSink>,
    /// `true` until the account ends. A lock rather than an atomic: closing
    /// it waits for an event on its way out, so that once the account has
    /// ended nothing of it comes out any more.
    outlet: RwLock<bool>,
    tasks: AccountTasks,
    /// What keeps the session itself going, like a token refresh. They end
    /// last: [`Self::stop_work`] leaves them to whoever tells the server.
    session_tasks: AccountTasks,
    timelines: Arc<SnapshotStore>,
    /// The writes of the account's notification defaults, in the order the
    /// user made them.
    push_rule_writes: IssueOrder,
    /// What hot restart tells a new Dart isolate.
    sync_state: Mutex<Option<SyncStatusData>>,
    /// `None` until the room list was first looked at.
    unread: Mutex<Option<AccountUnreadData>>,
    /// `None` until restored, and again once the account has ended.
    session: Mutex<Option<Arc<Session>>>,
    /// The password of the login that just made this account, for setting up
    /// its encryption, which only then can do without another prompt.
    login_auth: Mutex<Option<AuthData>>,
    /// What the device that let this login in with a QR code handed over,
    /// until the account's encryption took it.
    login_secrets: Mutex<Option<Box<SecretsBundle>>>,
    /// Keeps other openers out. `None` once the account has ended, which can
    /// be long before the last `Arc` goes, with a command still finishing.
    lock: Mutex<Option<Arc<File>>>,
    /// What runs under an [`AccountLease`], which ending the account waits for.
    leased: TaskTracker,
    /// Told when the stores of accounts this one replaced moved in.
    stores_replaced: Notify,
}

/// Why an account could not be opened.
#[derive(Debug)]
pub enum AccountOpenError {
    /// The account is open already, in this process or another one.
    AlreadyOpen,
    /// The directory is not an account's, so it has no id.
    NotAnAccount,
    /// Nothing is signed in there, or not any more.
    NotSignedIn,
    Io(io::Error),
}

impl fmt::Display for AccountOpenError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::AlreadyOpen => formatter.write_str("the account is open already"),
            Self::NotAnAccount => formatter.write_str("the directory has no account id"),
            Self::NotSignedIn => formatter.write_str("no stored session"),
            Self::Io(error) => write!(formatter, "locking the account failed: {error}"),
        }
    }
}

impl From<AccountOpenError> for HubError {
    fn from(error: AccountOpenError) -> Self {
        let code = match error {
            AccountOpenError::AlreadyOpen => ErrorCode::AccountInUse,
            AccountOpenError::NotSignedIn => ErrorCode::NotFound,
            AccountOpenError::NotAnAccount | AccountOpenError::Io(_) => ErrorCode::Unknown,
        };
        Self::new(code, error.to_string())
    }
}

impl From<AccountLockError> for AccountOpenError {
    fn from(error: AccountLockError) -> Self {
        match error {
            AccountLockError::Held => Self::AlreadyOpen,
            AccountLockError::Io(error) => Self::Io(error),
        }
    }
}

impl From<AccountLockError> for HubError {
    fn from(error: AccountLockError) -> Self {
        AccountOpenError::from(error).into()
    }
}

impl Account {
    /// Blocks while a removal or a move of account directories is going on;
    /// the account's own lock is taken or refused at once.
    pub(super) fn open(
        dir: AccountDir,
        settings: Arc<GlobalSettings>,
        backfill_turns: Arc<BackfillTurns>,
        sink: Arc<dyn EventSink>,
    ) -> Result<Arc<Self>, AccountOpenError> {
        let id = dir
            .id()
            .map(AccountId::new)
            .ok_or(AccountOpenError::NotAnAccount)?;
        let _layout = dir
            .app_dir()
            .map(layout::hold_layout)
            .transpose()
            .map_err(AccountOpenError::Io)?;
        if !dir.is_signed_in() {
            return Err(AccountOpenError::NotSignedIn);
        }
        let lock = dir.lock()?;
        Ok(Self::with_lock(
            id,
            dir,
            lock,
            settings,
            backfill_turns,
            sink,
        ))
    }

    /// Opens the account a login just stored, whose lock it has held since
    /// before the directory held anything.
    pub(super) fn open_new_login(
        dir: AccountDir,
        lock: File,
        settings: Arc<GlobalSettings>,
        backfill_turns: Arc<BackfillTurns>,
        sink: Arc<dyn EventSink>,
    ) -> Result<Arc<Self>, AccountOpenError> {
        let id = dir
            .id()
            .map(AccountId::new)
            .ok_or(AccountOpenError::NotAnAccount)?;
        Ok(Self::with_lock(
            id,
            dir,
            lock,
            settings,
            backfill_turns,
            sink,
        ))
    }

    fn with_lock(
        id: AccountId,
        dir: AccountDir,
        lock: File,
        settings: Arc<GlobalSettings>,
        backfill_turns: Arc<BackfillTurns>,
        sink: Arc<dyn EventSink>,
    ) -> Arc<Self> {
        Arc::new(Self {
            id,
            dir,
            settings,
            backfill_turns,
            sink,
            outlet: RwLock::new(true),
            tasks: AccountTasks::new(),
            session_tasks: AccountTasks::new(),
            timelines: Arc::default(),
            push_rule_writes: IssueOrder::default(),
            sync_state: Mutex::new(None),
            unread: Mutex::new(None),
            session: Mutex::new(None),
            login_auth: Mutex::new(None),
            login_secrets: Mutex::new(None),
            lock: Mutex::new(Some(Arc::new(lock))),
            leased: TaskTracker::new(),
            stores_replaced: Notify::new(),
        })
    }

    /// The stores of accounts this one replaced moved in, and wait for their
    /// keys to be taken in.
    pub(crate) fn took_replaced_stores(&self) {
        self.stores_replaced.notify_one();
    }

    /// Returns at once if stores moved in since the last call.
    pub(crate) async fn replaced_stores_arrived(&self) {
        self.stores_replaced.notified().await;
    }

    pub fn id(&self) -> &AccountId {
        &self.id
    }

    pub fn dir(&self) -> &AccountDir {
        &self.dir
    }

    pub fn settings(&self) -> &GlobalSettings {
        &self.settings
    }

    /// Whether this is the account the app shows, whose events it tells of.
    pub(crate) fn is_in_front(&self) -> bool {
        self.backfill_turns.is_foreground_account(&self.id)
    }

    pub(crate) fn backfill_turns(&self) -> Arc<BackfillTurns> {
        self.backfill_turns.clone()
    }

    pub(crate) fn global_settings(&self) -> Arc<GlobalSettings> {
        self.settings.clone()
    }

    pub fn tasks(&self) -> &AccountTasks {
        &self.tasks
    }

    /// The card, read off the runtime's threads, as a read on Windows waits
    /// for a writer replacing it. `None` once the account has ended.
    pub async fn card(&self) -> Option<AccountCard> {
        let dir = self.dir.clone();
        self.tasks.run_blocking(move || dir.card()).await
    }

    pub(crate) fn session_tasks(&self) -> &AccountTasks {
        &self.session_tasks
    }

    pub fn timelines(&self) -> &Arc<SnapshotStore> {
        &self.timelines
    }

    pub fn push_rule_writes(&self) -> &IssueOrder {
        &self.push_rule_writes
    }

    /// What a restore made of the account, until it ends.
    pub fn session(&self) -> Option<Arc<Session>> {
        self.session
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// `None` once the account has started to end.
    pub(crate) fn lease(&self) -> Option<AccountLease> {
        if self.leased.is_closed() {
            return None;
        }
        let lock = self.lock.lock().unwrap_or_else(PoisonError::into_inner);
        let lock = lock.as_ref()?.clone();
        Some(AccountLease::of(lock, self.leased.clone()))
    }

    pub fn attach_session(&self, session: Arc<Session>) {
        *self.session.lock().unwrap_or_else(PoisonError::into_inner) = Some(session);
    }

    pub(super) fn set_login_auth(&self, auth: Option<AuthData>) {
        *self
            .login_auth
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = auth;
    }

    pub fn take_login_auth(&self) -> Option<AuthData> {
        self.login_auth
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
    }

    pub(super) fn set_login_secrets(&self, secrets: Option<Box<SecretsBundle>>) {
        *self
            .login_secrets
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = secrets;
    }

    pub fn take_login_secrets(&self) -> Option<Box<SecretsBundle>> {
        self.login_secrets
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
    }

    pub fn is_running(&self) -> bool {
        *self.outlet.read().unwrap_or_else(PoisonError::into_inner)
    }

    /// Fails once the account has ended. A command checks this after taking
    /// anything from the account's state, and before acting on it.
    pub fn ensure_running(&self) -> Result<(), HubError> {
        if self.is_running() {
            Ok(())
        } else {
            Err(HubError::new(
                ErrorCode::SessionEnded,
                "The account the command was issued for has ended",
            ))
        }
    }

    /// Tells the user interface, unless the account has ended.
    pub fn emit(&self, event: AccountEvent) {
        let outlet = self.outlet.read().unwrap_or_else(PoisonError::into_inner);
        if *outlet {
            self.sink.emit(&self.id, event);
        }
    }

    /// Tells the user interface that what the switcher lists changed, unless
    /// the account has ended.
    pub(crate) fn tell_accounts_changed(&self) {
        let outlet = self.outlet.read().unwrap_or_else(PoisonError::into_inner);
        if *outlet {
            self.sink.emit_app(AppEvent::AccountsChanged(()));
        }
    }

    /// Remembers `status` as the account's sync state, and tells it.
    /// Resolves once the user interface can take more events. For a
    /// background loop to await between rounds, without holding a lock.
    pub fn emit_media_progress(&self, progress: MediaFileProgress) {
        let outlet = self.outlet.read().unwrap_or_else(PoisonError::into_inner);
        if *outlet {
            self.sink.emit_app(AppEvent::MediaFileProgress(progress));
        }
    }

    pub async fn room_for_events(&self) {
        self.sink.room_for_events().await;
    }

    pub fn publish_sync_state(&self, status: SyncStatusData) {
        *self
            .sync_state
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Some(status.clone());
        self.emit(AccountEvent::SyncState(status));
    }

    pub fn sync_state(&self) -> Option<SyncStatusData> {
        self.sync_state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// Remembers `unread` as the account's total, and tells it if it is new.
    pub fn publish_unread(&self, unread: AccountUnreadData) {
        let previous = self
            .unread
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .replace(unread);
        if previous != Some(unread) {
            self.emit(AccountEvent::AccountUnread(unread));
        }
    }

    pub fn unread(&self) -> Option<AccountUnreadData> {
        *self.unread.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Keeps the total for the switcher to show once the account has stopped.
    pub(super) async fn keep_unread_on_card(&self) {
        if let Some(unread) = self.unread() {
            self.keep_on_card(unread).await;
        }
    }

    pub(super) async fn keep_on_card(&self, unread: AccountUnreadData) {
        self.record_card(move |card| card.unread = unread).await;
    }

    /// Tells the state a new listener has not heard of, which is also what
    /// the user interface missed of an account while another was in front: it
    /// only listens to the one in front. Whatever an account says once as it
    /// starts belongs here.
    pub(super) fn report_state(&self) {
        if let Some(status) = self.sync_state() {
            self.emit(AccountEvent::SyncState(status));
        }
        if let Some(session) = self.session() {
            self.emit(room_list_changed(&session.rooms, true));
            for call in session.calls.told() {
                self.emit(AccountEvent::CallSession(call));
            }
        }
        if let Some(unread) = self.unread() {
            self.emit(AccountEvent::AccountUnread(unread));
        }
    }

    /// Where Dart keeps the account's chat backgrounds, so that they leave
    /// with the account. Created here, while the account runs, as Dart must
    /// not create it, see `removal::remove_chat_backgrounds`.
    pub async fn chat_background_dir(&self) -> Result<String, HubError> {
        self.ensure_running()?;
        let directory = self.dir.chat_backgrounds();
        let creating = directory.clone();
        let created = self
            .tasks
            .run_blocking(move || {
                #[cfg(test)]
                tokio::runtime::Handle::current()
                    .block_on(crate::crypto::pause::at(CREATING_THE_CHAT_BACKGROUNDS));
                match std::fs::create_dir(creating) {
                    Err(error) if error.kind() != std::io::ErrorKind::AlreadyExists => Err(error),
                    _ => Ok(()),
                }
            })
            .await
            .ok_or_else(|| {
                HubError::new(
                    ErrorCode::SessionEnded,
                    "The account the command was issued for has ended",
                )
            })?;
        created.map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?;
        Ok(directory.to_string_lossy().into_owned())
    }

    /// Records what the account switcher shows of the account while it does
    /// not run.
    pub async fn record_card(&self, update: impl FnOnce(&mut AccountCard) + Send + 'static) {
        let dir = self.dir.clone();
        let written = self
            .tasks
            .run_blocking(move || {
                dir.update_card(|card| {
                    update(card);
                    Ok(())
                })
            })
            .await;
        if let Some(Err(error)) = written {
            eprintln!("meteor: recording the account for the account switcher failed: {error}");
        }
    }

    /// Keeps a copy of the account's own avatar, fetched from `avatar_url`,
    /// for the account switcher.
    pub async fn record_avatar(&self, avatar_url: String, bytes: Vec<u8>) {
        let dir = self.dir.clone();
        let written = self
            .tasks
            .run_blocking(move || dir.keep_avatar(&avatar_url, &bytes))
            .await;
        if let Some(Err(error)) = written {
            eprintln!("meteor: keeping the account avatar failed: {error}");
        }
    }

    /// Everything but the session comes to a halt: commands are turned away,
    /// the session takes no requests but the last, and what worked with it has
    /// finished. Only [`Self::end`] may follow, with what the session still
    /// has to do in between. Like that, none of its tasks may call this.
    pub(super) async fn stop_work(&self) {
        *self.outlet.write().unwrap_or_else(PoisonError::into_inner) = false;
        if let Some(session) = self.session() {
            session.net.close_to_requests();
        }
        self.tasks.end().await;
    }

    /// Ends the account: when this returns nothing of it reaches the user
    /// interface or runs or writes any more, commands still finishing aside,
    /// which only fail, and the account can be opened again. Nothing that runs in one of
    /// its tasks may call this.
    pub(super) async fn end(&self) {
        *self.outlet.write().unwrap_or_else(PoisonError::into_inner) = false;
        self.tasks.end().await;
        self.session_tasks.end().await;
        self.timelines.clear();
        let session = self
            .session
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(session) = session {
            session.close().await;
        }
        self.leased.close();
        self.leased.wait().await;
        self.lock
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
    }
}

#[cfg(test)]
mod tests {
    use super::{Account, AccountLockError, AccountOpenError};
    use crate::accounts::{
        AccountEvent, AppEvent, EventSink,
        layout::{self, AccountDir},
    };
    use crate::testing::scratch_dir;
    use futures_util::FutureExt;
    use meteor_dto::{AccountId, ErrorCode, HubError};
    use std::path::Path;
    use std::sync::{
        Arc, Mutex, PoisonError, TryLockError, Weak,
        atomic::{AtomicBool, Ordering},
    };

    /// Looks at the outlet while an event is on its way through it.
    #[derive(Default)]
    struct OutletProbe {
        account: Mutex<Weak<Account>>,
        held_while_emitting: AtomicBool,
    }

    impl EventSink for OutletProbe {
        fn emit(&self, _account: &AccountId, _event: AccountEvent) {
            let account = self
                .account
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .upgrade();
            let held = account.is_some_and(|account| {
                matches!(account.outlet.try_write(), Err(TryLockError::WouldBlock))
            });
            self.held_while_emitting.store(held, Ordering::SeqCst);
        }

        fn emit_app(&self, _event: AppEvent) {}
    }

    fn signed_in(app: &Path) -> AccountDir {
        let dir = AccountDir::at(app.join("accounts").join("a"));
        let written = std::fs::create_dir_all(dir.path())
            .and_then(|()| std::fs::write(dir.session_file(), "{}"));
        assert!(written.is_ok(), "{written:?}");
        dir
    }

    fn open(dir: AccountDir, sink: Arc<OutletProbe>) -> Result<Arc<Account>, AccountOpenError> {
        Account::open(dir, Arc::default(), Arc::default(), sink)
    }

    fn opened(dir: AccountDir, sink: Arc<OutletProbe>) -> Arc<Account> {
        match open(dir, sink) {
            Ok(account) => account,
            Err(error) => panic!("the account opens: {error}"),
        }
    }

    /// The account's end takes the write side of the outlet, so this is what
    /// makes it wait for an event already on its way out.
    #[test]
    fn an_event_on_its_way_out_holds_the_end_of_the_account_back() {
        let app = scratch_dir("outlet");
        let probe = Arc::new(OutletProbe::default());
        let account = opened(signed_in(&app), probe.clone());
        *probe.account.lock().unwrap_or_else(PoisonError::into_inner) = Arc::downgrade(&account);

        account.emit(AccountEvent::RoomDetailsChanged("!r:x".to_owned()));

        assert!(probe.held_while_emitting.load(Ordering::SeqCst));
    }

    #[test]
    fn a_directory_without_a_name_is_no_account() {
        let opened = Account::open(
            AccountDir::at("/".into()),
            Arc::default(),
            Arc::default(),
            Arc::new(OutletProbe::default()),
        );
        assert!(matches!(opened, Err(AccountOpenError::NotAnAccount)));
    }

    /// A card update that stops inside the update until told to go on.
    struct PausedUpdate {
        release: std::sync::mpsc::Sender<()>,
        caller: tokio::task::JoinHandle<()>,
    }

    async fn paused_update(account: &Arc<Account>, name: &str) -> PausedUpdate {
        let (entered, update_entered) = tokio::sync::oneshot::channel();
        let (release, released) = std::sync::mpsc::channel::<()>();
        let name = name.to_owned();
        let caller = tokio::spawn({
            let account = account.clone();
            async move {
                account
                    .record_card(move |card| {
                        let _ = entered.send(());
                        let _ = released.recv();
                        card.display_name = Some(name);
                    })
                    .await;
            }
        });
        assert!(update_entered.await.is_ok());
        PausedUpdate { release, caller }
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn the_end_waits_for_a_card_write_and_only_then_lets_go_of_the_account() {
        let app = scratch_dir("end-waits-for-write");
        let dir = signed_in(&app);
        let account = opened(dir.clone(), Arc::default());
        let update = paused_update(&account, "Written").await;
        update.caller.abort();

        let mut end = Box::pin(account.end());
        assert!(end.as_mut().now_or_never().is_none());
        assert!(matches!(dir.lock(), Err(AccountLockError::Held)));
        // Not through `card()`, which waits on Windows for the paused writer.
        let on_disk = std::fs::read_to_string(dir.card_file()).unwrap_or_default();
        assert!(!on_disk.contains("Written"), "{on_disk}");

        assert!(update.release.send(()).is_ok());
        end.await;
        assert_eq!(dir.card().display_name.as_deref(), Some("Written"));
        assert!(dir.lock().is_ok());
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn the_end_waits_for_work_under_the_lease_nobody_waits_for_anymore() {
        let app = scratch_dir("end-waits-for-lease");
        let dir = signed_in(&app);
        let account = opened(dir.clone(), Arc::default());
        let Some(lease) = account.lease() else {
            panic!("a running account has its lock");
        };
        let (release, released) = tokio::sync::oneshot::channel::<()>();
        let (started, start) = tokio::sync::oneshot::channel::<()>();
        let caller = tokio::spawn(async move {
            lease
                .run(async move {
                    let _ = started.send(());
                    let _ = released.await;
                })
                .await
        });
        assert!(start.await.is_ok());
        caller.abort();

        let mut end = Box::pin(account.end());
        assert!(end.as_mut().now_or_never().is_none());
        assert!(matches!(dir.lock(), Err(AccountLockError::Held)));

        assert!(release.send(()).is_ok());
        end.await;
        assert!(dir.lock().is_ok());
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn the_lock_stays_with_work_that_outlives_the_account() {
        let app = scratch_dir("lease-outlives-account");
        let dir = signed_in(&app);
        let account = opened(dir.clone(), Arc::default());
        let Some(lease) = account.lease() else {
            panic!("a running account has its lock");
        };
        let (release, released) = tokio::sync::oneshot::channel::<()>();
        let (started, start) = tokio::sync::oneshot::channel::<()>();
        let running = account.leased.clone();
        let caller = tokio::spawn(async move {
            lease
                .run(async move {
                    let _ = started.send(());
                    let _ = released.await;
                })
                .await
        });
        assert!(start.await.is_ok());
        caller.abort();
        assert!(caller.await.is_err());

        drop(account);

        assert!(matches!(dir.lock(), Err(AccountLockError::Held)));
        assert!(release.send(()).is_ok());
        running.close();
        running.wait().await;
        assert!(dir.lock().is_ok());
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn an_ended_account_gives_no_lease() {
        let app = scratch_dir("ended-no-lease");
        let dir = signed_in(&app);
        let account = opened(dir, Arc::default());

        account.end().await;

        assert!(account.lease().is_none());
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn an_ended_account_writes_nothing_more() {
        let app = scratch_dir("ended-writes-nothing");
        let dir = signed_in(&app);
        let account = opened(dir.clone(), Arc::default());
        account.end().await;

        account
            .record_card(|card| card.display_name = Some("Late".to_owned()))
            .await;

        assert_eq!(dir.card().display_name, None);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_card_update_and_an_avatar_arriving_during_it_both_stay() {
        let app = scratch_dir("card-and-avatar");
        let dir = signed_in(&app);
        let url = "mxc://x/y";
        let updated = dir.update_card(|card| {
            card.avatar_url = Some(url.to_owned());
            Ok(())
        });
        assert!(updated.is_ok(), "{updated:?}");
        let account = opened(dir.clone(), Arc::default());
        let update = paused_update(&account, "Name").await;

        let avatar = tokio::spawn({
            let account = account.clone();
            async move {
                account
                    .record_avatar(url.to_owned(), b"bytes".to_vec())
                    .await;
            }
        });
        tokio::task::yield_now().await;
        assert!(update.release.send(()).is_ok());
        assert!(update.caller.await.is_ok() && avatar.await.is_ok());

        let card = dir.card();
        assert_eq!(card.display_name.as_deref(), Some("Name"));
        assert_eq!(card.avatar_file_url.as_deref(), Some(url));
        assert_eq!(
            dir.kept_avatar(&card)
                .map(std::fs::read)
                .and_then(Result::ok),
            Some(b"bytes".to_vec())
        );
    }

    #[test]
    fn an_opener_waiting_for_a_removal_finds_the_account_gone_and_leaves_it_gone() {
        let app = scratch_dir("open-during-removal");
        let dir = signed_in(&app);
        let Ok(removing) = layout::take_layout(&app) else {
            panic!("the layout locks");
        };
        let (starting, opener_starting) = std::sync::mpsc::channel();

        let opener = std::thread::spawn({
            let dir = dir.clone();
            move || {
                let _ = starting.send(());
                open(dir, Arc::default()).map(|_| ())
            }
        });
        assert!(opener_starting.recv().is_ok());
        assert!(std::fs::remove_dir_all(dir.path()).is_ok());
        drop(removing);

        let opened = opener.join();
        assert!(
            matches!(opened, Ok(Err(AccountOpenError::NotSignedIn))),
            "{opened:?}"
        );
        assert!(!dir.path().exists());
    }

    #[test]
    fn a_second_opening_says_the_account_is_in_use_and_not_that_the_disk_failed() {
        let app = scratch_dir("in-use");
        let dir = signed_in(&app);
        let _first = opened(dir.clone(), Arc::default());

        let code = open(dir, Arc::default())
            .map(|_| ())
            .map_err(HubError::from);

        assert_eq!(
            code.err().map(|error| error.code),
            Some(ErrorCode::AccountInUse)
        );
    }

    #[test]
    fn an_account_with_a_disk_problem_is_not_called_in_use() {
        let app = scratch_dir("lock-io");
        let dir = signed_in(&app);
        assert!(std::fs::create_dir(dir.path().join(".lock")).is_ok());

        let code = open(dir, Arc::default())
            .map(|_| ())
            .map_err(HubError::from);

        assert_eq!(code.err().map(|error| error.code), Some(ErrorCode::Unknown));
    }
}
