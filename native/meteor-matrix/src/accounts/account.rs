//! One signed-in account while it is open.

use super::{
    GlobalSettings,
    events::{AccountEvent, EventSink},
    layout::{self, AccountCard, AccountDir, AccountLockError},
    snapshots::TimelineSnapshots,
    tasks::AccountTasks,
};
use meteor_dto::{AccountId, ErrorCode, HubError, SyncStatusData};
use std::{
    fmt,
    fs::File,
    io,
    sync::{Arc, Mutex, PoisonError, RwLock},
};

/// An open account: everything that belongs to it lives here and ends with it.
///
/// Commands reach the account they were issued for through this object, and
/// an account's tasks hold it, so nothing has to look up "the current client"
/// and no work of one account can touch another's state.
pub struct Account {
    id: AccountId,
    dir: AccountDir,
    settings: Arc<GlobalSettings>,
    sink: Arc<dyn EventSink>,
    /// `true` until the account ends. A lock rather than an atomic: closing
    /// it waits for an event on its way out, so that once the account has
    /// ended nothing of it comes out any more.
    outlet: RwLock<bool>,
    tasks: AccountTasks,
    timelines: TimelineSnapshots,
    /// What hot restart tells a new Dart isolate.
    sync_state: Mutex<Option<SyncStatusData>>,
    /// Keeps other openers out. `None` once the account has ended, which can
    /// be long before the last `Arc` goes, with a command still finishing.
    lock: Mutex<Option<File>>,
}

/// Why an account could not be opened.
#[derive(Debug)]
pub enum AccountOpenError {
    /// The account is open already, in this process or another one.
    AlreadyOpen,
    /// The directory is not an account's, so it has no id.
    NotAnAccount,
    Io(io::Error),
}

impl fmt::Display for AccountOpenError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::AlreadyOpen => formatter.write_str("the account is open already"),
            Self::NotAnAccount => formatter.write_str("the directory has no account id"),
            Self::Io(error) => write!(formatter, "locking the account failed: {error}"),
        }
    }
}

impl From<AccountOpenError> for HubError {
    fn from(error: AccountOpenError) -> Self {
        Self::new(ErrorCode::Unknown, error.to_string())
    }
}

impl Account {
    /// Blocks on file access only: the lock is taken or refused at once.
    pub(super) fn open(
        dir: AccountDir,
        settings: Arc<GlobalSettings>,
        sink: Arc<dyn EventSink>,
    ) -> Result<Arc<Self>, AccountOpenError> {
        let id = dir
            .id()
            .map(AccountId::new)
            .ok_or(AccountOpenError::NotAnAccount)?;
        let lock = dir.lock().map_err(|error| match error {
            AccountLockError::Held => AccountOpenError::AlreadyOpen,
            AccountLockError::Io(error) => AccountOpenError::Io(error),
        })?;
        Ok(Arc::new(Self {
            id,
            dir,
            settings,
            sink,
            outlet: RwLock::new(true),
            tasks: AccountTasks::new(),
            timelines: TimelineSnapshots::default(),
            sync_state: Mutex::new(None),
            lock: Mutex::new(Some(lock)),
        }))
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

    pub fn tasks(&self) -> &AccountTasks {
        &self.tasks
    }

    pub fn timelines(&self) -> &TimelineSnapshots {
        &self.timelines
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

    /// Remembers `status` as the account's sync state, and tells it.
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

    /// Tells the state a new listener has not heard of.
    pub(super) fn report_state(&self) {
        if let Some(status) = self.sync_state() {
            self.emit(AccountEvent::SyncState(status));
        }
    }

    /// Where Dart keeps the account's chat backgrounds, so that they leave
    /// with the account. Created here, while the account runs, as Dart must
    /// not create it, see `removal::remove_chat_backgrounds`.
    pub fn chat_background_dir(&self) -> Result<String, HubError> {
        self.ensure_running()?;
        let directory = self.dir.chat_backgrounds();
        std::fs::create_dir_all(&directory)
            .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?;
        Ok(directory.to_string_lossy().into_owned())
    }

    /// Records what the account switcher shows of the account while it does
    /// not run.
    pub async fn record_card(&self, update: impl FnOnce(&mut AccountCard) + Send + 'static) {
        if !self.is_running() {
            return;
        }
        let dir = self.dir.clone();
        let written = tokio::task::spawn_blocking(move || {
            let mut card = dir.card();
            let before = card.clone();
            update(&mut card);
            if card == before {
                return Ok(());
            }
            dir.write_card(&card)
        })
        .await;
        if let Ok(Err(error)) = written {
            eprintln!("meteor: recording the account for the account switcher failed: {error}");
        }
    }

    /// Keeps a copy of the account's own avatar, fetched from `avatar_url`,
    /// for the account switcher.
    pub async fn record_avatar(&self, avatar_url: String, bytes: Vec<u8>) {
        if !self.is_running() {
            return;
        }
        let dir = self.dir.clone();
        let written = tokio::task::spawn_blocking(move || {
            let mut card = dir.card();
            if card.avatar_url.as_deref() != Some(avatar_url.as_str()) {
                return Ok(());
            }
            let kept_size = std::fs::metadata(dir.avatar_file()).map_or(0, |kept| kept.len());
            if card.avatar_file_url.as_deref() == Some(avatar_url.as_str())
                && kept_size >= bytes.len() as u64
            {
                return Ok(());
            }
            layout::write_atomically(&dir.avatar_file(), &bytes)?;
            card.avatar_file_url = Some(avatar_url);
            dir.write_card(&card)
        })
        .await;
        if let Ok(Err(error)) = written {
            eprintln!("meteor: keeping the account avatar failed: {error}");
        }
    }

    /// Ends the account: when this returns nothing of it reaches the user
    /// interface or runs any more, commands still finishing aside, which only
    /// fail, and the account can be opened again. Nothing that runs in one of
    /// its tasks may call this.
    pub(super) async fn end(&self) {
        *self.outlet.write().unwrap_or_else(PoisonError::into_inner) = false;
        self.tasks.end().await;
        self.timelines.clear();
        self.lock
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
    }
}

#[cfg(test)]
mod tests {
    use super::{Account, AccountOpenError};
    use crate::accounts::{AccountEvent, AppEvent, EventSink, GlobalSettings, layout::AccountDir};
    use crate::testing::scratch_dir;
    use meteor_dto::AccountId;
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

    /// The account's end takes the write side of the outlet, so this is what
    /// makes it wait for an event already on its way out.
    #[test]
    fn an_event_on_its_way_out_holds_the_end_of_the_account_back() {
        let app = scratch_dir("outlet");
        let probe = Arc::new(OutletProbe::default());
        let dir = AccountDir::at(app.join("accounts").join("a"));
        let Ok(account) = Account::open(dir, Arc::new(GlobalSettings::default()), probe.clone())
        else {
            panic!("the account opens");
        };
        *probe.account.lock().unwrap_or_else(PoisonError::into_inner) = Arc::downgrade(&account);

        account.emit(AccountEvent::RoomDetailsChanged("!r:x".to_owned()));

        assert!(probe.held_while_emitting.load(Ordering::SeqCst));
    }

    #[test]
    fn a_directory_without_a_name_is_no_account() {
        let opened = Account::open(
            AccountDir::at("/".into()),
            Arc::new(GlobalSettings::default()),
            Arc::new(OutletProbe::default()),
        );
        assert!(matches!(opened, Err(AccountOpenError::NotAnAccount)));
    }
}
