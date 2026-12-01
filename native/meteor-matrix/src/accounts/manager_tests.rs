//! The moves between accounts, against a scripted [`AccountRuntime`].

use super::{AccountManager, AccountRuntime, SyncPolicy};
use crate::accounts::account::CREATING_THE_CHAT_BACKGROUNDS;
use crate::accounts::{
    Account, AccountEvent, AppEvent, EventSink,
    layout::{self, AccountCard, AccountDir, AccountLockError},
};
use crate::crypto::pause;
use crate::error::OpError;
use crate::testing::{OtherProcess, scratch_dir};
use futures_util::{FutureExt, future::BoxFuture};
use meteor_dto::{AccountId, AccountUnreadData, ErrorCode, SyncState, SyncStatusData};
use meteor_timeline::snapshot::SnapshotItems;
use serde_json::json;
use std::{
    collections::{HashMap, HashSet},
    future::Future,
    path::Path,
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio::sync::{Notify, watch};

fn replace_card(dir: &AccountDir, replacement: AccountCard) -> std::io::Result<()> {
    dir.update_card(|card| {
        *card = replacement;
        Ok(())
    })
}

#[derive(Debug, PartialEq, Eq, Clone)]
struct Emitted {
    account: Option<String>,
    name: &'static str,
    json: String,
}

#[derive(Default)]
struct RecordingSink(Mutex<Vec<Emitted>>);

impl RecordingSink {
    fn record(&self, account: Option<String>, name: &'static str, json: String) {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(Emitted {
                account,
                name,
                json,
            });
    }

    fn all(&self) -> Vec<Emitted> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// The app's events as `name:payload`, in the order they were emitted.
    fn app_events_and_foreground(&self) -> Vec<String> {
        self.all()
            .into_iter()
            .filter(|event| event.account.is_none())
            .map(|event| format!("{}:{}", event.name, event.json))
            .collect()
    }

    /// Like [`Self::app_events_and_foreground`], for the tests about what
    /// else the app hears.
    fn app_events(&self) -> Vec<String> {
        self.app_events_and_foreground()
            .into_iter()
            .filter(|event| !event.starts_with("foreground_account:"))
            .collect()
    }

    fn of_account(&self, id: &str) -> Vec<&'static str> {
        self.all()
            .into_iter()
            .filter(|event| event.account.as_deref() == Some(id))
            .map(|event| event.name)
            .collect()
    }
}

impl EventSink for RecordingSink {
    fn emit(&self, account: &AccountId, event: AccountEvent) {
        let json = event.to_json().unwrap_or_default();
        self.record(Some(account.to_string()), event.name(), json);
    }

    fn emit_app(&self, event: AppEvent) {
        self.record(None, event.name(), event.to_json().unwrap_or_default());
    }
}

/// Runs each account as one task that lasts until the account ends, unless
/// told to fail.
#[derive(Default)]
struct Script {
    failing_restores: Mutex<HashMap<String, ErrorCode>>,
    failing_runs: Mutex<HashMap<String, ErrorCode>>,
    held_restores: Mutex<HashMap<String, Arc<HeldRestore>>>,
    held_upgrades: Mutex<HashMap<String, Arc<HeldRestore>>>,
    upgrading: Mutex<Option<Arc<Account>>>,
    restores: AtomicUsize,
    live_tasks: Arc<AtomicUsize>,
    running: watch::Sender<Vec<String>>,
    caught_up: watch::Sender<HashSet<String>>,
    /// Accounts whose room list turns out longer as they wind down, once.
    grown_lists: Mutex<HashSet<String>>,
    wound_down_early: Notify,
    unread_at_the_end: Mutex<HashMap<String, AccountUnreadData>>,
}

/// A restore that waits, as one does for another process to give up an
/// account's crypto store.
#[derive(Default)]
struct HeldRestore {
    reached: Notify,
    released: Notify,
    returning: Notify,
}

impl Script {
    /// The server has nothing more for `id`.
    fn catch_up(&self, id: &str) {
        self.caught_up.send_modify(|ids| {
            ids.insert(id.to_owned());
        });
    }

    /// Holds the next restore of `id` only.
    fn hold_restore(&self, id: &str) -> Arc<HeldRestore> {
        let held = Arc::new(HeldRestore::default());
        self.held_restores
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(id.to_owned(), held.clone());
        held
    }

    /// Holds the next restore of `id` in work on its files, which goes on
    /// when the restore is called off.
    fn hold_upgrade(&self, id: &str) -> Arc<HeldRestore> {
        let held = Arc::new(HeldRestore::default());
        self.held_upgrades
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(id.to_owned(), held.clone());
        held
    }

    /// Returns once the account in the held upgrade has started to end.
    async fn until_upgrading_account_ends(&self) {
        let upgrading = self
            .upgrading
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let Some(account) = upgrading else {
            panic!("no upgrade is held");
        };
        while account.lease().is_some() {
            tokio::task::yield_now().await;
        }
    }

    fn take_held_upgrade(&self, account: &Account) -> Option<Arc<HeldRestore>> {
        self.held_upgrades
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(account.id().as_str())
    }

    fn take_held_restore(&self, account: &Account) -> Option<Arc<HeldRestore>> {
        self.held_restores
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(account.id().as_str())
    }

    async fn until_running(&self, id: &str) {
        let mut running = self.running.subscribe();
        let seen = running
            .wait_for(|running| running.iter().any(|name| name == id))
            .await;
        assert!(seen.is_ok());
    }

    fn fail_restore(&self, id: &str, code: ErrorCode) {
        self.failing_restores
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(id.to_owned(), code);
    }

    fn fail_run(&self, id: &str, code: ErrorCode) {
        self.failing_runs
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(id.to_owned(), code);
    }

    fn allow_restore(&self, id: &str) {
        self.failing_restores
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(id);
    }

    fn outcome(
        failing: &Mutex<HashMap<String, ErrorCode>>,
        account: &Account,
    ) -> Result<(), OpError> {
        let failing = failing.lock().unwrap_or_else(PoisonError::into_inner);
        match failing.get(account.id().as_str()) {
            Some(code) => Err(OpError::new(*code, "scripted")),
            None => Ok(()),
        }
    }
}

/// Counts a task for as long as it exists, however it ends.
struct LiveTask(Arc<AtomicUsize>);

impl LiveTask {
    fn new(count: &Arc<AtomicUsize>) -> Self {
        count.fetch_add(1, Ordering::SeqCst);
        Self(count.clone())
    }
}

