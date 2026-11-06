//! The buttons of a message notification: replying to its room and marking it
//! as read.
//!
//! Android runs them on a background isolate, possibly in a process started
//! just for them, where the port-based commands do not exist, and Linux uses
//! the same entry point for there to be one way of doing this. As with pushes
//! (see [`super::push`]), the main client does the work when it runs the
//! notification's account, and otherwise a short-lived standalone client.
//!
//! A reply goes through the room's send queue either way, so the timeline
//! shows it like any other message, and one that could not be sent stays
//! there, to be retried or to show its failure.

use super::layout;
use super::legacy_layout;
use super::lifecycle::{running_session, with_standalone_client};
use super::push::{client_of_account, wait_on_runtime};
use super::registry::{self, Session};
use crate::client::account::read_receipt_privacy::read_receipt_type_in_settings_file;
use crate::ffi::runtime;
use matrix_sdk::{
    Room,
    room::Receipts,
    ruma::{
        EventId, OwnedEventId, OwnedRoomId, OwnedTransactionId, RoomId, TransactionId,
        api::client::receipt::create_receipt::v3::ReceiptType,
        events::{Mentions, room::message::RoomMessageEventContent},
    },
    send_queue::{LocalEcho, LocalEchoContent, RoomSendQueueUpdate, SendHandle},
};
use std::{
    path::Path,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::sync::broadcast::{Receiver, error::RecvError};

const STANDALONE_LOCK_HOLDER: &str = "notification-action";
/// How long the notification may wait to hear how the action went. Nothing
/// depends on the action finishing by then: a reply stays in the send queue,
/// whose stored requests the app sends once it runs again.
const ACTION_TIME_LIMIT: Duration = Duration::from_secs(25);

/// Mirrors `NotificationActionOutcome` in
/// `lib/services/notification_actions.dart`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub enum NotificationActionOutcome {
    Done = 0,
    /// The reply has not reached the homeserver, which the notification says.
    ReplyNotSent = 1,
}

/// What a button of the notification of `room_id` asks for.
pub struct NotificationAction<'a> {
    pub room_id: &'a str,
    /// The newest message the notification showed, read once this ran.
    pub read_up_to: Option<&'a str>,
    pub reply: Option<&'a str>,
}

impl NotificationAction<'_> {
    fn gave_up(&self) -> NotificationActionOutcome {
        if self.reply.is_some() {
            NotificationActionOutcome::ReplyNotSent
        } else {
            NotificationActionOutcome::Done
        }
    }
}

/// Runs `action`, blocking the calling thread, which must not be one of the
/// runtime's. `account_id` is the account the notification belongs to, as for
/// [`super::push::fetch_push_notification_blocking`].
pub fn perform_notification_action_blocking(
    data_dir: &str,
    account_id: Option<&str>,
    action: &NotificationAction<'_>,
) -> NotificationActionOutcome {
    let gave_up = action.gave_up();
    let Ok(room_id) = RoomId::parse(action.room_id) else {
        return gave_up;
    };
    let read_up_to = action.read_up_to.and_then(|id| EventId::parse(id).ok());
    let reply = action.reply.map(str::to_owned);

    let data_dir = Path::new(data_dir);
    // Held until the client is closed, its tokens written back included.
    let Ok(layout_hold) = layout::hold_layout(data_dir) else {
        return gave_up;
    };
    let Some(account) = legacy_layout::account_for_push(data_dir, account_id) else {
        return gave_up;
    };
    let receipt = read_receipt_type_in_settings_file(data_dir);
    let session = running_session();
    if client_of_account(&session, &account).is_some() {
        drop(layout_hold);
        return perform_in_process(session, room_id, read_up_to, reply, receipt, gave_up);
    }
    perform_standalone(
        account.path(),
        &room_id,
        read_up_to,
        reply,
        receipt,
        gave_up,
    )
}

fn perform_in_process(
    session: Arc<Session>,
    room_id: OwnedRoomId,
    read_up_to: Option<OwnedEventId>,
    reply: Option<String>,
    receipt: ReceiptType,
    gave_up: NotificationActionOutcome,
) -> NotificationActionOutcome {
    let Some(handle) = runtime::handle() else {
        return gave_up;
    };
    let perform = perform_in_session(session, room_id, read_up_to, reply, receipt, gave_up);
    wait_on_runtime(&handle, ACTION_TIME_LIMIT, perform).unwrap_or(gave_up)
}

