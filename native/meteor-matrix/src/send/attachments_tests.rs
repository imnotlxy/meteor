//! Attachments at work in a running account: what reaches the media repository
//! and the room, and what becomes of them when the user or the server steps in.

use super::super::{
    RoomMessages, SendOutcome, SendUpdate,
    queue::{UPDATE_BACKLOG, settled_outcome},
    request::{QueuedRequest, unsent_attachment},
    send_tests::{Chat, ROOM, forbidden, read_as, room, target, text},
};
use crate::{
    crypto::pause,
    media::{AttachmentBytes, FileAttachment, ImageAttachment, VoiceAttachment},
    runtime::{Session, testing::state_event},
};
use image::{ImageFormat, Rgb, RgbImage};
use matrix_sdk_crypto::{AttachmentDecryptor, MediaEncryptionInfo};
use meteor_dto::{TransferData, TransferFailure, TransferPhase};
use meteor_store::{SendKind, SendRow, SendStage};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedTransactionId, TransactionId, events::room::EncryptedFile,
};
use serde_json::{Value, json};
use std::{
    fs::File,
    io::{Cursor, Read},
    path::{Path, PathBuf},
};

fn write(path: &Path, bytes: &[u8]) {
    if let Err(error) = std::fs::write(path, bytes) {
        panic!("{path:?}: {error}");
    }
}

fn picked(chat: &Chat, bytes: &[u8]) -> FileAttachment {
    let path = chat.app.dir.join("picked");
    write(&path, bytes);
    FileAttachment {
        file_name: "report.txt".to_owned(),
        mime_type: "text/plain".to_owned(),
        path,
        size: bytes.len() as u64,
        caption: None,
        is_temporary: false,
    }
}

fn large_file(chat: &Chat) -> FileAttachment {
    const LARGE: u64 = 32 << 20;
    let path = chat.app.dir.join("large");
    let created = File::create(&path).and_then(|file| file.set_len(LARGE));
    assert!(created.is_ok(), "{created:?}");
    FileAttachment {
        file_name: "large.bin".to_owned(),
        mime_type: "application/octet-stream".to_owned(),
        path,
        size: LARGE,
        caption: None,
        is_temporary: false,
    }
}

fn png() -> Vec<u8> {
    let picture = RgbImage::from_pixel(2, 2, Rgb([200, 30, 30]));
    let mut bytes = Cursor::new(Vec::new());
    assert!(picture.write_to(&mut bytes, ImageFormat::Png).is_ok());
    bytes.into_inner()
}

fn image_attachment(spoiler: Option<Option<String>>) -> ImageAttachment {
    ImageAttachment {
        file_name: "dot.png".to_owned(),
        mime_type: "image/png".to_owned(),
        width: 2,
        height: 2,
        caption: None,
        send_original: true,
        spoiler,
    }
}

async fn queued(chat: &Chat, file: FileAttachment) -> OwnedTransactionId {
    match chat.messages.send_file(&target(), file, None).await {
        Ok(transaction) => transaction,
        Err(error) => panic!("{error:?}"),
    }
}

/// A row can settle before this gets to listen, and nothing tells of that a
/// second time, so what the row says goes first.
async fn until_settled(session: &Session, transaction: &TransactionId) -> SendOutcome {
    let mut updates = session.send.subscribe();
    let read = transaction.to_owned();
    let row = session.store.read(move |tx| tx.queued_send(&read)).await;
    let row = match row {
        Ok(Some(row)) => row,
        Ok(None) => return SendOutcome::Gone,
        Err(error) => panic!("{error}"),
    };
    match settled_outcome(&row) {
        Ok(Some(outcome)) => return outcome,
        Ok(None) => {}
        Err(error) => panic!("{error}"),
    }
    match session.send.outcome(&mut updates, transaction).await {
        Ok(outcome) => outcome,
        Err(error) => panic!("{error}"),
    }
}

fn transfer_id(transaction: &TransactionId) -> String {
    format!("upload:{transaction}")
}

fn transfer(session: &Session, transaction: &TransactionId) -> TransferData {
    let id = transfer_id(transaction);
    let found = session
        .media
        .transfers()
        .into_iter()
        .find(|data| data.id == id);
    match found {
        Some(data) => data,
        None => panic!("no transfer {id}"),
    }
}

