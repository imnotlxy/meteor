//! The buttons of a notification: replying to its room, marking it as read,
//! and declining the call it rings for.
//!
//! A press goes into the account's [`inbox`](super::inbox) first, and whoever
//! owns the account takes it in from there: the running session, or else a
//! process started for the button that opens the account just far enough. A
//! reply goes through the send queue under the id of the press, so the
//! timeline shows it like any other message and it passes the gates of the
//! room's encryption. A read goes through the stored reads, which leave a
//! position that is further along as it is.
//!
//! With the account open in another process, or before the app first stored
//! its state in a schema of this build, nothing can be queued here. The press stays in the inbox for
//! the app, and the outcome says so.

use super::{inbox, inbox::ActionEntry, settings_of};
use crate::accounts::{Account, ActionAccount, layout::AccountDir};
use crate::ops::{decline_in, read_up_to};
use crate::rooms::{CheckOutcome, LeftElsewhereChecks};
use crate::runtime::{STATE_DATABASE, Session, SessionRole};
use crate::send::{self, OutgoingMentions, OutgoingText, RoomMessages, SendOutcome, SendTarget};
use meteor_dto::ErrorCode;
use meteor_store::{ReadStore, StoreError};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

/// Mirrors `NotificationActionOutcome` in
/// `lib/services/notification_actions.dart`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub enum ActionOutcome {
    Done = 0,
    /// The reply won't reach the homeserver, which the notification says.
    ReplyNotSent = 1,
    /// It is safe, and goes out when the account's owner gets to it. Nothing
    /// is known yet of how that goes.
    Deferred = 2,
}

/// What taking in an entry of the inbox came to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ActionFate {
    /// The queue or the stored reads have it now.
    Accepted,
    /// The room won't take the reply.
    Refused,
    /// The stores failed, so it stays for the next time.
    Stays,
}

/// What an action that can't be kept comes to.
pub(super) fn lost(reply: Option<&str>) -> ActionOutcome {
    match reply {
        Some(_) => ActionOutcome::ReplyNotSent,
        None => ActionOutcome::Done,
    }
}

/// Hands what an entry asks for to the stores of the account's owner.
pub(super) async fn take_in(
    account: &Account,
    session: &Arc<Session>,
    entry: &ActionEntry,
) -> ActionFate {
    if let Some(body) = &entry.reply {
        let text = OutgoingText {
            body: body.clone(),
            formatted_body: None,
            mentions: OutgoingMentions::default(),
            is_emote: false,
        };
        let target = SendTarget::room(entry.room_id.clone());
        let queued = RoomMessages::new(session.clone())
            .send_text_as(&target, text, entry.id.clone())
            .await;
        match queued {
            Ok(()) => {}
            Err(error) if matches!(error.code, ErrorCode::NotFound | ErrorCode::Forbidden) => {
                eprintln!("meteor: a notification's reply can't go out: {error}");
                return ActionFate::Refused;
            }
            Err(error) => {
                eprintln!("meteor: queueing a notification's reply failed: {error}");
                return ActionFate::Stays;
            }
        }
    }
    if let Some(notification) = &entry.decline {
        match decline_in(session, &entry.room_id, notification).await {
            Ok(()) => {}
            Err(error) if matches!(error.code, ErrorCode::NotFound | ErrorCode::Forbidden) => {
                eprintln!("meteor: a notification's decline can't go out: {error}");
                return ActionFate::Refused;
            }
            Err(error) => {
                eprintln!("meteor: declining a call from its notification failed: {error}");
                return ActionFate::Stays;
            }
        }
    }
    if let Some(event_id) = entry.read_up_to.clone()
        && let Err(error) = read_up_to(account, session, &entry.room_id, event_id).await
    {
        // It went into the store, and goes out again with the next run.
        eprintln!("meteor: marking a notification's room as read failed: {error}");
    }
    ActionFate::Accepted
}

