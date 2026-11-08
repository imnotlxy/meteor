//! Sending media: a command stages the file in the media outbox and queues its
//! upload with the message that waits for it, so the local echo shows at once
//! and everything survives a restart. Transfers follow from what the queue
//! reports here, whichever way a message came to its end.

use super::{
    actions::{SendTarget, encoded},
    content::placed_message,
    echo::SendUpdate,
    events::hub_failure,
    pipeline::RoomMessages,
    request::QueuedRequest,
};
use crate::crypto::pause;
use crate::media::{
    AttachmentBytes, Destination, FileAttachment, ImageAttachment, Recipe, VideoAttachment,
    VoiceAttachment,
};
use meteor_dto::HubError;
use meteor_store::SendStage;
use meteor_timeline::item::LocalSendState;
use ruma::{
    EventId, OwnedTransactionId, TransactionId,
    events::{Mentions, room::message::RoomMessageEventContent},
};
use serde_json::{Map, Value};
use tokio::sync::broadcast::error::RecvError;

const MESSAGE: &str = "m.room.message";

impl RoomMessages {
    /// What the message's place in the room adds to its content.
    async fn frame(
        &self,
        target: &SendTarget,
        reply_to: Option<&EventId>,
    ) -> Result<Value, HubError> {
        let placement = self.placement(target, reply_to).await?;
        let message = RoomMessageEventContent::text_plain("").add_mentions(Mentions::new());
        let placed = placed_message(message, self.queue().own_user_id(), placement);
        let content = encoded(&placed)?;
        let frame = ["m.relates_to", "m.mentions"]
            .into_iter()
            .filter_map(|key| {
                let value = content.get(key)?;
                Some((key.to_owned(), value.clone()))
            });
        Ok(Value::Object(frame.collect::<Map<_, _>>()))
    }

    async fn destination(
        &self,
        target: &SendTarget,
        reply_to: Option<&EventId>,
    ) -> Result<(Destination, Value), HubError> {
        self.ensure_joined(&target.room_id).await?;
        let frame = self.frame(target, reply_to).await?;
        let destination = Destination {
            room_id: target.room_id.clone(),
            message_transaction: TransactionId::new(),
        };
        Ok((destination, frame))
    }

    /// Hands what is in the outbox over to the queue, and is done once it is
    /// safe on disk.
    async fn enqueue_recipe(&self, recipe: &Recipe) -> Result<OwnedTransactionId, HubError> {
        let travels_alone = recipe.is_large();
        let upload = QueuedRequest::new("", recipe.row_content()).traveling_alone(travels_alone);
        let message = QueuedRequest::new(MESSAGE, recipe.message().clone())
            .traveling_alone(travels_alone)
            .with_attachment(recipe.folder().to_owned());
        let transaction = recipe.message_transaction().clone();
        let media = &self.session().media;
        media.stage_upload(recipe);
        pause::at("send.upload.staged").await;
        let queued = self
            .queue()
            .enqueue_upload(recipe.room_id(), upload, &transaction, message)
            .await;
        if let Err(error) = queued {
            media.upload_taken_back(&transaction, false);
            media.forget_recipe(recipe).await;
            return Err(hub_failure(error));
        }
        media.upload_queued(&transaction);
        Ok(transaction)
    }

    /// Queues an image, compressed and stripped of its metadata unless the
    /// user said to send it as it is.
    pub async fn send_image(
        &self,
        target: &SendTarget,
        image: ImageAttachment,
        source: AttachmentBytes,
        reply_to: Option<&EventId>,
    ) -> Result<OwnedTransactionId, HubError> {
        let (destination, frame) = self.destination(target, reply_to).await?;
        let media = &self.session().media;
        let recipe = media.stage_image(destination, image, source, frame).await?;
        self.enqueue_recipe(&recipe).await
    }

    /// Queues a file.
    pub async fn send_file(
        &self,
        target: &SendTarget,
        file: FileAttachment,
        reply_to: Option<&EventId>,
    ) -> Result<OwnedTransactionId, HubError> {
        let (destination, frame) = self.destination(target, reply_to).await?;
        let recipe = self
            .session()
            .media
            .stage_file(destination, file, frame)
            .await?;
        self.enqueue_recipe(&recipe).await
    }

