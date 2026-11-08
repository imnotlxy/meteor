//! The entry points of `meteor-headless`, the client without a user interface
//! described in `native/headless/PROTOCOL.md`. It gets what Dart gets: commands
//! run through the same dispatcher, and events reach a [`Listener`] at the
//! point where they would be posted to the Dart port.

use super::{
    accounts::{manager, sync_on_request},
    issued_command, runtime,
};
use futures_util::future::BoxFuture;
use meteor_dto::AccountId;
use meteor_matrix::{
    crypto::Security,
    notify::{ActionOutcome, Resolving},
    runtime::SyncControl,
};
use meteor_net::RetryWatch;
use ruma::RoomId;
use std::{sync::Arc, time::Duration};
use tokio::runtime::Handle;
use tokio_util::sync::CancellationToken;

pub use super::runtime::CommandOutput;
pub use meteor_dto::{ErrorCode, HubError};

/// Takes the place of the Dart port.
pub trait Listener: Send + Sync + 'static {
    fn event(&self, name: &str, json: String, account: Option<String>);

    /// Resolves once the listener can take more events.
    fn room(&self) -> BoxFuture<'static, ()>;
}

/// A timeline as the app would read it through `meteor_timeline_snapshot`.
pub struct TimelineView {
    pub revision: u64,
    pub read_marker_index: Option<usize>,
    /// The JSON of each `ChatMessageData`, oldest first.
    pub items: Vec<Vec<u8>>,
    /// Whether a download of missing keys or a decryption retry is running
    /// for this timeline, so that an undecryptable message may still change.
    pub decrypting: bool,
}

/// Starts the runtime, once per process. `None` if that failed.
pub fn start(listener: Arc<dyn Listener>) -> Option<Handle> {
    sync_on_request();
    runtime::start_with_listener(listener)
}

/// Issues a command now, as `meteor_account_command` does.
pub fn command(
    account: Option<String>,
    name: String,
    args: String,
    payload: Vec<u8>,
) -> impl Future<Output = Result<CommandOutput, HubError>> + Send + 'static {
    // Unlike Dart, which always names the account it means.
    let in_front = || manager().foreground().map(|account| account.id().clone());
    let account = account.map(AccountId::new).or_else(in_front);
    issued_command(
        manager(),
        account,
        name,
        args,
        payload,
        RetryWatch::default(),
    )
}

pub fn timeline_snapshot(
    account: Option<String>,
    timeline_key: &str,
) -> Result<Option<TimelineView>, HubError> {
    let issued = manager().issue(account.map(AccountId::new).as_ref());
    let account = issued.account()?;
    let snapshot = account.timelines().current(timeline_key);
    let room_of_key = timeline_key
        .split('|')
        .next()
        .and_then(|room| RoomId::parse(room).ok());
    let decrypting = account.session().is_some_and(|session| {
        room_of_key.is_some_and(|room_id| session.timelines.is_decrypting(&room_id))
    });
    Ok(snapshot.map(|snapshot| TimelineView {
        revision: snapshot.revision,
        read_marker_index: snapshot.read_marker_index,
        items: snapshot
            .items
            .iter()
            .map(|item| item.encoded.clone())
            .collect(),
        decrypting,
    }))
}

/// The JSON of each `RoomSummaryData` in the account's room list, in the
/// order of the room IDs, as the app reads it through
/// `meteor_room_list_snapshot`; none while the account has no session.
pub fn room_list(account: Option<String>) -> Result<Vec<Arc<[u8]>>, HubError> {
    let issued = manager().issue(account.map(AccountId::new).as_ref());
    let rows = issued
        .account()?
        .session()
        .map(|session| session.rooms.snapshot().rows)
        .unwrap_or_default();
    Ok(rows.iter().map(|row| row.encoded.clone()).collect())
}