/// The action on the running session of `account`, whose inbox has it already.
/// Ends with what became of the reply, the session or `cancel`.
pub(super) async fn in_session(
    account: &Account,
    session: &Arc<Session>,
    entry: ActionEntry,
    cancel: &CancellationToken,
) -> ActionOutcome {
    let messages = RoomMessages::new(session.clone());
    let mut updates = messages.send_updates();
    let fates = inbox::take_in_all(account, session).await;
    match fates.get(&entry.id) {
        Some(ActionFate::Refused) => return ActionOutcome::ReplyNotSent,
        Some(ActionFate::Stays) => return ActionOutcome::Deferred,
        Some(ActionFate::Accepted) | None => {}
    }
    if entry.reply.is_none() {
        return ActionOutcome::Done;
    }
    match messages.is_queued(&entry.id).await {
        Ok(true) => {}
        // Gone from the queue with sync having taken it in first: sent.
        Ok(false) => return ActionOutcome::Done,
        Err(_) => return ActionOutcome::Deferred,
    }
    let waiting = messages.outcome_of(&mut updates, &entry.id);
    let ended = account.tasks().token();
    let outcome = tokio::select! {
        outcome = waiting => outcome,
        () = ended.cancelled() => return ActionOutcome::Deferred,
        () = cancel.cancelled() => return ActionOutcome::Deferred,
    };
    match outcome {
        Ok(SendOutcome::Sent(_)) => ActionOutcome::Done,
        Ok(SendOutcome::Waiting) | Err(_) => ActionOutcome::Deferred,
        Ok(SendOutcome::Failed(_) | SendOutcome::Gone) => ActionOutcome::ReplyNotSent,
    }
}

/// The action in a process where nothing runs the account, if the account can
/// be had here.
pub(super) async fn standalone(
    dir: AccountDir,
    hold: std::fs::File,
    entry: ActionEntry,
    cancel: &CancellationToken,
) -> ActionOutcome {
    match ReadStore::open(dir.native().join(STATE_DATABASE)).await {
        Ok(_) => {}
        Err(StoreError::Missing | StoreError::OlderSchema { .. }) => {
            return ActionOutcome::Deferred;
        }
        Err(error) => {
            eprintln!("meteor: a notification's button leaves the state store to the app: {error}");
            return ActionOutcome::Deferred;
        }
    }
    let settings = Arc::new(settings_of(dir.app_dir()));
    let opening = tokio::task::spawn_blocking(move || ActionAccount::open(dir, settings));
    let opened = opening.await;
    drop(hold);
    match opened {
        Ok(Ok(opened)) => with_own_session(opened, entry, cancel).await,
        Ok(Err(_)) | Err(_) => ActionOutcome::Deferred,
    }
}

async fn with_own_session(
    opened: ActionAccount,
    entry: ActionEntry,
    cancel: &CancellationToken,
) -> ActionOutcome {
    let account = opened.account().clone();
    // Dropped, the opening still ends by itself and closes what it opened,
    // which `finish` waits for: the app may want the account meanwhile.
    let session = tokio::select! {
        session = Session::open(&account, SessionRole::NotificationAction) => Some(session),
        () = opened.called_off().cancelled() => None,
    };
    let session = match session {
        Some(Ok(session)) => Arc::new(session),
        None => {
            opened.finish().await;
            return ActionOutcome::Deferred;
        }
        Some(Err(error)) => {
            eprintln!("meteor: opening an account for a notification failed: {error}");
            opened.finish().await;
            return ActionOutcome::Deferred;
        }
    };
    account.attach_session(session.clone());
    let tasks = account.tasks();
    let left_elsewhere = LeftElsewhereChecks::spawn(tasks, || async { CheckOutcome::Done });
    tasks.spawn(send::run(
        RoomMessages::new(session.clone()),
        left_elsewhere,
    ));
    let sending_keys = session.clone();
    tasks.spawn(async move { sending_keys.security.outgoing().run().await });
    let outcome = tokio::select! {
        outcome = in_session(&account, &session, entry, cancel) => outcome,
        () = opened.called_off().cancelled() => ActionOutcome::Deferred,
    };
    drop(session);
    opened.finish().await;
    outcome
}