    /// Queues a video.
    pub async fn send_video(
        &self,
        target: &SendTarget,
        video: VideoAttachment,
        reply_to: Option<&EventId>,
    ) -> Result<OwnedTransactionId, HubError> {
        let (destination, frame) = self.destination(target, reply_to).await?;
        let recipe = self
            .session()
            .media
            .stage_video(destination, video, frame)
            .await?;
        self.enqueue_recipe(&recipe).await
    }

    /// Queues a voice message.
    pub async fn send_voice(
        &self,
        target: &SendTarget,
        voice: VoiceAttachment,
        reply_to: Option<&EventId>,
    ) -> Result<OwnedTransactionId, HubError> {
        let (destination, frame) = self.destination(target, reply_to).await?;
        let recipe = self
            .session()
            .media
            .stage_voice(destination, voice, frame)
            .await?;
        self.enqueue_recipe(&recipe).await
    }

    /// Takes back an upload, with its message. `false` if it finished first.
    pub async fn cancel_upload(&self, message: &TransactionId) -> Result<bool, HubError> {
        let discarded = self.queue().discard_noting_send(message).await;
        let Some(may_have_been_sent) = discarded.map_err(hub_failure)? else {
            return Ok(false);
        };
        self.session()
            .media
            .upload_taken_back(message, may_have_been_sent);
        Ok(true)
    }

    /// Sends a failed upload again, which the queue holds on to, so its
    /// message can't arrive twice. A cancelled one goes in as a new message,
    /// unless the old one may have been sent before the cancel took hold.
    pub async fn retry_upload(
        &self,
        transfer: &str,
        message: &TransactionId,
    ) -> Result<(), HubError> {
        let media = &self.session().media;
        if !media.can_retry_upload(transfer) {
            return Err(HubError::invalid("This upload cannot be retried"));
        }
        if media.can_requeue(transfer) {
            let recipe = media
                .requeued_recipe(transfer, TransactionId::new())
                .await?;
            self.enqueue_recipe(&recipe).await?;
            return Ok(());
        }
        if !self.queue().retry(message).await.map_err(hub_failure)? {
            return Err(HubError::invalid("This upload cannot be retried"));
        }
        Ok(())
    }

    /// What became of the uploads while the queue's reports went past
    /// unread.
    async fn catch_up_on_uploads(&self) -> Result<(), HubError> {
        let media = &self.session().media;
        for message in media.running_upload_messages() {
            let read = message.clone();
            let session = self.session();
            let row = session.store.read(move |tx| tx.queued_send(&read)).await;
            match row.map_err(hub_failure)? {
                None => media.upload_left_unseen(&message).await,
                Some(row) if row.stage == SendStage::Sent => media.upload_sent(&message).await,
                Some(row) if row.stage == SendStage::Failed => {
                    media.upload_message_failed(&message);
                }
                Some(_) => {}
            }
        }
        Ok(())
    }

    async fn follow_update(&self, update: SendUpdate) {
        let media = &self.session().media;
        match update {
            SendUpdate::Sent { transaction_id, .. } => media.upload_sent(&transaction_id).await,
            SendUpdate::Gone { transaction_id, .. } => {
                media.upload_taken_back(&transaction_id, false);
            }
            SendUpdate::Echo(echo) => match echo.state {
                LocalSendState::Failed(_) => media.upload_message_failed(&echo.transaction_id),
                LocalSendState::Queued => media.upload_message_queued(&echo.transaction_id),
                LocalSendState::Sent(_) => {}
            },
            SendUpdate::Paused { .. } => {}
        }
    }
}

/// Keeps the transfers of uploads in line with the queue, until dropped.
/// Listens from the call on, so that the queue's first report after a restart
/// can't go out before anything follows it.
pub fn follow_uploads(messages: RoomMessages) -> impl Future<Output = ()> + Send + 'static {
    let mut updates = messages.queue().subscribe();
    async move {
        loop {
            match updates.recv().await {
                Ok(update) => messages.follow_update(update).await,
                Err(RecvError::Lagged(_)) => {
                    if let Err(error) = messages.catch_up_on_uploads().await {
                        eprintln!("meteor: catching up on uploads failed: {error}");
                    }
                    pause::at("send.uploads.caught_up").await;
                }
                Err(RecvError::Closed) => return,
            }
        }
    }
}

#[cfg(test)]
#[path = "attachments_tests.rs"]
mod tests;