/// Runs the action on the client of `session`, the notification's account,
/// whichever account is running by then. It ends with the session, as what
/// remains of it would be done by a client on its way out.
async fn perform_in_session(
    session: Arc<Session>,
    room_id: OwnedRoomId,
    read_up_to: Option<OwnedEventId>,
    reply: Option<String>,
    receipt: ReceiptType,
    gave_up: NotificationActionOutcome,
) -> NotificationActionOutcome {
    let Some(client) = session.client().cloned() else {
        return gave_up;
    };
    let perform = async move {
        let Some(room) = client.get_room(&room_id) else {
            return gave_up;
        };
        act_on_room(&room, read_up_to, reply, receipt, &Mutex::new(None)).await
    };
    registry::run_in(session, async move { registry::spawn(perform).await })
        .await
        .unwrap_or(gave_up)
}

fn perform_standalone(
    account_dir: &Path,
    room_id: &RoomId,
    read_up_to: Option<OwnedEventId>,
    reply: Option<String>,
    receipt: ReceiptType,
    gave_up: NotificationActionOutcome,
) -> NotificationActionOutcome {
    let Ok(rt) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return gave_up;
    };
    // Outlives the attempts of `with_standalone_client`, which starts over
    // with other tokens when the first ones turn out to be revoked: by then
    // the reply may be queued, and must not be queued twice.
    let queued = Mutex::new(None);
    let result = rt.block_on(with_standalone_client(
        account_dir,
        STANDALONE_LOCK_HOLDER,
        room_id,
        tokio::time::Instant::now() + ACTION_TIME_LIMIT,
        |client| {
            let (read_up_to, reply, receipt, queued) =
                (read_up_to.clone(), reply.clone(), receipt.clone(), &queued);
            async move {
                let room = client
                    .get_room(room_id)
                    .ok_or_else(|| "The room is not known".to_owned())?;
                Ok(act_on_room(&room, read_up_to, reply, receipt, queued).await)
            }
        },
    ));
    // The SDK leaves background tasks behind; do not wait for them.
    rt.shutdown_background();
    result.unwrap_or(gave_up)
}

async fn act_on_room(
    room: &Room,
    read_up_to: Option<OwnedEventId>,
    reply: Option<String>,
    receipt: ReceiptType,
    queued: &Mutex<Option<OwnedTransactionId>>,
) -> NotificationActionOutcome {
    if let Some(reply) = reply
        && !reply_through_send_queue(room, &reply, queued).await
    {
        return NotificationActionOutcome::ReplyNotSent;
    }
    if let Some(event_id) = read_up_to
        && let Err(error) = send_read_marks(room, event_id, receipt).await
    {
        eprintln!("meteor: marking a notification's room as read failed: {error}");
    }
    NotificationActionOutcome::Done
}

/// Goes through `room` rather than the timelines of the running session,
/// which may be another account's by now.
async fn send_read_marks(
    room: &Room,
    event_id: OwnedEventId,
    receipt: ReceiptType,
) -> matrix_sdk::Result<()> {
    let receipts = Receipts::new().fully_read_marker(event_id.clone());
    let receipts = if receipt == ReceiptType::ReadPrivate {
        receipts.private_read_receipt(event_id)
    } else {
        receipts.public_read_receipt(event_id)
    };
    room.send_multiple_receipts(receipts).await
}

/// Whether `body` reached the homeserver. `queued` remembers the transaction
/// of a reply already handed to the queue, by this client or an earlier one.
async fn reply_through_send_queue(
    room: &Room,
    body: &str,
    queued: &Mutex<Option<OwnedTransactionId>>,
) -> bool {
    let queue = room.send_queue();
    let Ok((_, mut updates)) = queue.subscribe().await else {
        return false;
    };
    let already_queued = queued
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone();
    let transaction_id = match already_queued {
        Some(transaction_id) => {
            room.client().send_queue().set_enabled(true).await;
            transaction_id
        }
        None => {
            let content = RoomMessageEventContent::text_plain(body).add_mentions(Mentions::new());
            let Ok(handle) = queue.send(content.into()).await else {
                return false;
            };
            let Some(transaction_id) = announced_transaction(&handle, &mut updates).await else {
                return false;
            };
            *queued
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(transaction_id.clone());
            transaction_id
        }
    };
    wait_for_send(room, &transaction_id, updates).await
}

/// The handle keeps its transaction to itself, but the queue announces every
/// new request along with a handle made at the same moment.
async fn announced_transaction(
    handle: &SendHandle,
    updates: &mut Receiver<RoomSendQueueUpdate>,
) -> Option<OwnedTransactionId> {
    loop {
        if let RoomSendQueueUpdate::NewLocalEvent(LocalEcho {
            transaction_id,
            content: LocalEchoContent::Event { send_handle, .. },
        }) = updates.recv().await.ok()?
            && send_handle.created_at == handle.created_at
        {
            return Some(transaction_id);
        }
    }
}

