//! Works off the queue: every row that can start gets a task of its own, so
//! what a row waits for holds up nothing but the rows that have to come after
//! it. Rows that got no answer wait for [`recover`] to find the server.

use super::pipeline::{Delivered, RoomMessages, Stopped, may_have_left};
use super::queue::SendQueue;
use crate::{rooms::LeftElsewhereChecks, runtime::probe_backoff};
use meteor_store::{SendRow, StoreError};
use std::panic;
use tokio::task::JoinSet;

/// What to do with the row after its attempt.
async fn settle(
    queue: &SendQueue,
    row: &SendRow,
    attempt: Result<Delivered, Stopped>,
    left_elsewhere: &LeftElsewhereChecks,
) -> Result<(), StoreError> {
    match attempt {
        Ok(Delivered::Event(event_id)) => queue.mark_sent(row.clone(), event_id).await?,
        Ok(Delivered::Media(fields)) => queue.mark_uploaded(row.clone(), fields).await?,
        Err(Stopped::Failed(failure)) => {
            queue.mark_failed(row.clone(), failure).await?;
            if may_have_left(failure) {
                left_elsewhere.request();
            }
        }
        Err(Stopped::Waits) => queue.wait_for_server(row).await,
        // The account is going away, and the row with it, until the next start.
        Err(Stopped::Ended) => {}
    }
    Ok(())
}

async fn send_row(messages: RoomMessages, left_elsewhere: LeftElsewhereChecks, row: SendRow) {
    let attempt = messages.attempt(&row).await;
    let queue = messages.queue();
    if let Err(error) = settle(queue, &row, attempt, &left_elsewhere).await {
        eprintln!("meteor: the send queue could not use the store: {error}");
        queue.wait_for_server(&row).await;
    }
}

async fn start_rows(messages: &RoomMessages, left_elsewhere: &LeftElsewhereChecks) {
    let queue = messages.queue().clone();
    let mut changes = queue.subscribe_to_changes();
    let mut server = messages.session().sync.subscribe_to_reachable();
    let mut attempts = JoinSet::new();
    if let Err(error) = queue.resume().await {
        eprintln!("meteor: looking at what the last run sent failed: {error}");
    }
    loop {
        changes.borrow_and_update();
        match queue.claim_ready().await {
            Ok(rows) => {
                for row in rows {
                    attempts.spawn(send_row(messages.clone(), left_elsewhere.clone(), row));
                }
            }
            Err(error) => eprintln!("meteor: looking for what to send failed: {error}"),
        }
        tokio::select! {
            _ = changes.changed() => {}
            _ = server.changed() => {}
            Some(ended) = attempts.join_next() => match ended {
                Ok(()) => {}
                Err(error) if error.is_panic() => panic::resume_unwind(error.into_panic()),
                Err(_) => return,
            },
        }
    }
}

/// Finds out when rows that got no answer can go again, whether or not sync
/// runs, and however long its next answer takes: any answer of the server to
/// anyone says so, and if none comes along this asks for one. The first look
/// is right away. A server that answers it and still takes nothing is left
/// alone for longer each time, for as long as that goes on.
async fn recover(messages: &RoomMessages) {
    let queue = messages.queue();
    let session = messages.session();
    let mut waiting_rows = queue.subscribe_to_waiting_rows();
    let mut none_left = queue.subscribe_to_waiting_rows();
    let mut retries = queue.subscribe_to_retries();
    let mut reachable = session.sync.subscribe_to_reachable();
    let mut answers = session.net.subscribe_to_answers();
    let server_answers = async |reachable: &mut _, answers: &mut _| {
        let stalls = queue.stalls();
        if stalls > 0 {
            tokio::time::sleep(probe_backoff(stalls - 1)).await;
        }
        let reachable: &mut tokio::sync::watch::Receiver<u64> = reachable;
        let answers: &mut tokio::sync::watch::Receiver<u64> = answers;
        tokio::select! {
            () = session.sync.until_reachable(&session.net, |_| {}) => {}
            _ = reachable.changed() => {}
            _ = answers.changed() => {}
        }
    };
    loop {
        if waiting_rows.wait_for(|rows| *rows > 0).await.is_err() {
            return;
        }
        reachable.borrow_and_update();
        answers.borrow_and_update();
        retries.borrow_and_update();
        tokio::select! {
            () = server_answers(&mut reachable, &mut answers) => queue.wake_waiting(),
            _ = retries.changed() => queue.wake_waiting(),
            _ = none_left.wait_for(|rows| *rows == 0) => {}
        }
    }
}

/// Sends what is queued, including what the last run left, until dropped.
pub async fn run(messages: RoomMessages, left_elsewhere: LeftElsewhereChecks) {
    tokio::select! {
        () = start_rows(&messages, &left_elsewhere) => {}
        () = recover(&messages) => {}
    }
}