/// Waits for the phase to show in the account's events, where the app sees it.
async fn until_phase(chat: &Chat, transaction: &TransactionId, phase: TransferPhase) {
    let id = transfer_id(transaction);
    let session = chat.session.clone();
    chat.app
        .heard
        .until(move |_| {
            let transfers = session.media.transfers();
            transfers
                .iter()
                .any(|data| data.id == id && data.phase == phase)
        })
        .await;
}

fn outbox(chat: &Chat) -> Vec<PathBuf> {
    let root = find_outbox(chat.app.dir.as_ref());
    let entries = root.and_then(|root| std::fs::read_dir(root).ok());
    let folders = entries.into_iter().flatten().flatten();
    folders.map(|entry| entry.path()).collect()
}

fn find_outbox(folder: &Path) -> Option<PathBuf> {
    let entries = std::fs::read_dir(folder).ok()?;
    entries
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.is_dir())
        .find_map(|path| {
            if path.ends_with("media/outbox") {
                return Some(path);
            }
            find_outbox(&path)
        })
}

fn messages_of(chat: &Chat) -> Vec<Value> {
    let events = chat.events();
    let sent = events
        .into_iter()
        .filter(|event| event.event_type == "m.room.message");
    sent.map(|event| event.content).collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_file_reaches_the_room_with_the_address_the_server_gave_it() {
    let chat = Chat::in_room("attach-plain", false).await;

    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    let outcome = until_settled(&chat.session, &transaction).await;

    assert!(matches!(outcome, SendOutcome::Sent(_)), "{outcome:?}");
    assert_eq!(chat.app.server.state().uploads, [b"the report".to_vec()]);
    let sent = messages_of(&chat);
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["url"], "mxc://localhost/upload1");
    assert_eq!(sent[0]["msgtype"], "m.file");
    assert_eq!(sent[0]["info"]["size"], 10);
    until_phase(&chat, &transaction, TransferPhase::Completed).await;
    assert!(outbox(&chat).is_empty(), "{:?}", outbox(&chat));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_another_device_receives_opens_the_file_in_an_encrypted_room() {
    let chat = Chat::in_room("attach-encrypted", true).await;
    let bob = chat.bob().await;

    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    let outcome = until_settled(&chat.session, &transaction).await;
    assert!(matches!(outcome, SendOutcome::Sent(_)), "{outcome:?}");

    let events = chat.events();
    assert_eq!(events[0].event_type, "m.room.encrypted");
    let content = read_as(&bob, &events[0]).await;
    let content = &content["content"];
    assert!(content.get("url").is_none_or(Value::is_null), "{content}");
    let file: EncryptedFile = match serde_json::from_value(content["file"].clone()) {
        Ok(file) => file,
        Err(error) => panic!("{error}: {content}"),
    };
    let ciphertext = chat.app.server.state().uploads[0].clone();
    assert_ne!(ciphertext, b"the report");
    let mut reader = &ciphertext[..];
    let info = MediaEncryptionInfo::from(file);
    let mut plain = Vec::new();
    let opened = AttachmentDecryptor::new(&mut reader, info);
    let read = opened.map(|mut decryptor| decryptor.read_to_end(&mut plain));
    assert!(matches!(read, Ok(Ok(10))));
    assert_eq!(plain, b"the report");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_spoiler_keeps_its_keys_all_the_way_to_the_room() {
    let chat = Chat::in_room("attach-spoiler", false).await;
    let attachment = image_attachment(Some(Some("birds".to_owned())));

    let queued = chat
        .messages
        .send_image(&target(), attachment, AttachmentBytes::Memory(png()), None)
        .await;
    let Ok(transaction) = queued else {
        panic!("{queued:?}");
    };
    until_settled(&chat.session, &transaction).await;

    let sent = messages_of(&chat);
    assert_eq!(sent[0]["msgtype"], "m.image");
    assert_eq!(sent[0]["page.codeberg.everypizza.msc4193.spoiler"], true);
    assert_eq!(
        sent[0]["page.codeberg.everypizza.msc4193.spoiler.reason"],
        "birds"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_voice_message_is_sent_after_its_recording_is_deleted() {
    let chat = Chat::in_room("attach-voice", false).await;
    let recording = chat.app.dir.join("recording.ogg");
    write(&recording, b"sound");
    let voice = VoiceAttachment {
        file_name: "recording.ogg".to_owned(),
        mime_type: "audio/ogg".to_owned(),
        path: recording.clone(),
        duration_millis: 1000,
    };
    let held = chat.app.server.requests.hold("/media/v3/upload");

    let queued = chat.messages.send_voice(&target(), voice, None).await;
    let Ok(transaction) = queued else {
        panic!("{queued:?}");
    };
    assert!(std::fs::remove_file(&recording).is_ok());
    held.until_arrived().await;
    held.release();
    until_settled(&chat.session, &transaction).await;

    assert_eq!(chat.app.server.state().uploads, [b"sound".to_vec()]);
    assert_eq!(messages_of(&chat)[0]["org.matrix.msc3245.voice"], json!({}));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_small_file_keeps_its_place_among_the_messages() {
    let chat = Chat::in_room("attach-order", false).await;
    let held = chat.app.server.requests.hold("/media/v3/upload");

    queued(&chat, picked(&chat, b"the report")).await;
    let after = chat
        .messages
        .send_text(&target(), text("about the report"), None)
        .await;
    let Ok(after) = after else {
        panic!("{after:?}");
    };
    held.until_arrived().await;
    assert!(messages_of(&chat).is_empty());
    held.release();
    until_settled(&chat.session, &after).await;

    let sent = messages_of(&chat);
    assert_eq!(sent[0]["body"], "report.txt");
    assert_eq!(sent[1]["body"], "about the report");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_large_file_holds_up_nothing_behind_it() {
    let chat = Chat::in_room("attach-large", false).await;
    let held = chat.app.server.requests.hold("/media/v3/upload");

    let transaction = queued(&chat, large_file(&chat)).await;
    held.until_arrived().await;
    chat.sent("meanwhile").await;

    let sent = messages_of(&chat);
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["body"], "meanwhile");

    held.release();
    until_settled(&chat.session, &transaction).await;
    let sent = messages_of(&chat);
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[1]["msgtype"], "m.file");
    assert_eq!(sent[1]["filename"], "large.bin");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_upload_fails_its_message_and_a_retry_sends_it_once() {
    let chat = Chat::in_room("attach-retry", false).await;
    chat.app
        .server
        .state()
        .failures
        .push(("/media/v3/upload", forbidden()));

    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    let outcome = until_settled(&chat.session, &transaction).await;
    assert!(matches!(outcome, SendOutcome::Failed(_)), "{outcome:?}");
    until_phase(&chat, &transaction, TransferPhase::Failed).await;
    let failed = transfer(&chat.session, &transaction);
    assert!(failed.can_retry);

    let retried = chat.messages.retry_upload(&failed.id, &transaction).await;
    assert!(retried.is_ok(), "{retried:?}");
    let outcome = until_settled(&chat.session, &transaction).await;

    assert!(matches!(outcome, SendOutcome::Sent(_)), "{outcome:?}");
    assert_eq!(messages_of(&chat).len(), 1);
    until_phase(&chat, &transaction, TransferPhase::Completed).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_cancelled_upload_sends_nothing_and_can_go_again_as_a_new_message() {
    let chat = Chat::in_room("attach-cancel", false).await;
    let held = chat.app.server.requests.hold("/media/v3/upload");
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    held.until_arrived().await;

    let cancelled = chat.messages.cancel_upload(&transaction).await;

    assert!(matches!(cancelled, Ok(true)), "{cancelled:?}");
    held.until_hung_up().await;
    until_phase(&chat, &transaction, TransferPhase::Cancelled).await;
    let stopped = transfer(&chat.session, &transaction);
    assert!(stopped.can_retry);
    assert!(messages_of(&chat).is_empty());
    let echoes = chat.session.send.local_echoes(room()).await;
    assert!(echoes.is_ok_and(|echoes| echoes.is_empty()));

    held.release();
    let mut updates = chat.session.send.subscribe();
    let retried = chat.messages.retry_upload(&stopped.id, &transaction).await;
    assert!(retried.is_ok(), "{retried:?}");
    let sent = loop {
        match updates.recv().await {
            Ok(super::SendUpdate::Sent { transaction_id, .. }) => break transaction_id,
            Ok(_) => {}
            Err(error) => panic!("{error}"),
        }
    };

    assert_ne!(sent, transaction, "the old echo is gone for good");
    assert_eq!(messages_of(&chat).len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn cancelling_while_the_message_is_sent_redacts_it_and_offers_no_resend() {
    let chat = Chat::in_room("attach-late-cancel", false).await;
    let held = chat.app.server.requests.hold("/send/m.room.message");
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    held.until_arrived().await;

    let cancelled = chat.messages.cancel_upload(&transaction).await;

    assert!(matches!(cancelled, Ok(true)), "{cancelled:?}");
    until_phase(&chat, &transaction, TransferPhase::Cancelled).await;
    let stopped = transfer(&chat.session, &transaction);
    assert!(!stopped.can_retry, "it may reach the room after all");
    assert!(
        chat.messages
            .retry_upload(&stopped.id, &transaction)
            .await
            .is_err()
    );

    let redacted = chat.app.server.requests.hold("/redact/");
    held.release();
    redacted.until_arrived().await;
    redacted.release();
    assert_eq!(messages_of(&chat).len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_upload_the_last_run_left_goes_out_on_the_next() {
    let chat = Chat::in_room("attach-restart", true).await;
    let held = chat.app.server.requests.hold("/media/v3/upload");
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    held.until_arrived().await;

    let chat = chat.restarted().await;
    let restored = transfer(&chat.session, &transaction);
    assert!(!restored.phase.is_final(), "{restored:?}");
    assert_ne!(restored.phase, TransferPhase::Failed);
    assert_eq!(restored.file_name, "report.txt");
    held.release();
    let outcome = until_settled(&chat.session, &transaction).await;

    assert!(matches!(outcome, SendOutcome::Sent(_)), "{outcome:?}");
    let events = chat.app.server.state().room_events.clone();
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].event_type, "m.room.encrypted");
    until_phase(&chat, &transaction, TransferPhase::Completed).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_upload_is_still_failed_after_a_restart_and_a_retry_sends_it() {
    let chat = Chat::in_room("attach-failed-restart", false).await;
    chat.app
        .server
        .state()
        .failures
        .push(("/media/v3/upload", forbidden()));
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    let outcome = until_settled(&chat.session, &transaction).await;
    assert!(matches!(outcome, SendOutcome::Failed(_)), "{outcome:?}");

    let chat = chat.restarted().await;
    let restored = transfer(&chat.session, &transaction);
    assert_eq!(restored.phase, TransferPhase::Failed);
    assert_eq!(restored.failure, Some(TransferFailure::Forbidden));
    assert!(restored.can_retry && restored.can_cancel, "{restored:?}");
    assert_eq!(outbox(&chat).len(), 1);

    let retried = chat.messages.retry_upload(&restored.id, &transaction).await;
    assert!(retried.is_ok(), "{retried:?}");
    let outcome = until_settled(&chat.session, &transaction).await;

    assert!(matches!(outcome, SendOutcome::Sent(_)), "{outcome:?}");
    assert_eq!(messages_of(&chat).len(), 1);
    until_phase(&chat, &transaction, TransferPhase::Completed).await;
    assert!(outbox(&chat).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_upload_can_be_cancelled_after_a_restart_and_go_again_as_a_new_message() {
    let chat = Chat::in_room("attach-failed-cancel", false).await;
    chat.app
        .server
        .state()
        .failures
        .push(("/media/v3/upload", forbidden()));
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    let outcome = until_settled(&chat.session, &transaction).await;
    assert!(matches!(outcome, SendOutcome::Failed(_)), "{outcome:?}");
    let chat = chat.restarted().await;

    let cancelled = chat.messages.cancel_upload(&transaction).await;
    assert!(matches!(cancelled, Ok(true)), "{cancelled:?}");
    let restored = transfer(&chat.session, &transaction);
    assert_eq!(restored.phase, TransferPhase::Cancelled);
    assert!(restored.can_retry);

    let retried = chat.messages.retry_upload(&restored.id, &transaction).await;
    assert!(retried.is_ok(), "{retried:?}");
    chat.app
        .heard
        .until(|_| !chat.app.server.state().room_events.is_empty())
        .await;
    assert_eq!(messages_of(&chat).len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_whose_file_went_up_keeps_its_transfer_over_a_restart() {
    let chat = Chat::in_room("attach-uploaded-restart", false).await;
    let held = chat.app.server.requests.hold("/send/m.room.message");
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    held.until_arrived().await;

    let chat = chat.restarted().await;
    let restored = transfer(&chat.session, &transaction);
    assert_eq!(restored.phase, TransferPhase::Sending);
    assert_eq!(restored.transferred_bytes, 10);
    assert_eq!(restored.file_name, "report.txt");
    assert_eq!(outbox(&chat).len(), 1);
    held.release();
    let outcome = until_settled(&chat.session, &transaction).await;

    assert!(matches!(outcome, SendOutcome::Sent(_)), "{outcome:?}");
    until_phase(&chat, &transaction, TransferPhase::Completed).await;
    assert_eq!(messages_of(&chat).len(), 1);
    assert_eq!(chat.app.server.requests.count("/media/v3/upload"), 1);
    assert!(outbox(&chat).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_refused_after_its_upload_can_go_again_after_a_restart() {
    let chat = Chat::in_room("attach-refused-restart", false).await;
    chat.app
        .server
        .state()
        .failures
        .push(("/send/m.room.message", forbidden()));
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    let outcome = until_settled(&chat.session, &transaction).await;
    assert!(matches!(outcome, SendOutcome::Failed(_)), "{outcome:?}");

    let chat = chat.restarted().await;
    let restored = transfer(&chat.session, &transaction);
    assert_eq!(restored.phase, TransferPhase::Failed);
    assert!(restored.can_retry && restored.can_cancel, "{restored:?}");
    assert_eq!(outbox(&chat).len(), 1, "a cancel can still send it anew");

    let retried = chat.messages.retry_upload(&restored.id, &transaction).await;
    assert!(retried.is_ok(), "{retried:?}");
    let outcome = until_settled(&chat.session, &transaction).await;

    assert!(matches!(outcome, SendOutcome::Sent(_)), "{outcome:?}");
    until_phase(&chat, &transaction, TransferPhase::Completed).await;
    assert_eq!(chat.app.server.requests.count("/media/v3/upload"), 1);
    assert!(outbox(&chat).is_empty());
}

/// Makes the task that follows the queue lose track, whatever it was doing.
fn lose_track_of_the_queue(chat: &Chat) {
    for _ in 0..=UPDATE_BACKLOG {
        chat.session.send.publish(SendUpdate::Paused {
            room_id: room().to_owned(),
            paused: false,
        });
    }
}

/// Takes the rows out behind the back of whatever follows the queue.
async fn remove_rows_unseen(chat: &Chat) {
    let removed = chat.session.store.write_durable(|tx| {
        for row in tx.all_sends()? {
            tx.remove_send(&row.txn_id)?;
        }
        Ok(())
    });
    let removed = removed.await;
    assert!(removed.is_ok(), "{removed:?}");
}

async fn catch_up(chat: &Chat) {
    let caught_up = chat.messages.catch_up_on_uploads().await;
    assert!(caught_up.is_ok(), "{caught_up:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn losing_track_of_the_queue_before_a_file_is_in_it_costs_the_file_nothing() {
    let chat = Chat::in_room("attach-lagged-staged", false).await;
    let staged = pause::arm("send.upload.staged");
    let caught_up = pause::arm("send.uploads.caught_up");
    let messages = RoomMessages::new(chat.session.clone());
    let file = picked(&chat, b"the report");
    let sending = tokio::spawn(async move { messages.send_file(&target(), file, None).await });
    staged.until_arrived().await;

    lose_track_of_the_queue(&chat);
    caught_up.until_arrived().await;
    caught_up.release();

    let transfers = chat.session.media.transfers();
    assert_eq!(transfers.len(), 1);
    assert_eq!(transfers[0].phase, TransferPhase::Preparing);
    assert_eq!(outbox(&chat).len(), 1);

    staged.release();
    let transaction = match sending.await {
        Ok(Ok(transaction)) => transaction,
        other => panic!("{other:?}"),
    };
    let outcome = until_settled(&chat.session, &transaction).await;

    assert!(matches!(outcome, SendOutcome::Sent(_)), "{outcome:?}");
    assert_eq!(messages_of(&chat).len(), 1);
    until_phase(&chat, &transaction, TransferPhase::Completed).await;
    assert!(outbox(&chat).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_upload_that_left_the_queue_unseen_before_it_finished_can_go_again() {
    let chat = Chat::in_room("attach-gone-uploading", false).await;
    let held = chat.app.server.requests.hold("/media/v3/upload");
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    held.until_arrived().await;
    let behind_it = queued(&chat, picked(&chat, b"the appendix")).await;

    remove_rows_unseen(&chat).await;
    catch_up(&chat).await;

    let cancelled = transfer(&chat.session, &transaction);
    assert_eq!(cancelled.phase, TransferPhase::Cancelled);
    assert!(cancelled.can_retry);
    let never_started = transfer(&chat.session, &behind_it);
    assert_eq!(never_started.phase, TransferPhase::Cancelled);
    assert!(never_started.can_retry);
    assert_eq!(outbox(&chat).len(), 2);

    held.release();
    let retried = chat
        .messages
        .retry_upload(&cancelled.id, &transaction)
        .await;
    assert!(retried.is_ok(), "{retried:?}");
    chat.app
        .heard
        .until(|_| !chat.app.server.state().room_events.is_empty())
        .await;
    assert_eq!(messages_of(&chat).len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_that_left_the_queue_unseen_on_its_way_out_counts_as_sent() {
    let chat = Chat::in_room("attach-gone-sending", false).await;
    let held = chat.app.server.requests.hold("/send/m.room.message");
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    held.until_arrived().await;
    assert_eq!(
        transfer(&chat.session, &transaction).phase,
        TransferPhase::Sending
    );

    remove_rows_unseen(&chat).await;
    catch_up(&chat).await;

    assert_eq!(
        transfer(&chat.session, &transaction).phase,
        TransferPhase::Completed
    );
    assert!(outbox(&chat).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_transfer_brought_back_by_a_restart_still_follows_the_queue() {
    let chat = Chat::in_room("attach-gone-restored", false).await;
    let held = chat.app.server.requests.hold("/send/m.room.message");
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    held.until_arrived().await;
    let chat = chat.restarted().await;

    remove_rows_unseen(&chat).await;
    catch_up(&chat).await;

    assert_eq!(
        transfer(&chat.session, &transaction).phase,
        TransferPhase::Completed
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_message_that_left_the_queue_unseen_is_not_offered_again() {
    let chat = Chat::in_room("attach-gone-failed", false).await;
    chat.app
        .server
        .state()
        .failures
        .push(("/send/m.room.message", forbidden()));
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    let outcome = until_settled(&chat.session, &transaction).await;
    assert!(matches!(outcome, SendOutcome::Failed(_)), "{outcome:?}");
    until_phase(&chat, &transaction, TransferPhase::Failed).await;

    remove_rows_unseen(&chat).await;
    catch_up(&chat).await;

    let cancelled = transfer(&chat.session, &transaction);
    assert_eq!(cancelled.phase, TransferPhase::Cancelled);
    assert!(!cancelled.can_retry);
}

#[test]
fn only_a_message_yet_to_go_needs_its_attachment() {
    let row = |kind, stage, request: QueuedRequest| SendRow {
        txn_id: TransactionId::new(),
        room_id: room().to_owned(),
        seq: 0,
        kind,
        payload: request.encoded().unwrap_or_default(),
        stage,
        error: None,
        queued_at: MilliSecondsSinceUnixEpoch::now(),
    };
    let message = QueuedRequest::new("m.room.message", json!({}));
    let attached = message.clone().with_attachment("folder".to_owned());
    let discarded = QueuedRequest {
        discarded: true,
        ..attached.clone()
    };
    let of = |kind, stage, request| unsent_attachment(&row(kind, stage, request));

    let folder = Some("folder".to_owned());
    assert_eq!(
        of(SendKind::Message, SendStage::Queued, attached.clone()),
        folder
    );
    assert_eq!(
        of(SendKind::Message, SendStage::Failed, attached.clone()),
        folder
    );
    assert_eq!(
        of(SendKind::Message, SendStage::Sent, attached.clone()),
        None
    );
    assert_eq!(of(SendKind::Upload, SendStage::Queued, attached), None);
    assert_eq!(of(SendKind::Message, SendStage::Sending, discarded), None);
    assert_eq!(of(SendKind::Message, SendStage::Queued, message), None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_session_clears_what_a_crash_left_of_images_and_keeps_what_is_whole() {
    let chat = Chat::in_room("images-leftovers", false).await;
    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    until_phase(&chat, &transaction, TransferPhase::Completed).await;
    let Some(outbox) = find_outbox(chat.app.dir.as_ref()) else {
        panic!("no outbox");
    };
    let images = outbox.with_file_name("images");
    let created = std::fs::create_dir_all(&images);
    assert!(created.is_ok(), "{created:?}");
    write(&images.join("cat"), b"a whole picture");
    write(&images.join("cat~part"), b"half");
    write(&images.join("dog~fetched"), b"half");

    let _restarted = chat.restarted().await;

    let read = std::fs::read_dir(&images);
    let Ok(left) = read else {
        panic!("{read:?}");
    };
    let names: Vec<_> = left.flatten().map(|entry| entry.file_name()).collect();
    assert_eq!(names, ["cat"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn keys_of_a_file_wait_for_the_room_to_be_known_as_encrypted() {
    let chat = Chat::in_room("attach-wait", false).await;
    let encryption = state_event(
        "m.room.encryption",
        "",
        json!({ "algorithm": "m.megolm.v1.aes-sha2" }),
    );
    let key = (
        ROOM.to_owned(),
        "m.room.encryption".to_owned(),
        String::new(),
    );
    let content = encryption["content"].clone();
    chat.app.server.state().room_state.insert(key, content);

    let transaction = queued(&chat, picked(&chat, b"the report")).await;
    let paused = chat.session.clone();
    let id = transfer_id(&transaction);
    chat.app
        .heard
        .until(move |_| {
            let transfers = paused.media.transfers();
            transfers
                .iter()
                .any(|data| data.id == id && data.phase == TransferPhase::Sending)
        })
        .await;

    assert_ne!(chat.app.server.state().uploads[0], b"the report");
    assert!(
        chat.events().is_empty(),
        "the keys would go out in the clear"
    );

    chat.sync_state(vec![encryption]).await;
    until_settled(&chat.session, &transaction).await;

    let events = chat.events();
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].event_type, "m.room.encrypted");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sticker_says_what_kind_of_image_the_cache_holds_of_it() {
    let chat = Chat::in_room("attach-sticker", false).await;
    let image = chat
        .messages
        .send_image(
            &target(),
            image_attachment(None),
            AttachmentBytes::Memory(png()),
            None,
        )
        .await;
    let Ok(image) = image else {
        panic!("{image:?}");
    };
    until_settled(&chat.session, &image).await;
    let url = messages_of(&chat)[0]["url"]
        .as_str()
        .unwrap_or_default()
        .to_owned();

    let sticker = meteor_dto::ImagePackImageData {
        shortcode: "dot".to_owned(),
        url,
        body: None,
        width: None,
        height: None,
        mime_type: None,
        size: None,
        is_sticker: true,
        is_emoticon: false,
    };
    let sent = chat.messages.send_sticker(&target(), &sticker, None).await;
    assert!(sent.is_ok(), "{sent:?}");
    chat.sent("after the sticker").await;

    let events = chat.events();
    let sticker = events.iter().find(|event| event.event_type == "m.sticker");
    let mime = sticker.map(|event| event.content["info"]["mimetype"].clone());
    assert_eq!(mime, Some(json!("image/png")));
}
