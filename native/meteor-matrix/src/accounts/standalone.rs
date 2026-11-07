//! An account opened for one button of a notification, in a process where
//! nothing else runs it. The app starting up in this process is told to go
//! first: an action gives way to it rather than keep it out, and what the
//! action queued is the app's to send from then on.

use super::{
    Account, AccountEvent, AccountOpenError, AppEvent, EventSink, GlobalSettings,
    layout::AccountDir,
};
use crate::search::BackfillTurns;
use meteor_dto::AccountId;
use std::{
    collections::HashMap,
    sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError},
};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;

static HOLDS: LazyLock<Mutex<HashMap<AccountDir, Arc<Hold>>>> = LazyLock::new(Mutex::default);

fn holds() -> MutexGuard<'static, HashMap<AccountDir, Arc<Hold>>> {
    HOLDS.lock().unwrap_or_else(PoisonError::into_inner)
}

struct Hold {
    called_off: CancellationToken,
    finished: watch::Sender<bool>,
}

/// Nobody listens in a process that runs no app.
struct NoListener;

impl EventSink for NoListener {
    fn emit(&self, _account: &AccountId, _event: AccountEvent) {}
    fn emit_app(&self, _event: AppEvent) {}
}

/// Tells the app about an action from before the account opens, so that it
/// can't take the account being open for another process's doing.
struct Registered {
    dir: AccountDir,
    hold: Arc<Hold>,
}

impl Registered {
    fn new(dir: AccountDir) -> Self {
        let hold = Arc::new(Hold {
            called_off: CancellationToken::new(),
            finished: watch::Sender::new(false),
        });
        holds().insert(dir.clone(), hold.clone());
        Self { dir, hold }
    }
}

impl Drop for Registered {
    fn drop(&mut self) {
        holds().remove(&self.dir);
        self.hold.finished.send_replace(true);
    }
}

/// The account for as long as a notification's button works with it.
pub(crate) struct ActionAccount {
    account: Arc<Account>,
    registered: Registered,
}

impl ActionAccount {
    /// Blocks like [`Account::open`].
    pub(crate) fn open(
        dir: AccountDir,
        settings: Arc<GlobalSettings>,
    ) -> Result<Self, AccountOpenError> {
        let registered = Registered::new(dir.clone());
        let turns = Arc::new(BackfillTurns::default());
        let account = Account::open(dir, settings, turns, Arc::new(NoListener))?;
        Ok(Self {
            account,
            registered,
        })
    }

    pub(crate) fn account(&self) -> &Arc<Account> {
        &self.account
    }

    /// Whether, or else when, the app wants the account.
    pub(crate) fn called_off(&self) -> &CancellationToken {
        &self.registered.hold.called_off
    }

    pub(crate) async fn finish(self) {
        self.account.end().await;
    }
}

/// Has an action on `dir` wind up, and waits until it let go of the account.
pub(super) async fn call_off_action(dir: &AccountDir) {
    let hold = holds().get(dir).cloned();
    if let Some(hold) = hold {
        hold.called_off.cancel();
        let mut finished = hold.finished.subscribe();
        // The sender is `hold` itself, which lives right here.
        let _ = finished.wait_for(|finished| *finished).await;
    }
}

/// An action that opened `dir` between a look and the attempt to open it.
pub(super) fn action_holds(dir: &AccountDir) -> bool {
    holds().contains_key(dir)
}
