//! What the machine needs of rooms, which it can't put anything into by
//! itself: everything in a room shares that room's key, which the send side
//! looks after.

use super::{driver::CryptoError, outgoing::OutgoingRequests};
use futures_util::future::BoxFuture;
use matrix_sdk_crypto::types::requests::RoomMessageRequest;
use ruma::{
    OwnedEventId, OwnedTransactionId, RoomId, TransactionId, UserId,
    api::client::message::send_message_event,
    events::{
        AnyMessageLikeEventContent, MessageLikeEventContent,
        room::message::{MessageType, RoomMessageEventContent},
    },
    serde::Raw,
};

/// Puts an event into its room, encrypted if the room is, under `txn_id`.
/// The events are steps of verifications, with `verifying` where known.
pub trait RoomEvents: Send + Sync {
    fn send<'a>(
        &'a self,
        outgoing: &'a OutgoingRequests,
        verifying: Option<&'a UserId>,
        room_id: &'a RoomId,
        event_type: &'a str,
        content: Raw<AnyMessageLikeEventContent>,
        txn_id: OwnedTransactionId,
    ) -> BoxFuture<'a, Result<send_message_event::v3::Response, CryptoError>>;
}

impl dyn RoomEvents {
    pub(crate) async fn send_request(
        &self,
        outgoing: &OutgoingRequests,
        request: &RoomMessageRequest,
        verifying: Option<&UserId>,
    ) -> Result<send_message_event::v3::Response, CryptoError> {
        let event_type = request.content.event_type().to_string();
        let content = serde_json::to_string(&request.content).and_then(Raw::from_json_string)?;
        self.send(
            outgoing,
            verifying,
            &request.room_id,
            &event_type,
            content,
            request.txn_id.clone(),
        )
        .await
    }

    /// Tells the event's ID, which is the ID of the flow.
    pub(crate) async fn send_verification_request(
        &self,
        outgoing: &OutgoingRequests,
        room_id: &RoomId,
        content: MessageType,
    ) -> Result<OwnedEventId, CryptoError> {
        let content = RoomMessageEventContent::new(content);
        let event_type = content.event_type().to_string();
        let content = Raw::new(&AnyMessageLikeEventContent::RoomMessage(content))?;
        let sent = self
            .send(
                outgoing,
                None,
                room_id,
                &event_type,
                content,
                TransactionId::new(),
            )
            .await?;
        Ok(sent.event_id)
    }
}
