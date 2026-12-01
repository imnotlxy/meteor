//! The send queue: what the user sends, on its way to the server.
//!
//! A row goes into `send_queue` in a durable transaction before anything else
//! happens, under a transaction ID that stays the same across retries, so the
//! worst a crash can do is send the same request again, which the server
//! answers with the event it made the first time. Encrypting happens for each
//! attempt, and a second attempt reusing the ID gets the same answer whatever
//! its ciphertext.
//!
//! [`run`] is the only thing that sends. Each row that can start gets a task,
//! with [`Lane`](request::Lane) and [`OrderKey`](request::OrderKey) saying what
//! has to wait for what. A row that gets no answer waits on its own, for any
//! sign of the server, which doesn't take sync.
//!
//! A row can wait for another row through `send_dependencies`: the redaction
//! of a reaction that is still being sent, or the message of an upload. Marking
//! a row sent completes those in the same transaction, so a crash finds them
//! either still waiting or ready to go.

mod actions;
mod attachments;
mod content;
mod drafts;
mod echo;
mod events;
mod limits;
mod machine_messages;
mod pipeline;
mod queue;
mod request;
mod runner;

pub use actions::SendTarget;
pub use attachments::follow_uploads;
pub use content::{OutgoingMentions, OutgoingText, PollDraft};
pub(crate) use drafts::save_drafts;
pub use drafts::{LeftDraft, draft_wording};
pub use echo::{LocalEcho, SendUpdate, apply_to_aggregator};
pub use limits::RoomGates;
pub use machine_messages::MachineMessages;
pub use pipeline::{MediaUploader, NoUploader, RoomMessages, UploadError};
pub(crate) use queue::merge_fields;
pub use queue::{SendOutcome, SendQueue};
pub use request::{ChangedIdentity, SendFailure, unsent_attachment};
pub use runner::run;

#[cfg(test)]
mod crash_tests;
#[cfg(test)]
mod identity_tests;
#[cfg(test)]
mod limits_tests;
#[cfg(test)]
pub(crate) mod live_tests;
#[cfg(test)]
mod machine_tests;
#[cfg(test)]
mod queue_tests;
#[cfg(test)]
mod recovery_tests;
#[cfg(test)]
mod send_tests;
#[cfg(test)]
mod unsettled_tests;

#[cfg(test)]
pub(crate) mod steps {
    //! The queue's transitions one at a time, for tests outside of `send`
    //! that take a room's row through them: the test is the runner.

    use super::{
        SendQueue,
        pipeline::NoUploader,
        queue::NewRow,
        request::{QueuedRequest, SendFailure},
    };
    use crate::rooms::RoomsModel;
    use meteor_store::{SendKind, Store, StoreError};
    use meteor_sync::SyncBatch;
    use ruma::{OwnedEventId, OwnedTransactionId, OwnedUserId, RoomId, TransactionId};
    use serde_json::json;
    use std::sync::Arc;

    pub(crate) struct QueueSteps(SendQueue);

    impl QueueSteps {
        pub(crate) fn new(store: Arc<Store>, rooms: Arc<RoomsModel>, user: OwnedUserId) -> Self {
            let uploader = Arc::new(NoUploader);
            Self(SendQueue::new(store, rooms, user, uploader, Arc::default()))
        }

        pub(crate) async fn message(
            &self,
            room_id: &RoomId,
            body: &str,
        ) -> Result<OwnedTransactionId, StoreError> {
            let content = json!({ "msgtype": "m.text", "body": body });
            let request = QueuedRequest::new("m.room.message", content);
            let row = NewRow::new(SendKind::Message, request);
            self.0.enqueue(room_id, row).await
        }

        /// Has the server take the first row that can go, as `event_id`.
        pub(crate) async fn send_next(
            &self,
            event_id: OwnedEventId,
        ) -> Result<Option<(ruma::OwnedRoomId, OwnedTransactionId)>, StoreError> {
            let mut rows = self.0.claim_ready().await?.into_iter();
            let first = rows.next();
            for row in rows {
                self.0.release(&row.txn_id).await;
            }
            let Some(row) = first else {
                return Ok(None);
            };
            let sent = (row.room_id.clone(), row.txn_id.clone());
            self.0.mark_sent(row, event_id).await?;
            Ok(Some(sent))
        }

        /// Has the server refuse the first row that can go.
        pub(crate) async fn fail_next(&self) -> Result<Option<OwnedTransactionId>, StoreError> {
            let mut rows = self.0.claim_ready().await?.into_iter();
            let first = rows.next();
            for row in rows {
                self.0.release(&row.txn_id).await;
            }
            let Some(row) = first else {
                return Ok(None);
            };
            let txn_id = row.txn_id.clone();
            self.0.mark_failed(row, SendFailure::Forbidden).await?;
            Ok(Some(txn_id))
        }

        pub(crate) async fn retry(&self, txn_id: &TransactionId) -> Result<bool, StoreError> {
            self.0.retry(txn_id).await
        }

        pub(crate) async fn discard(&self, txn_id: &TransactionId) -> Result<bool, StoreError> {
            self.0.discard(txn_id).await
        }

        pub(crate) async fn settle(&self, batch: &SyncBatch) -> Result<(), StoreError> {
            self.0.settle(batch).await
        }

        pub(crate) fn queue(&self) -> &SendQueue {
            &self.0
        }
    }
}