impl Drop for LiveTask {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

impl AccountRuntime for Script {
    fn restore<'a>(&'a self, account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), OpError>> {
        Box::pin(async move {
            self.restores.fetch_add(1, Ordering::SeqCst);
            if let Some(held) = self.take_held_restore(account) {
                held.reached.notify_one();
                held.released.notified().await;
                held.returning.notify_one();
            }
            if let Some(held) = self.take_held_upgrade(account)
                && let Some(lease) = account.lease()
            {
                *self
                    .upgrading
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner) = Some(account.clone());
                let upgraded = lease.run(async move {
                    held.reached.notify_one();
                    held.released.notified().await;
                    held.returning.notify_one();
                });
                assert!(upgraded.await.is_ok());
            }
            Self::outcome(&self.failing_restores, account)
        })
    }

    fn run<'a>(&'a self, account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), OpError>> {
        Box::pin(async move {
            let task = LiveTask::new(&self.live_tasks);
            account.tasks().spawn(async move {
                let _task = task;
                std::future::pending::<()>().await;
            });
            account.publish_sync_state(SyncStatusData::without_error(SyncState::Connecting));
            self.running
                .send_modify(|running| running.push(account.id().to_string()));
            Self::outcome(&self.failing_runs, account)
        })
    }

    fn caught_up<'a>(&'a self, account: &'a Arc<Account>) -> BoxFuture<'a, ()> {
        Box::pin(async move {
            let mut caught_up = self.caught_up.subscribe();
            let reached = caught_up.wait_for(|ids| ids.contains(account.id().as_str()));
            assert!(reached.await.is_ok());
        })
    }

    fn wind_down<'a>(
        &'a self,
        account: &'a Arc<Account>,
    ) -> BoxFuture<'a, Option<AccountUnreadData>> {
        Box::pin(async move {
            let id = account.id().as_str();
            let grew = self
                .grown_lists
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(id);
            if grew {
                self.caught_up.send_modify(|ids| {
                    ids.remove(id);
                });
                self.wound_down_early.notify_one();
                return None;
            }
            let unread = self
                .unread_at_the_end
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            Some(unread.get(id).copied().unwrap_or_default())
        })
    }
}

struct Fixture {
    sink: Arc<RecordingSink>,
    script: Arc<Script>,
    manager: Arc<AccountManager>,
}

/// Gives `future` every chance to get done, blocking work of its included.
async fn assert_held_up<T>(future: &mut (impl Future<Output = T> + Unpin)) {
    for _ in 0..1000 {
        assert!(future.now_or_never().is_none(), "nothing held it up");
        assert!(tokio::task::spawn_blocking(|| ()).await.is_ok());
    }
}

fn fixture(policy: SyncPolicy) -> Fixture {
    let sink = Arc::new(RecordingSink::default());
    let script = Arc::new(Script::default());
    let manager = AccountManager::new(sink.clone(), script.clone(), policy);
    Fixture {
        sink,
        script,
        manager,
    }
}

fn signed_in(app: &Path, id: &str, added_at: u64) -> AccountDir {
    let dir = AccountDir::at(app.join("accounts").join(id));
    let session = json!({
        "homeserver_url": "https://example.org/",
        "session": {"Matrix": {
            "user_id": format!("@{id}:example.org"),
            "device_id": "DEVICE",
            "access_token": "token",
        }},
    });
    let card = AccountCard {
        added_at,
        user_id: Some(format!("@{id}:example.org")),
        homeserver_url: Some("https://example.org/".to_owned()),
        ..AccountCard::default()
    };
    let written = std::fs::create_dir_all(dir.store())
        .and_then(|()| std::fs::write(dir.session_file(), session.to_string()))
        .and_then(|()| replace_card(&dir, card));
    assert!(written.is_ok(), "{written:?}");
    dir
}

fn id(id: &str) -> AccountId {
    AccountId::new(id)
}

fn foreground_of(manager: &AccountManager) -> Option<String> {
    manager.foreground().map(|account| account.id().to_string())
}

fn code<T>(result: Result<T, OpError>) -> Option<ErrorCode> {
    result.err().map(|error| error.code)
}

fn account_of(manager: &AccountManager, name: &str) -> Arc<Account> {
    match manager.account(&id(name)) {
        Some(account) => account,
        None => panic!("{name} is not open"),
    }
}

/// Returns the revision it published.
fn publish_empty_timeline(account: &Account, key: &str) -> u64 {
    let mut published = 0;
    let outcome = SnapshotItems::from_messages(&[]).publish(
        account.timelines(),
        key,
        || false,
        |revision| published = revision,
    );
    assert!(outcome.is_ok());
    published
}