/// The account's access token. Never log it.
pub fn access_token(account: Option<String>) -> Result<String, HubError> {
    let issued = manager().issue(account.map(AccountId::new).as_ref());
    issued
        .account()?
        .session()
        .and_then(|session| session.net.access_token())
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

fn sync_control(account: Option<String>) -> Result<Arc<SyncControl>, HubError> {
    let issued = manager().issue(account.map(AccountId::new).as_ref());
    issued
        .account()?
        .session()
        .map(|session| session.sync.clone())
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

/// Connects the account, which nothing else does in this process.
pub fn start_sync(account: Option<String>) -> Result<(), HubError> {
    sync_control(account)?.start_syncing();
    Ok(())
}

/// Returns once the account is no longer connected.
pub async fn stop_sync(account: Option<String>) -> Result<(), HubError> {
    sync_control(account)?.stop_syncing().await;
    Ok(())
}

fn security(account: Option<String>) -> Result<Arc<Security>, HubError> {
    let issued = manager().issue(account.map(AccountId::new).as_ref());
    issued
        .account()?
        .session()
        .map(|session| session.security.clone())
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

/// Makes a key backup without secret storage, which no command of the app
/// does, so that nothing but this device holds its key.
pub async fn create_key_backup(account: Option<String>) -> Result<(), HubError> {
    security(account)?
        .create_backup()
        .await
        .map_err(|error| error.to_hub("Creating the key backup failed"))
}

/// Returns once every room key the device holds is in the backup.
pub async fn upload_room_keys(account: Option<String>) -> Result<(), HubError> {
    security(account)?
        .upload_room_keys()
        .await
        .map_err(|error| error.to_hub("Uploading room keys failed"))
}

/// Fetches the room's keys from the backup, and tells how many this device
/// did not have. `None` means that it has no access to a backup.
pub async fn download_room_keys(
    account: Option<String>,
    room_id: &str,
) -> Result<Option<usize>, HubError> {
    security(account)?
        .download_room_keys(room_id)
        .await
        .map_err(|error| error.to_hub("Downloading room keys failed"))
}

/// Returns once another device has asked this one for the backup key.
pub async fn wait_for_backup_key_request(account: Option<String>) -> Result<(), HubError> {
    security(account)?.backup_key_requested().await;
    Ok(())
}

/// Returns once others can find the device the foreground account just
/// logged in as, without any sync.
pub async fn device_published() -> Result<(), HubError> {
    sync_control(None)?.encryption_set_up_tried().await;
    Ok(())
}

/// How long a notification service extension gets from its platform, which
/// this process stands in for: nothing else ends the wait for a key.
const PLATFORM_WINDOW: Duration = Duration::from_secs(20);

/// The JSON of a `PushNotificationData`, `None` if the push could not be
/// resolved. Goes through the two steps of an extension: blocks like
/// `meteor_fetch_notification` with the wait for the key, until the window of
/// the platform is over.
pub fn fetch_notification(
    data_dir: &str,
    account: Option<&str>,
    room_id: &str,
    event_id: &str,
) -> Result<Option<String>, HubError> {
    let fetch = |resolving| {
        super::commands::fetch_notification(data_dir, account, room_id, event_id, resolving)
    };
    let first = fetch(Resolving::default());
    if !first.as_deref().is_some_and(awaits_key) {
        return Ok(first);
    }
    let cancel = CancellationToken::new();
    let platform = cancel.clone();
    std::thread::spawn(move || {
        std::thread::sleep(PLATFORM_WINDOW);
        platform.cancel();
    });
    let second = fetch(Resolving {
        waits_for_key: true,
        cancel,
    });
    Ok(second.or(first))
}

fn awaits_key(notification: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(notification)
        .is_ok_and(|notification| notification["awaitingKey"] == true)
}

/// Whether the reply was sent. Blocks like `meteor_notification_action`.
pub fn notification_action(
    data_dir: &str,
    account: Option<&str>,
    room_id: &str,
    read_up_to: Option<&str>,
    reply: Option<&str>,
) -> Result<bool, HubError> {
    let cancel = CancellationToken::new();
    let outcome =
        super::commands::notification_action(data_dir, account, room_id, read_up_to, reply, cancel);
    Ok(reply.is_some() && outcome == ActionOutcome::Done)
}

/// Stops every account without signing anything out.
pub async fn shutdown() {
    manager().shutdown().await;
}

#[cfg(test)]
mod tests {
    use super::{Listener, start};
    use crate::ffi::events::DartEvents;
    use crate::ffi::runtime::posted_events_for_tests;
    use futures_util::FutureExt;
    use futures_util::future::BoxFuture;
    use meteor_dto::AccountId;
    use meteor_matrix::accounts::{AccountEvent, AppEvent, EventSink};
    use serde_json::{Value, json};
    use std::sync::{Arc, Mutex, PoisonError};
    use tokio::sync::watch;

    type Heard = Vec<(String, Option<String>, Value)>;

    struct Recorder {
        heard: Mutex<Heard>,
        has_room: watch::Sender<bool>,
    }

    impl Listener for Recorder {
        fn event(&self, name: &str, json: String, account: Option<String>) {
            let data = serde_json::from_str(&json).unwrap_or(Value::Null);
            self.heard
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .push((name.to_owned(), account, data));
        }

        fn room(&self) -> BoxFuture<'static, ()> {
            let mut has_room = self.has_room.subscribe();
            Box::pin(async move {
                let _ = has_room.wait_for(|room| *room).await;
            })
        }
    }

    #[test]
    fn the_listener_hears_what_the_dart_port_would_be_sent_and_the_sink_its_room() {
        let recorder = Arc::new(Recorder {
            heard: Mutex::default(),
            has_room: watch::Sender::new(false),
        });
        assert!(start(recorder.clone()).is_some());

        let account = AccountId::new("k3j9");
        DartEvents.emit(
            &account,
            AccountEvent::RoomDetailsChanged("!r:x".to_owned()),
        );
        DartEvents.emit_app(AppEvent::SessionRestored(true));

        let heard = recorder
            .heard
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        assert_eq!(
            heard,
            [
                (
                    "room_details_changed".to_owned(),
                    Some("k3j9".to_owned()),
                    json!("!r:x"),
                ),
                ("session_restored".to_owned(), None, json!(true)),
            ],
        );
        assert_eq!(
            posted_events_for_tests("room_details_changed"),
            [(Some("k3j9".to_owned()), json!("!r:x"))],
        );

        assert!(DartEvents.room_for_events().now_or_never().is_none());
        recorder.has_room.send_replace(true);
        assert!(DartEvents.room_for_events().now_or_never().is_some());
    }
}
