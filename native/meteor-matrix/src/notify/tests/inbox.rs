//! Buttons pressed while the account can't take them: what was asked for waits
//! in the inbox for whoever gets the account, and goes out once.

use super::*;
use crate::notify::{
    ActionEntry,
    inbox::{save, take_in_all},
};
use ruma::{OwnedEventId, owned_event_id};

impl Stopped {
    async fn press(&self, reply: Option<&str>, read_up_to: Option<&str>) -> ActionOutcome {
        let reply = reply.map(str::to_owned);
        let cancel = CancellationToken::new();
        perform_action(self.scope(), ROOM, read_up_to, reply, cancel, &|_| None).await
    }

    fn waiting_presses(&self) -> usize {
        presses_in(&self.account)
    }

    /// The app starting again, with the account of the inbox in front.
    async fn app_starts(self) -> App {
        let ender = SessionEnder::default();
        let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
        App::on(self.server, self.dir, runtime, ender).await
    }
}

fn presses_in(account: &AccountDir) -> usize {
    let found = std::fs::read_dir(account.path().join("notification-actions"));
    found.map_or(0, Iterator::count)
}

fn sent_with_body(server: &TestServer, body: &str) -> usize {
    let state = server.state();
    let events = state.room_events.iter();
    events.filter(|event| event.content["body"] == body).count()
}

async fn until_sent(server: &TestServer, body: &str) {
    while sent_with_body(server, body) == 0 {
        tokio::task::yield_now().await;
    }
}

async fn until_marked_read(server: &TestServer) {
    while read_marker_requests(server).is_empty() {
        tokio::task::yield_now().await;
    }
}

async fn until_taken_in(account: &AccountDir) {
    while presses_in(account) > 0 {
        tokio::task::yield_now().await;
    }
}