const RESTORED: &str = "session_restored:true";
const NOT_RESTORED: &str = "session_restored:false";
const SWITCHING: &str = "account_switching:{\"signedOut\":false}";
const ACCOUNTS_CHANGED: &str = "accounts_changed:null";

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_fresh_data_directory_is_a_client_without_accounts() {
    let app = scratch_dir("fresh");
    let fixture = fixture(SyncPolicy::ForegroundOnly);

    fixture.manager.configure(app.to_path_buf()).await;

    assert_eq!(fixture.sink.app_events(), [NOT_RESTORED]);
    assert!(fixture.manager.foreground().is_none());
    assert!(layout::account_dirs(&app).is_empty());
    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn two_accounts_run_at_once_without_mixing_commands_events_or_snapshots() {
    let app = scratch_dir("two-accounts");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.background_starts_finished().await;

    let a = fixture.manager.issue(Some(&id("a")));
    let b = fixture.manager.issue(Some(&id("b")));
    let (Ok(a), Ok(b)) = (a.account(), b.account()) else {
        panic!("both accounts run");
    };
    assert_eq!(a.id(), &id("a"));
    assert_eq!(b.id(), &id("b"));

    a.emit(AccountEvent::RoomDetailsChanged("!a:x".to_owned()));
    b.emit(AccountEvent::RoomDetailsChanged("!b:x".to_owned()));
    let details: Vec<(Option<String>, String)> = fixture
        .sink
        .all()
        .into_iter()
        .filter(|event| event.name == "room_details_changed")
        .map(|event| (event.account, event.json))
        .collect();
    assert_eq!(
        details,
        [
            (Some("a".to_owned()), "\"!a:x\"".to_owned()),
            (Some("b".to_owned()), "\"!b:x\"".to_owned()),
        ]
    );

    let of_a = publish_empty_timeline(a, "!same:x");
    let of_b = publish_empty_timeline(b, "!same:x");
    let revision = |account: &Account| account.timelines().current("!same:x").map(|s| s.revision);
    assert_eq!(revision(a), Some(of_a));
    assert_eq!(revision(b), Some(of_b));

    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 2);
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("a"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_command_without_an_account_runs_on_the_foreground_one() {
    let app = scratch_dir("foreground-command");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.background_starts_finished().await;

    let issued = fixture.manager.issue(None);
    assert_eq!(
        issued.account().ok().map(|account| account.id().clone()),
        Some(id("a"))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_command_finds_no_account_the_way_the_protocol_says() {
    let app = scratch_dir("no-account");
    signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);

    assert_eq!(
        code(fixture.manager.issue(None).account()),
        Some(ErrorCode::SessionEnded)
    );

    fixture.manager.configure(app.to_path_buf()).await;
    assert_eq!(
        code(fixture.manager.issue(Some(&id("gone"))).account()),
        Some(ErrorCode::NotFound)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_command_without_an_account_does_not_go_to_the_one_in_front() {
    let app = scratch_dir("without-account");
    signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;

    assert_eq!(
        code(fixture.manager.issue_without_account().account()),
        Some(ErrorCode::SessionEnded)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_command_naming_an_account_that_ended_is_late_rather_than_wrong() {
    let app = scratch_dir("named-ended");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let switch = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&switch, "b").await;
    assert!(switched.is_ok());

    assert_eq!(
        code(fixture.manager.issue(Some(&id("a"))).account()),
        Some(ErrorCode::SessionEnded)
    );

    let switch = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&switch, "a").await;
    assert!(switched.is_ok());
    assert!(fixture.manager.issue(Some(&id("a"))).account().is_ok());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn dart_hears_who_is_in_front_before_anything_else_about_a_switch() {
    let app = scratch_dir("foreground-order");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;

    let switch = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&switch, "b").await;

    assert!(switched.is_ok());
    assert_eq!(
        fixture.sink.app_events_and_foreground(),
        [
            "foreground_account:\"a\"",
            RESTORED,
            "foreground_account:null",
            SWITCHING,
            "foreground_account:\"b\"",
            RESTORED,
        ]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_switch_between_running_accounts_tells_who_is_in_front_as_well() {
    let app = scratch_dir("foreground-online");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.background_starts_finished().await;

    let switch = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&switch, "b").await;

    assert!(switched.is_ok());
    assert_eq!(
        fixture.sink.app_events_and_foreground(),
        [
            "foreground_account:\"a\"",
            RESTORED,
            ACCOUNTS_CHANGED,
            "foreground_account:null",
            SWITCHING,
            "foreground_account:\"b\"",
            RESTORED,
        ]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_hot_restart_hears_who_is_in_front_before_the_session_is_reported() {
    let app = scratch_dir("foreground-restart");
    signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;

    fixture.manager.configure(app.to_path_buf()).await;

    assert_eq!(
        fixture.sink.app_events_and_foreground(),
        [
            "foreground_account:\"a\"",
            RESTORED,
            "foreground_account:\"a\"",
            RESTORED,
        ]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_command_issued_for_an_account_never_lands_on_the_one_that_replaced_it() {
    let app = scratch_dir("issued-replaced");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;

    let issued_for_a = fixture.manager.issue(None);
    let switch = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&switch, "b").await;
    assert!(switched.is_ok(), "{switched:?}");

    assert_eq!(code(issued_for_a.account()), Some(ErrorCode::SessionEnded));
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("b"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_ended_account_is_silent_before_the_switch_is_announced() {
    let app = scratch_dir("ended-silent");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let a = account_of(&fixture.manager, "a");
    a.emit(AccountEvent::RoomDetailsChanged("!before:x".to_owned()));

    let switch = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&switch, "b").await;
    assert!(switched.is_ok(), "{switched:?}");

    a.emit(AccountEvent::RoomDetailsChanged("!after:x".to_owned()));
    a.publish_sync_state(SyncStatusData::without_error(SyncState::Connecting));
    assert_eq!(
        fixture.sink.of_account("a"),
        ["sync_state", "room_details_changed"]
    );
    assert_eq!(fixture.sink.app_events(), [RESTORED, SWITCHING, RESTORED]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_ending_account_takes_all_its_tasks_and_its_lock_with_it() {
    let app = scratch_dir("ending");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let a = account_of(&fixture.manager, "a");
    publish_empty_timeline(&a, "!r:x");
    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 1);

    let switch = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&switch, "b").await;
    assert!(switched.is_ok(), "{switched:?}");

    assert_eq!(a.tasks().running_tasks(), 0);
    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 1);
    assert!(a.timelines().current("!r:x").is_none());
    assert!(a.dir().lock().is_ok());
    assert!(b.lock().is_err());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_cannot_be_opened_twice_until_its_holder_lets_go() {
    let app = scratch_dir("opened-twice");
    signed_in(&app, "a", 1);
    let first = fixture(SyncPolicy::ForegroundOnly);
    first.manager.configure(app.to_path_buf()).await;
    assert_eq!(foreground_of(&first.manager).as_deref(), Some("a"));

    let second = fixture(SyncPolicy::ForegroundOnly);
    second.manager.configure(app.to_path_buf()).await;
    assert_eq!(second.sink.app_events(), [NOT_RESTORED]);
    assert!(second.manager.foreground().is_none());
    assert_eq!(second.script.restores.load(Ordering::SeqCst), 0);

    first.manager.shutdown().await;
    let issued = second.manager.issue(None);
    let switched = second.manager.switch_account(&issued, "a").await;
    assert!(switched.is_ok(), "{switched:?}");
    assert_eq!(foreground_of(&second.manager).as_deref(), Some("a"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn hot_restart_tells_the_new_isolate_what_runs_and_touches_nothing() {
    let app = scratch_dir("hot-restart");
    signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let running = account_of(&fixture.manager, "a");
    assert_eq!(fixture.sink.of_account("a"), ["sync_state"]);

    fixture.manager.configure(app.to_path_buf()).await;

    assert_eq!(fixture.sink.app_events(), [RESTORED, RESTORED]);
    assert_eq!(fixture.sink.of_account("a"), ["sync_state", "sync_state"]);
    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 1);
    assert!(Arc::ptr_eq(&running, &account_of(&fixture.manager, "a")));
    assert!(running.is_running());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn hot_restart_without_an_account_says_so() {
    let app = scratch_dir("hot-restart-none");
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.configure(app.to_path_buf()).await;
    assert_eq!(fixture.sink.app_events(), [NOT_RESTORED, NOT_RESTORED]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_launch_starts_the_active_account() {
    let app = scratch_dir("active");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let activated = layout::set_active_account(&app, &b);
    assert!(activated.is_ok(), "{activated:?}");
    let fixture = fixture(SyncPolicy::ForegroundOnly);

    fixture.manager.configure(app.to_path_buf()).await;

    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("b"));
    assert!(fixture.manager.account(&id("a")).is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_restored_account_no_longer_needs_a_sign_in() {
    let app = scratch_dir("needs-cleared");
    let a = signed_in(&app, "a", 1);
    let marked = a.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");
    let fixture = fixture(SyncPolicy::ForegroundOnly);

    fixture.manager.configure(app.to_path_buf()).await;

    assert!(!a.card().needs_sign_in);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_launch_goes_on_with_another_account_when_the_main_one_lost_its_session() {
    let app = scratch_dir("lost-main");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.script.fail_restore("a", ErrorCode::NeedsSignIn);

    fixture.manager.configure(app.to_path_buf()).await;

    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("b"));
    assert_eq!(fixture.sink.app_events(), [RESTORED]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_passing_failure_of_the_main_account_keeps_the_user_on_it() {
    let app = scratch_dir("transient-main");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.script.fail_restore("a", ErrorCode::Unknown);

    fixture.manager.configure(app.to_path_buf()).await;

    assert!(fixture.manager.foreground().is_none());
    assert_eq!(fixture.sink.app_events(), [NOT_RESTORED]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_switch_tells_the_end_of_one_account_and_the_start_of_the_next() {
    let app = scratch_dir("switch");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;

    let issued = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&issued, "b").await;

    assert!(switched.is_ok(), "{switched:?}");
    assert_eq!(fixture.sink.app_events(), [RESTORED, SWITCHING, RESTORED]);
    assert!(fixture.manager.account(&id("a")).is_none());
    assert_eq!(layout::main_account_dir(&app), b);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn switching_to_the_account_in_front_does_nothing() {
    let app = scratch_dir("switch-same");
    signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let running = account_of(&fixture.manager, "a");

    let issued = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&issued, "a").await;

    assert!(switched.is_ok(), "{switched:?}");
    assert!(running.is_running());
    assert_eq!(fixture.sink.app_events(), [RESTORED]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn switching_to_an_unknown_account_changes_nothing() {
    let app = scratch_dir("switch-unknown");
    signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;

    let issued = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&issued, "gone").await;

    assert_eq!(code(switched), Some(ErrorCode::NotFound));
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("a"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_switch_asked_for_before_another_one_finished_is_refused() {
    let app = scratch_dir("switch-stale");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    signed_in(&app, "c", 3);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;

    let first = fixture.manager.issue(None);
    let second = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&first, "b").await;
    assert!(switched.is_ok(), "{switched:?}");

    let stale = fixture.manager.switch_account(&second, "c").await;

    assert_eq!(code(stale), Some(ErrorCode::SessionEnded));
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("b"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_switch_goes_back_to_the_account_it_left() {
    let app = scratch_dir("switch-back");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.script.fail_restore("b", ErrorCode::NeedsSignIn);

    let issued = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&issued, "b").await;

    assert_eq!(code(switched), Some(ErrorCode::NeedsSignIn));
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("a"));
    assert_eq!(
        fixture.sink.app_events(),
        [RESTORED, SWITCHING, SWITCHING, RESTORED]
    );
    assert_eq!(layout::main_account_dir(&app).id(), Some("a"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_switch_to_an_account_that_just_failed_behind_tells_of_it_alone() {
    let app = scratch_dir("switch-to-failed-behind");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    let coming_up = fixture.script.hold_restore("b");
    fixture.script.fail_restore("b", ErrorCode::NeedsSignIn);
    fixture.manager.configure(app.to_path_buf()).await;
    coming_up.reached.notified().await;
    let left = account_of(&fixture.manager, "a");
    let leaving = left.tasks().clone();
    let creating = pause::arm(CREATING_THE_CHAT_BACKGROUNDS);
    let created = tokio::spawn(async move { left.chat_background_dir().await });
    creating.until_arrived().await;

    let issued = fixture.manager.issue(None);
    let manager = fixture.manager.clone();
    let switch = tokio::spawn(async move { manager.switch_account(&issued, "b").await });
    leaving.token().cancelled().await;
    coming_up.released.notify_one();
    coming_up.returning.notified().await;
    creating.release();
    let switched = switch.await;

    assert!(matches!(&switched, Ok(Err(error)) if error.code == ErrorCode::NeedsSignIn));
    assert!(created.await.is_ok());
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("a"));
    assert_eq!(
        fixture.sink.app_events(),
        [RESTORED, SWITCHING, SWITCHING, RESTORED]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_failing_behind_a_switch_is_told_of_after_the_switch() {
    let app = scratch_dir("failed-behind-a-switch");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    signed_in(&app, "c", 3);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    let failing = fixture.script.hold_restore("b");
    fixture.script.fail_restore("b", ErrorCode::Unknown);
    let coming_up = fixture.script.hold_restore("c");
    fixture.manager.configure(app.to_path_buf()).await;
    failing.reached.notified().await;
    coming_up.reached.notified().await;
    let coming_to_front = fixture.script.hold_restore("c");

    let issued = fixture.manager.issue(None);
    let manager = fixture.manager.clone();
    let switch = tokio::spawn(async move { manager.switch_account(&issued, "c").await });
    coming_to_front.reached.notified().await;
    failing.released.notify_one();
    failing.returning.notified().await;
    let told_during_the_switch = fixture.sink.app_events();
    coming_to_front.released.notify_one();
    let switched = switch.await;
    fixture.manager.background_starts_finished().await;

    assert!(matches!(switched, Ok(Ok(()))), "{switched:?}");
    assert_eq!(told_during_the_switch, [RESTORED, SWITCHING]);
    assert_eq!(
        fixture.sink.app_events(),
        [RESTORED, SWITCHING, RESTORED, ACCOUNTS_CHANGED]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_switch_goes_on_with_any_account_when_the_one_it_left_fails_too() {
    let app = scratch_dir("switch-other");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    signed_in(&app, "c", 3);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.script.fail_restore("a", ErrorCode::Unknown);
    fixture.script.fail_restore("b", ErrorCode::Unknown);

    let issued = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&issued, "b").await;

    assert_eq!(code(switched), Some(ErrorCode::Unknown));
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("c"));
    assert_eq!(layout::main_account_dir(&app).id(), Some("c"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_switch_with_nothing_to_go_on_with_ends_on_the_login_page() {
    let app = scratch_dir("switch-nothing");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.script.fail_restore("a", ErrorCode::Unknown);
    fixture.script.fail_restore("b", ErrorCode::Unknown);

    let issued = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&issued, "b").await;

    assert!(switched.is_err());
    assert!(fixture.manager.foreground().is_none());
    assert_eq!(
        fixture.sink.app_events().last().map(String::as_str),
        Some(NOT_RESTORED)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_switch_from_the_login_page_stays_there_when_it_fails() {
    let app = scratch_dir("switch-from-login");
    signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.script.fail_restore("a", ErrorCode::Unknown);
    fixture.manager.configure(app.to_path_buf()).await;

    let issued = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&issued, "a").await;
    assert!(switched.is_err());
    assert_eq!(
        fixture.sink.app_events(),
        [NOT_RESTORED, SWITCHING, SWITCHING, NOT_RESTORED]
    );

    fixture.script.allow_restore("a");
    let issued = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&issued, "a").await;
    assert!(switched.is_ok(), "{switched:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_failing_to_run_leaves_nothing_running() {
    let app = scratch_dir("run-fails");
    let a = signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.script.fail_run("a", ErrorCode::Unknown);

    fixture.manager.configure(app.to_path_buf()).await;

    assert!(fixture.manager.foreground().is_none());
    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 0);
    assert_eq!(fixture.sink.app_events(), [RESTORED, NOT_RESTORED]);
    assert!(a.has_session());
    assert!(a.lock().is_ok());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn with_all_accounts_online_a_switch_stops_nothing() {
    let app = scratch_dir("all-online");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.background_starts_finished().await;
    let a = account_of(&fixture.manager, "a");
    let b = account_of(&fixture.manager, "b");
    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 2);

    let issued = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&issued, "b").await;

    assert!(switched.is_ok(), "{switched:?}");
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("b"));
    assert!(a.is_running() && b.is_running());
    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 2);
    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 2);
    assert_eq!(
        fixture.sink.app_events(),
        [RESTORED, ACCOUNTS_CHANGED, SWITCHING, RESTORED]
    );
    assert_eq!(
        fixture.sink.of_account("b"),
        ["sync_state", "sync_state"],
        "the foreground account tells where its sync stands"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn with_all_accounts_online_one_failing_leaves_the_others_alone() {
    let app = scratch_dir("all-online-failing");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    signed_in(&app, "c", 3);
    let fixture = fixture(SyncPolicy::AllOnline);
    fixture.script.fail_restore("b", ErrorCode::Unknown);

    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.background_starts_finished().await;

    assert!(fixture.manager.account(&id("a")).is_some());
    assert!(fixture.manager.account(&id("b")).is_none());
    assert!(fixture.manager.account(&id("c")).is_some());
    assert_eq!(
        fixture.sink.app_events(),
        [RESTORED, ACCOUNTS_CHANGED, ACCOUNTS_CHANGED]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn with_all_accounts_online_a_failed_switch_returns_to_the_running_account() {
    let app = scratch_dir("all-online-back");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    fixture.script.fail_restore("b", ErrorCode::Unknown);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.background_starts_finished().await;
    let a = account_of(&fixture.manager, "a");

    let issued = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&issued, "b").await;

    assert!(switched.is_err());
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("a"));
    assert!(a.is_running());
    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 3);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_switcher_lists_accounts_in_order_with_what_it_needs() {
    let app = scratch_dir("list");
    let older = signed_in(&app, "z-older", 1);
    let newer = signed_in(&app, "a-newer", 2);
    let card = AccountCard {
        display_name: Some("Newer".to_owned()),
        avatar_url: Some("mxc://x/y".to_owned()),
        avatar_file_url: Some("mxc://x/y".to_owned()),
        avatar_file: Some("avatar-y".to_owned()),
        ..newer.card()
    };
    let avatar = newer.path().join("avatar-y");
    let written = replace_card(&newer, card).and_then(|()| std::fs::write(&avatar, "bytes"));
    assert!(written.is_ok(), "{written:?}");
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;

    let listed = fixture.manager.list_accounts().await.accounts;

    assert_eq!(listed.len(), 2);
    assert_eq!(listed[0].id, "z-older");
    assert_eq!(listed[0].user_id, "@z-older:example.org");
    assert!(listed[0].is_active);
    assert_eq!(listed[0].avatar_path, None);
    assert_eq!(listed[1].display_name.as_deref(), Some("Newer"));
    assert!(!listed[1].is_active);
    assert_eq!(listed[1].avatar_path.as_deref(), avatar.to_str());
    drop(older);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_avatar_from_another_url_is_not_shown() {
    let app = scratch_dir("list-stale-avatar");
    let a = signed_in(&app, "a", 1);
    let card = AccountCard {
        avatar_url: Some("mxc://x/new".to_owned()),
        avatar_file_url: Some("mxc://x/old".to_owned()),
        avatar_file: Some("avatar-old".to_owned()),
        ..a.card()
    };
    let avatar = a.path().join("avatar-old");
    let written = replace_card(&a, card).and_then(|()| std::fs::write(avatar, "bytes"));
    assert!(written.is_ok(), "{written:?}");
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;

    let listed = fixture.manager.list_accounts().await.accounts;

    assert_eq!(listed[0].avatar_path, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_that_lost_its_session_is_listed_from_its_card() {
    let app = scratch_dir("list-lost");
    let lost = signed_in(&app, "lost", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.shutdown().await;
    assert!(std::fs::remove_file(lost.session_file()).is_ok());
    let card = lost.card();
    assert_eq!(card.user_id.as_deref(), Some("@lost:example.org"));

    let listed = fixture.manager.list_accounts().await.accounts;

    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].user_id, "@lost:example.org");
    assert!(listed[0].needs_sign_in);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nothing_is_listed_before_the_data_directory_is_known() {
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    assert!(fixture.manager.list_accounts().await.accounts.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_an_account_waiting_for_a_sign_in_can_be_removed() {
    let app = scratch_dir("remove");
    let waiting = signed_in(&app, "waiting", 1);
    let healthy = signed_in(&app, "healthy", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture
        .script
        .fail_restore("waiting", ErrorCode::NeedsSignIn);
    let marked = waiting.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");
    fixture.manager.configure(app.to_path_buf()).await;
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("healthy"));

    let issued = fixture.manager.issue(None);
    let refused = fixture.manager.remove_account(&issued, "healthy").await;
    assert_eq!(code(refused), Some(ErrorCode::Invalid));
    assert!(healthy.has_session());

    let removed = fixture.manager.remove_account(&issued, "waiting").await;
    assert!(removed.is_ok(), "{removed:?}");
    assert!(!waiting.path().exists());

    let gone = fixture.manager.remove_account(&issued, "waiting").await;
    assert_eq!(code(gone), Some(ErrorCode::NotFound));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_open_account_is_not_removed_even_if_its_session_file_went_missing() {
    let app = scratch_dir("remove-open");
    let a = signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    assert!(std::fs::remove_file(a.session_file()).is_ok());

    let issued = fixture.manager.issue(None);
    let refused = fixture.manager.remove_account(&issued, "a").await;

    assert_eq!(code(refused), Some(ErrorCode::AccountInUse));
    assert!(a.store().exists());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_another_process_has_open_is_not_removed_and_stays_lockable_by_it() {
    let app = scratch_dir("remove-other-process");
    let a = signed_in(&app, "a", 1);
    let waiting = signed_in(&app, "waiting", 2);
    assert!(std::fs::remove_file(waiting.session_file()).is_ok());
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let other_process = OtherProcess::holding_open(&waiting);

    let issued = fixture.manager.issue(None);
    let refused = fixture.manager.remove_account(&issued, "waiting").await;

    assert_eq!(code(refused), Some(ErrorCode::AccountInUse));
    assert!(waiting.store().exists());
    assert!(a.has_session());
    drop(other_process);
    let issued = fixture.manager.issue(None);
    let removed = fixture.manager.remove_account(&issued, "waiting").await;
    assert!(removed.is_ok(), "{removed:?}");
    assert!(!waiting.path().exists());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_another_process_has_open_cannot_be_switched_to() {
    let app = scratch_dir("switch-other-process");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let _other_process = OtherProcess::holding_open(&b);

    let issued = fixture.manager.issue(None);
    let refused = fixture.manager.switch_account(&issued, "b").await;

    assert_eq!(code(refused), Some(ErrorCode::AccountInUse));
    let front = fixture
        .manager
        .foreground()
        .map(|account| account.id().clone());
    assert_eq!(front, Some(AccountId::new("a")));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn shutting_down_ends_every_account_and_keeps_them_signed_in() {
    let app = scratch_dir("shutdown");
    let a = signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.background_starts_finished().await;

    fixture.manager.shutdown().await;

    assert!(fixture.manager.accounts().is_empty());
    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 0);
    assert!(a.has_session() && b.has_session());
    assert!(a.lock().is_ok() && b.lock().is_ok());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_card_recorded_while_running_is_kept_and_one_after_the_end_is_not() {
    let app = scratch_dir("card");
    let a = signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let running = account_of(&fixture.manager, "a");

    running
        .record_card(|card| card.display_name = Some("Running".to_owned()))
        .await;
    assert_eq!(a.card().display_name.as_deref(), Some("Running"));

    fixture.manager.shutdown().await;
    running
        .record_card(|card| card.display_name = Some("Ended".to_owned()))
        .await;
    assert_eq!(a.card().display_name.as_deref(), Some("Running"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_avatar_file_follows_the_card() {
    let app = scratch_dir("avatar");
    let a = signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let running = account_of(&fixture.manager, "a");

    running.record_avatar("mxc://x/y".to_owned(), vec![1]).await;
    assert_eq!(a.card().avatar_file, None, "the card names no such avatar");

    running
        .record_card(|card| card.avatar_url = Some("mxc://x/y".to_owned()))
        .await;
    running.record_avatar("mxc://x/y".to_owned(), vec![1]).await;
    let card = a.card();
    let kept = a.kept_avatar(&card).map(std::fs::read);
    assert_eq!(kept.and_then(Result::ok), Some(vec![1]));
    assert_eq!(card.avatar_file_url.as_deref(), Some("mxc://x/y"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn each_account_gets_its_own_chat_backgrounds_while_it_runs() {
    let app = scratch_dir("backgrounds");
    let a = signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let running = account_of(&fixture.manager, "a");

    let directory = running.chat_background_dir().await;
    assert_eq!(directory.ok().as_deref(), a.chat_backgrounds().to_str());
    assert!(a.chat_backgrounds().is_dir());

    fixture.manager.shutdown().await;
    assert_eq!(
        code(running.chat_background_dir().await),
        Some(ErrorCode::SessionEnded)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_end_of_an_account_has_to_wait_for_its_chat_backgrounds_being_created() {
    let app = scratch_dir("backgrounds-admitted");
    signed_in(&app, "a", 1);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let running = account_of(&fixture.manager, "a");
    let tasks = running.tasks().clone();
    let others = tasks.running_tasks();

    let creating = pause::arm(CREATING_THE_CHAT_BACKGROUNDS);
    let created = tokio::spawn(async move { running.chat_background_dir().await });
    creating.until_arrived().await;

    assert_eq!(tasks.running_tasks(), others + 1);
    creating.release();
    assert!(matches!(created.await, Ok(Ok(_))));
    fixture.manager.shutdown().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn dart_hears_of_each_account_that_came_up_behind_the_one_in_front() {
    let app = scratch_dir("background-started");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);

    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.background_starts_finished().await;

    assert!(
        fixture
            .sink
            .app_events()
            .iter()
            .any(|event| event.starts_with("accounts_changed")),
        "{:?}",
        fixture.sink.app_events()
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_that_signs_out_behind_the_one_in_front_is_heard_of() {
    let app = scratch_dir("background-logout");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.background_starts_finished().await;
    let before = fixture.sink.app_events().len();

    fixture
        .manager
        .logout(&fixture.manager.issue(Some(&id("b"))))
        .await;

    let events = fixture.sink.app_events();
    assert!(
        events[before..]
            .iter()
            .any(|event| event.starts_with("accounts_changed")),
        "{events:?}"
    );
    assert!(fixture.manager.foreground().is_some());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_kept_waiting_holds_up_nothing_else() {
    let app = scratch_dir("kept-waiting");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    signed_in(&app, "c", 3);
    let fixture = fixture(SyncPolicy::AllOnline);
    let held = fixture.script.hold_restore("b");

    fixture.manager.configure(app.to_path_buf()).await;
    held.reached.notified().await;
    fixture.script.until_running("c").await;

    for account in ["c", "a"] {
        let issued = fixture.manager.issue(None);
        let switched = fixture.manager.switch_account(&issued, account).await;
        assert!(switched.is_ok(), "{switched:?}");
        assert_eq!(foreground_of(&fixture.manager).as_deref(), Some(account));
    }
    fixture.manager.logout(&fixture.manager.issue(None)).await;
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("c"));
    assert!(fixture.manager.account(&id("b")).is_none());

    let told_before = fixture.sink.app_events().len();
    held.released.notify_one();
    fixture.manager.background_starts_finished().await;

    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("c"));
    assert!(fixture.manager.account(&id("b")).is_some());
    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 2);
    assert_eq!(fixture.sink.app_events()[told_before..], [ACCOUNTS_CHANGED]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn switching_to_an_account_kept_waiting_takes_over_its_start() {
    let app = scratch_dir("switch-to-waiting");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    let held = fixture.script.hold_restore("b");
    fixture.manager.configure(app.to_path_buf()).await;
    held.reached.notified().await;

    let issued = fixture.manager.issue(None);
    let switched = fixture.manager.switch_account(&issued, "b").await;

    assert!(switched.is_ok(), "{switched:?}");
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("b"));
    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn quitting_does_not_wait_for_an_account_kept_waiting() {
    let app = scratch_dir("quit-while-waiting");
    signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    let held = fixture.script.hold_restore("b");
    fixture.manager.configure(app.to_path_buf()).await;
    held.reached.notified().await;

    fixture.manager.shutdown().await;

    assert!(fixture.manager.accounts().is_empty());
    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 0);
    let waiting_ended = Account::open(
        AccountDir::at(app.join("accounts").join("b")),
        fixture.manager.settings.clone(),
        fixture.manager.backfill_turns.clone(),
        fixture.sink.clone(),
    );
    assert!(waiting_ended.is_ok());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_signed_out_while_it_waited_does_not_come_up() {
    let app = scratch_dir("signed-out-waiting");
    signed_in(&app, "a", 1);
    let lost = signed_in(&app, "b", 2);
    let gone = signed_in(&app, "c", 3);
    let fixture = fixture(SyncPolicy::AllOnline);
    let held_lost = fixture.script.hold_restore("b");
    let held_gone = fixture.script.hold_restore("c");
    fixture.manager.configure(app.to_path_buf()).await;
    held_lost.reached.notified().await;
    held_gone.reached.notified().await;

    let marked = lost.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");
    let discarded = gone.mark_for_discard();
    assert!(discarded.is_ok(), "{discarded:?}");
    held_lost.released.notify_one();
    held_gone.released.notify_one();
    fixture.manager.background_starts_finished().await;

    assert!(fixture.manager.account(&id("b")).is_none());
    assert!(fixture.manager.account(&id("c")).is_none());
    assert!(lost.waits_for_sign_in(&lost.card()));
    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_kept_waiting_can_be_given_up_on() {
    let app = scratch_dir("remove-waiting");
    signed_in(&app, "a", 1);
    let waiting = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    let held = fixture.script.hold_restore("b");
    fixture.manager.configure(app.to_path_buf()).await;
    held.reached.notified().await;
    let marked = waiting.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");

    let issued = fixture.manager.issue(None);
    let removed = fixture.manager.remove_account(&issued, "b").await;

    assert!(removed.is_ok(), "{removed:?}");
    assert!(!waiting.is_signed_in());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn another_process_stays_out_of_an_upgrade_a_called_off_start_left_running() {
    let app = scratch_dir("called-off-upgrade");
    signed_in(&app, "a", 1);
    let upgrading = signed_in(&app, "b", 2);
    let running = fixture(SyncPolicy::AllOnline);
    let held = running.script.hold_upgrade("b");
    running.manager.configure(app.to_path_buf()).await;
    held.reached.notified().await;

    let mut shutdown = Box::pin(running.manager.shutdown());
    tokio::select! {
        biased;
        () = &mut shutdown => panic!("the upgrade was left behind"),
        () = running.script.until_upgrading_account_ends() => {}
    }
    assert_held_up(&mut shutdown).await;

    assert!(matches!(upgrading.lock(), Err(AccountLockError::Held)));
    let other_process = fixture(SyncPolicy::ForegroundOnly);
    other_process.manager.configure(app.to_path_buf()).await;
    let issued = other_process.manager.issue(None);
    let refused = other_process.manager.switch_account(&issued, "b").await;
    assert!(refused.is_err(), "{refused:?}");
    assert_eq!(other_process.script.restores.load(Ordering::SeqCst), 0);

    held.released.notify_one();
    shutdown.await;

    let issued = other_process.manager.issue(None);
    let switched = other_process.manager.switch_account(&issued, "b").await;
    assert!(switched.is_ok(), "{switched:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_given_up_on_during_an_upgrade_goes_once_that_is_over() {
    let app = scratch_dir("remove-upgrading");
    signed_in(&app, "a", 1);
    let upgrading = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    let held = fixture.script.hold_upgrade("b");
    fixture.manager.configure(app.to_path_buf()).await;
    held.reached.notified().await;
    let marked = upgrading.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");

    let issued = fixture.manager.issue(None);
    let mut removal = Box::pin(fixture.manager.remove_account(&issued, "b"));
    tokio::select! {
        biased;
        removed = &mut removal => panic!("the upgrade was left behind: {removed:?}"),
        () = fixture.script.until_upgrading_account_ends() => {}
    }
    assert_held_up(&mut removal).await;

    assert!(upgrading.is_signed_in());
    assert!(matches!(upgrading.lock(), Err(AccountLockError::Held)));

    held.released.notify_one();
    let removed = removal.await;

    assert!(removed.is_ok(), "{removed:?}");
    assert!(!upgrading.is_signed_in());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_start_waiting_for_its_turn_can_be_called_off_by_the_move_ahead_of_it() {
    let app = scratch_dir("call-off-in-line");
    signed_in(&app, "a", 1);
    let waiting = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    let held = fixture.script.hold_restore("b");
    fixture.manager.configure(app.to_path_buf()).await;
    held.reached.notified().await;

    let moves = fixture.manager.moves.lock().await;
    held.released.notify_one();
    held.returning.notified().await;
    fixture.manager.call_off_background_start(&waiting).await;
    drop(moves);

    assert!(fixture.manager.account(&id("b")).is_none());
    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_an_account_behind_comes_up_and_leaves_once_it_caught_up() {
    let app = scratch_dir("catches-up");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    signed_in(&app, "c", 3);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.script.until_running("b").await;
    fixture.script.until_running("c").await;
    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 3);

    fixture.script.catch_up("a");
    fixture.script.catch_up("b");
    fixture.manager.background_start_finished(&b).await;

    assert!(fixture.manager.account(&id("b")).is_none());
    assert!(b.lock().is_ok());
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("a"));
    assert!(account_of(&fixture.manager, "a").is_running());
    assert!(account_of(&fixture.manager, "c").is_running());
    assert_eq!(fixture.script.live_tasks.load(Ordering::SeqCst), 2);
    assert_eq!(
        fixture.sink.app_events().last().map(String::as_str),
        Some(ACCOUNTS_CHANGED)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_the_card_keeps_the_unread_total_the_account_wound_down_with() {
    let app = scratch_dir("catches-up-card");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    let total = AccountUnreadData {
        unread_count: 7,
        unread_mentions_count: 2,
    };
    fixture
        .script
        .unread_at_the_end
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .insert("b".to_owned(), total);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.script.until_running("b").await;
    account_of(&fixture.manager, "b").publish_unread(AccountUnreadData {
        unread_count: 1,
        unread_mentions_count: 0,
    });

    fixture.script.catch_up("b");
    fixture.manager.background_start_finished(&b).await;

    assert!(fixture.manager.account(&id("b")).is_none());
    assert_eq!(b.card().unread, total);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_an_account_whose_list_grew_as_it_wound_down_catches_up_again() {
    let app = scratch_dir("catches-up-grew");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture
        .script
        .grown_lists
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .insert("b".to_owned());
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.script.until_running("b").await;

    fixture.script.catch_up("b");
    fixture.script.wound_down_early.notified().await;
    let issued = fixture.manager.issue(None);
    assert!(fixture.manager.switch_account(&issued, "a").await.is_ok());
    assert!(account_of(&fixture.manager, "b").is_running());

    fixture.script.catch_up("b");
    fixture.manager.background_start_finished(&b).await;
    assert!(fixture.manager.account(&id("b")).is_none());
    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_coming_back_does_not_start_an_account_that_is_still_coming_up() {
    let app = scratch_dir("catches-up-once");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    let held = fixture.script.hold_restore("b");
    fixture.manager.configure(app.to_path_buf()).await;
    held.reached.notified().await;

    fixture.manager.catch_up_behind().await;
    held.released.notify_one();
    fixture.script.until_running("b").await;
    fixture.script.catch_up("b");
    fixture.manager.background_start_finished(&b).await;

    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 2);
    assert!(fixture.manager.account(&id("b")).is_none());
    assert!(b.lock().is_ok());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_an_account_brought_to_the_front_while_catching_up_stays() {
    let app = scratch_dir("catches-up-in-front");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.script.until_running("b").await;
    let behind = account_of(&fixture.manager, "b");

    let issued = fixture.manager.issue(None);
    assert!(fixture.manager.switch_account(&issued, "b").await.is_ok());
    fixture.script.catch_up("b");
    fixture.manager.background_start_finished(&b).await;

    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("b"));
    assert!(Arc::ptr_eq(&behind, &account_of(&fixture.manager, "b")));
    assert!(behind.is_running());
    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_an_account_ended_while_catching_up_is_let_go_of() {
    let app = scratch_dir("catches-up-ended");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.script.until_running("b").await;

    let issued = fixture.manager.issue(None);
    assert!(fixture.manager.switch_account(&issued, "b").await.is_ok());
    let issued = fixture.manager.issue(None);
    assert!(fixture.manager.switch_account(&issued, "a").await.is_ok());
    fixture.manager.background_start_finished(&b).await;

    assert!(fixture.manager.account(&id("b")).is_none());
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("a"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn on_a_phone_coming_back_lets_the_accounts_behind_catch_up_again() {
    let app = scratch_dir("catches-up-again");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.script.until_running("b").await;

    fixture.manager.catch_up_behind().await;
    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 2);
    fixture.script.catch_up("b");
    fixture.manager.background_start_finished(&b).await;
    assert!(fixture.manager.account(&id("b")).is_none());

    fixture.manager.catch_up_behind().await;
    fixture.manager.background_start_finished(&b).await;

    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 3);
    assert!(fixture.manager.account(&id("b")).is_none());
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("a"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn with_all_accounts_online_one_that_caught_up_stays_and_coming_back_starts_nothing() {
    let app = scratch_dir("stays-online");
    signed_in(&app, "a", 1);
    let b = signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::AllOnline);
    fixture.script.catch_up("b");
    fixture.script.fail_restore("b", ErrorCode::Network);
    fixture.manager.configure(app.to_path_buf()).await;
    fixture.manager.background_start_finished(&b).await;
    fixture.script.allow_restore("b");

    fixture.manager.catch_up_behind().await;
    fixture.manager.background_start_finished(&b).await;
    assert_eq!(fixture.script.restores.load(Ordering::SeqCst), 2);

    let issued = fixture.manager.issue(None);
    assert!(fixture.manager.switch_account(&issued, "b").await.is_ok());
    let issued = fixture.manager.issue(None);
    assert!(fixture.manager.switch_account(&issued, "a").await.is_ok());
    assert!(account_of(&fixture.manager, "b").is_running());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_in_front_whose_session_ended_waits_for_a_sign_in_behind_the_next_one() {
    let app = scratch_dir("front-session-over");
    let ended = signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("a"));

    fixture.manager.session_over(&id("a")).await;

    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("b"));
    assert!(ended.has_session());
    assert!(ended.waits_for_sign_in(&ended.card()));
    let listed = fixture.manager.list_accounts().await.accounts;
    let waiting: Vec<(&str, bool)> = listed
        .iter()
        .map(|account| (account.id.as_str(), account.needs_sign_in))
        .collect();
    assert_eq!(waiting, [("a", true), ("b", false)]);
    let events = fixture.sink.app_events();
    assert!(
        events
            .iter()
            .any(|event| event.starts_with("account_switching") && event.contains("true")),
        "{events:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_deactivated_account_goes_also_when_its_session_was_seen_ending_first() {
    let app = scratch_dir("deactivated-after-session-over");
    let deactivated = signed_in(&app, "a", 1);
    signed_in(&app, "b", 2);
    let fixture = fixture(SyncPolicy::ForegroundOnly);
    fixture.manager.configure(app.to_path_buf()).await;
    let account = account_of(&fixture.manager, "a");

    fixture.manager.session_over(&id("a")).await;
    fixture.manager.account_deactivated(&account).await;

    assert!(!deactivated.path().exists());
    assert_eq!(foreground_of(&fixture.manager).as_deref(), Some("b"));
    let listed = fixture.manager.list_accounts().await.accounts;
    let ids: Vec<&str> = listed.iter().map(|account| account.id.as_str()).collect();
    assert_eq!(ids, ["b"]);
}