async fn wait_for_send(
    room: &Room,
    transaction_id: &TransactionId,
    mut updates: Receiver<RoomSendQueueUpdate>,
) -> bool {
    loop {
        match updates.recv().await {
            Ok(RoomSendQueueUpdate::SentEvent {
                transaction_id: sent,
                ..
            }) if sent == transaction_id => return true,
            Ok(RoomSendQueueUpdate::SendError {
                transaction_id: failed,
                ..
            }) if failed == transaction_id => return false,
            Ok(_) => {}
            // What was missed may be the answer, which the queue still knows:
            // a request that left it has been sent.
            Err(RecvError::Lagged(_)) => {
                let Ok((echoes, _)) = room.send_queue().subscribe().await else {
                    return false;
                };
                if !echoes
                    .iter()
                    .any(|echo| echo.transaction_id == transaction_id)
                {
                    return true;
                }
            }
            Err(RecvError::Closed) => return false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{
        NotificationAction, NotificationActionOutcome, perform_in_session,
        perform_notification_action_blocking, reply_through_send_queue, send_read_marks,
    };
    use crate::client::session::{
        layout::{self, AccountDir, SESSION_FILE},
        lifecycle::MAIN_SESSION_TESTS,
        registry,
    };
    use crate::client::testing::{
        homeserver::{ROOM_ID, Requests, Route, routed_client_with_room},
        scratch_dir,
    };
    use matrix_sdk::{
        Client, Room,
        ruma::{
            OwnedRoomId, RoomId, api::client::receipt::create_receipt::v3::ReceiptType, event_id,
            events::room::message::RoomMessageEventContent,
        },
    };
    use std::{
        sync::{Arc, Mutex},
        time::Duration,
    };

    fn room_id() -> OwnedRoomId {
        match RoomId::parse(ROOM_ID) {
            Ok(room_id) => room_id,
            Err(error) => panic!("{error}"),
        }
    }

    async fn room_answering_sends(status: &'static str, body: &'static str) -> (Room, Requests) {
        let (client, requests) =
            routed_client_with_room(Vec::new(), Vec::new(), Vec::new(), move |line| {
                line.contains("/send/m.room.message/").then(|| Route {
                    status,
                    body: body.to_owned(),
                    delay: Duration::ZERO,
                })
            })
            .await;
        let Some(room) = client.get_room(&room_id()) else {
            panic!("the room was not synced");
        };
        (room, requests)
    }

    #[tokio::test]
    async fn a_reply_goes_out_as_a_plain_message_and_reports_that_it_did() {
        let (room, requests) =
            room_answering_sends("200 OK", r#"{"event_id":"$reply:localhost"}"#).await;

        let sent = reply_through_send_queue(&room, "On my way", &Mutex::new(None)).await;

        assert!(sent);
        let body = requests.json_body("/send/m.room.message/");
        let body = body.unwrap_or_default();
        assert_eq!(body["msgtype"], "m.text");
        assert_eq!(body["body"], "On my way");
    }

    #[tokio::test]
    async fn a_refused_reply_is_reported_and_stays_in_the_queue_for_the_room_to_show() {
        let (room, _) = room_answering_sends(
            "403 Forbidden",
            r#"{"errcode":"M_FORBIDDEN","error":"nope"}"#,
        )
        .await;

        let sent = reply_through_send_queue(&room, "On my way", &Mutex::new(None)).await;

        assert!(!sent);
        let echoes = match room.send_queue().subscribe().await {
            Ok((echoes, _)) => echoes,
            Err(error) => panic!("{error}"),
        };
        assert_eq!(echoes.len(), 1);
    }

    #[tokio::test]
    async fn a_reply_queued_by_an_earlier_attempt_is_resumed_rather_than_queued_again() {
        let (room, requests) =
            room_answering_sends("200 OK", r#"{"event_id":"$reply:localhost"}"#).await;
        let queue = room.send_queue();
        queue.set_enabled(false);
        let content = RoomMessageEventContent::text_plain("Once");
        let queued = queue.send(content.into()).await;
        assert!(queued.is_ok(), "{queued:?}");
        let earlier = match queue.subscribe().await {
            Ok((echoes, _)) => echoes[0].transaction_id.clone(),
            Err(error) => panic!("{error}"),
        };

        let sent = reply_through_send_queue(&room, "Once", &Mutex::new(Some(earlier))).await;

        assert!(sent);
        let sends = requests
            .beyond_sync()
            .iter()
            .filter(|line| line.contains("/send/m.room.message/"))
            .count();
        assert_eq!(sends, 1);
    }

    #[tokio::test]
    async fn the_private_receipt_setting_keeps_the_receipt_private() {
        let (client, requests) =
            routed_client_with_room(Vec::new(), Vec::new(), Vec::new(), |line| {
                line.contains("/read_markers")
                    .then(|| Route::ok(serde_json::json!({})))
            })
            .await;
        let Some(room) = client.get_room(&room_id()) else {
            panic!("the room was not synced");
        };
        let event_id = event_id!("$seen:localhost").to_owned();

        let sent = send_read_marks(&room, event_id, ReceiptType::ReadPrivate).await;

        assert!(sent.is_ok(), "{sent:?}");
        let body = requests.json_body("/read_markers").unwrap_or_default();
        assert_eq!(body["m.fully_read"], "$seen:localhost");
        assert_eq!(body["m.read.private"], "$seen:localhost");
        assert!(body.get("m.read").is_none());
    }

    async fn client_answering_read_marks() -> (Arc<Client>, Requests) {
        let (client, requests) =
            routed_client_with_room(Vec::new(), Vec::new(), Vec::new(), |line| {
                line.contains("/read_markers")
                    .then(|| Route::ok(serde_json::json!({})))
            })
            .await;
        (Arc::new(client), requests)
    }

    fn read_marks_sent(requests: &Requests) -> usize {
        requests
            .beyond_sync()
            .iter()
            .filter(|line| line.contains("/read_markers"))
            .count()
    }

    #[tokio::test]
    async fn the_read_marks_of_an_action_go_to_its_account_after_a_switch() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (notified, notified_requests) = client_answering_read_marks().await;
        let (switched_to, switched_to_requests) = client_answering_read_marks().await;
        let (_, session) = registry::replace(Some(notified), None);
        registry::replace(Some(switched_to), None);

        let outcome = perform_in_session(
            session,
            room_id(),
            Some(event_id!("$seen:localhost").to_owned()),
            None,
            ReceiptType::Read,
            NotificationActionOutcome::Done,
        )
        .await;
        registry::replace(None, None);

        assert_eq!(outcome, NotificationActionOutcome::Done);
        assert_eq!(read_marks_sent(&notified_requests), 1);
        assert_eq!(read_marks_sent(&switched_to_requests), 0);
    }

    #[tokio::test]
    async fn an_action_whose_session_ended_is_refused() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, requests) = client_answering_read_marks().await;
        let (_, session) = registry::replace(Some(client), None);
        registry::replace(None, None);
        session.end_spawned_tasks().await;

        let outcome = perform_in_session(
            session,
            room_id(),
            Some(event_id!("$seen:localhost").to_owned()),
            None,
            ReceiptType::Read,
            NotificationActionOutcome::ReplyNotSent,
        )
        .await;

        assert_eq!(outcome, NotificationActionOutcome::ReplyNotSent);
        assert_eq!(read_marks_sent(&requests), 0);
    }

    #[tokio::test]
    async fn an_action_for_an_account_that_is_gone_gives_up_on_the_reply() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let app = scratch_dir("notification-action");
        let account = AccountDir::at(layout::accounts_dir(&app).join("here"));
        let stored = std::fs::create_dir_all(account.path())
            .and_then(|()| std::fs::write(account.path().join(SESSION_FILE), "{}"));
        assert!(stored.is_ok(), "{stored:?}");
        let data_dir = app.to_string_lossy();

        let reply = NotificationAction {
            room_id: ROOM_ID,
            read_up_to: None,
            reply: Some("Hello"),
        };
        let read = NotificationAction {
            room_id: ROOM_ID,
            read_up_to: Some("$seen:localhost"),
            reply: None,
        };

        assert_eq!(
            perform_notification_action_blocking(&data_dir, Some("gone"), &reply),
            NotificationActionOutcome::ReplyNotSent,
        );
        assert_eq!(
            perform_notification_action_blocking(&data_dir, Some("gone"), &read),
            NotificationActionOutcome::Done,
        );
    }

    #[test]
    fn a_malformed_room_id_gives_up_on_the_reply() {
        let action = NotificationAction {
            room_id: "not a room",
            read_up_to: None,
            reply: Some("Hello"),
        };
        assert_eq!(
            perform_notification_action_blocking("/nonexistent", None, &action),
            NotificationActionOutcome::ReplyNotSent,
        );
    }
}