fn entry(reply: &str) -> ActionEntry {
    ActionEntry::new(room_id(), Some(reply.to_owned()), None)
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn before_the_app_first_stores_its_state_presses_wait_for_it() {
    let gone = stopped_in_room("notify-inbox-unstored").await;
    gone.remove_state_database();

    assert_eq!(gone.press(Some("hi"), None).await, ActionOutcome::Deferred);
    assert_eq!(gone.press(None, Some(EVENT)).await, ActionOutcome::Deferred);

    assert_eq!(gone.waiting_presses(), 2);
    assert!(read_marker_requests(&gone.server).is_empty());
    assert_eq!(sent_with_body(&gone.server, "hi"), 0);
    assert!(!gone.state_database().exists());
}

fn schema_version(database: &Path) -> Option<u32> {
    let connection =
        rusqlite::Connection::open_with_flags(database, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY);
    let version = connection.and_then(|connection| {
        connection.pragma_query_value(None, "user_version", |row| row.get(0))
    });
    version.ok()
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_reply_on_a_state_database_of_a_prerelease_build_waits_for_the_app() {
    let gone = stopped_in_room("notify-inbox-prerelease").await;
    let database = gone.state_database();
    let aged = rusqlite::Connection::open(&database)
        .and_then(|connection| connection.pragma_update(None, "user_version", 12));
    assert!(aged.is_ok(), "{aged:?}");
    let before = std::fs::read(&database).ok();

    assert_eq!(gone.press(Some("hi"), None).await, ActionOutcome::Deferred);

    assert_eq!(gone.waiting_presses(), 1);
    assert_eq!(sent_with_body(&gone.server, "hi"), 0);
    assert_eq!(schema_version(&database), Some(12));
    assert_eq!(std::fs::read(&database).ok(), before);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn an_account_open_elsewhere_gets_the_presses_when_it_next_runs() {
    let gone = stopped_in_room("notify-inbox-elsewhere").await;
    let lock = gone.account.lock();
    assert!(lock.is_ok());

    assert_eq!(gone.press(Some("hi"), None).await, ActionOutcome::Deferred);
    assert_eq!(gone.press(None, Some(EVENT)).await, ActionOutcome::Deferred);
    assert_eq!(gone.waiting_presses(), 2);
    assert_eq!(sent_with_body(&gone.server, "hi"), 0);
    drop(lock);

    let dir = gone.account.clone();
    let app = gone.app_starts().await;
    until_sent(&app.server, "hi").await;
    until_marked_read(&app.server).await;
    until_taken_in(&dir).await;

    assert_eq!(sent_with_body(&app.server, "hi"), 1);
    app.stop().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_owner_of_the_account_takes_in_what_another_process_saved() {
    let (app, account) = app_in_room("notify-inbox-owner", Vec::new()).await;

    assert!(save(account.dir(), &entry("from outside")).is_ok());
    let room = room_with(vec![message("$next", BOB, "anything")]);
    app.sync_rooms(json!({ ROOM: room })).await;

    until_sent(&app.server, "from outside").await;
    until_taken_in(account.dir()).await;
    drop(account);
    app.stop().await;
}

/// What a crash leaves between handing a press on and removing it, seen from
/// both sides of the message going out.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_press_taken_in_twice_is_sent_once() {
    let (app, account) = app_in_room("notify-inbox-once", Vec::new()).await;
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let press = entry("just once");

    for _ in 0..2 {
        assert!(save(account.dir(), &press).is_ok());
    }
    take_in_all(&account, &session).await;
    until_sent(&app.server, "just once").await;
    assert!(save(account.dir(), &press).is_ok());
    assert!(save(account.dir(), &entry("what comes after")).is_ok());
    take_in_all(&account, &session).await;
    until_sent(&app.server, "what comes after").await;

    assert_eq!(sent_with_body(&app.server, "just once"), 1);
    drop(session);
    drop(account);
    app.stop().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_reply_the_server_can_not_be_reached_for_goes_out_later() {
    let gone = stopped_in_room("notify-inbox-offline").await;
    let cut_off = Route::hang_up();
    gone.server
        .state()
        .outages
        .push(("/send/".to_owned(), cut_off));

    assert_eq!(
        gone.press(Some("later"), None).await,
        ActionOutcome::Deferred
    );

    gone.server.state().outages.clear();
    let app = gone.app_starts().await;
    until_sent(&app.server, "later").await;
    app.stop().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_platform_ending_a_press_leaves_the_reply_to_the_queue() {
    let gone = stopped_in_room("notify-inbox-cancel").await;
    let sending = gone.server.requests.hold("/send/");
    let cancel = CancellationToken::new();
    let (scope, stop) = (gone.scope(), cancel.clone());
    let pressed = tokio::spawn(async move {
        let reply = Some("cut short".to_owned());
        perform_action(scope, ROOM, None, reply, stop, &|_| None).await
    });
    sending.until_arrived().await;

    cancel.cancel();

    let outcome = pressed.await;
    assert!(
        matches!(outcome, Ok(ActionOutcome::Deferred)),
        "{outcome:?}"
    );
    sending.release();
    let app = gone.app_starts().await;
    until_sent(&app.server, "cut short").await;
    assert_eq!(sent_with_body(&app.server, "cut short"), 1);
    app.stop().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_reply_to_a_room_of_the_past_is_not_sent_and_not_kept() {
    let gone = stopped_in_room("notify-inbox-refused").await;
    let scope = gone.scope();
    let reply = Some("anyone?".to_owned());
    let cancel = CancellationToken::new();

    let outcome = perform_action(scope, "!gone:localhost", None, reply, cancel, &|_| None).await;

    assert_eq!(outcome, ActionOutcome::ReplyNotSent);
    assert_eq!(gone.waiting_presses(), 0);
}

fn pending_position(read: Option<meteor_store::PendingReadRow>) -> Option<OwnedEventId> {
    read.and_then(|read| read.event_id)
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn an_older_press_leaves_a_newer_read_as_it_is() {
    let (app, account) = app_in_room(
        "notify-inbox-read-order",
        vec![message("$older", BOB, "one"), message(EVENT, BOB, "two")],
    )
    .await;
    let dir = account.dir().clone();
    drop(account);
    let (server, app_dir) = app.stop().await;
    let gone = Stopped {
        server,
        dir: app_dir,
        account: dir,
    };
    let refusal = Route::with_status("403 Forbidden", json!({ "errcode": "M_FORBIDDEN" }));
    gone.server
        .state()
        .outages
        .push(("/read_markers".to_owned(), refusal));

    assert_eq!(gone.press(None, Some(EVENT)).await, ActionOutcome::Done);
    assert_eq!(gone.press(None, Some("$older")).await, ActionOutcome::Done);

    let position = pending_position(pending_read_of(&gone).await);
    assert_eq!(position, Some(owned_event_id!("$pushed")));
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_reply_in_an_encrypted_room_goes_out_encrypted() {
    let app = App::start("notify-inbox-encrypted").await;
    let account = app.login("alice").await;
    if let Some(session) = account.session() {
        session.sync.encryption_set_up_tried().await;
    }
    let room = encrypted_room(vec![message(EVENT, BOB, "psst")]);
    app.sync_rooms(json!({ ROOM: room })).await;
    let dir = account.dir().clone();
    drop(account);
    let (server, app_dir) = app.stop().await;
    let gone = Stopped {
        server,
        dir: app_dir,
        account: dir,
    };

    assert_eq!(
        gone.press(Some("sealed reply"), None).await,
        ActionOutcome::Done
    );

    let state = gone.server.state();
    let sent = state.room_events.last();
    assert!(
        sent.is_some_and(|event| event.event_type == "m.room.encrypted"),
        "{sent:?}"
    );
    assert_eq!(state.room_events.len(), 1);
}
