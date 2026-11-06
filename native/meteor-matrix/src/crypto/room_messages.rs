//! The way out for room messages of verifications, which are encrypted like
//! anything else in an encrypted room.
//!
//! Only a handful of these go out per verification, so everything is asked
//! of the server each time rather than taken from what sync stored: a room
//! this device just created isn't there yet. The send queue will take this
//! over; what stays is [`super::OutgoingHost::send_room_message`].

use super::{
    driver::{CryptoDriver, CryptoError},
    outgoing::OutgoingRequests,
};
use matrix_sdk_crypto::{CollectStrategy, EncryptionSettings, types::requests::RoomMessageRequest};
use meteor_net::{Net, NetError, SendOptions};
use meteor_store::Store;
use ruma::{
    OwnedEventId, OwnedTransactionId, OwnedUserId, RoomId, TransactionId,
    api::{
        client::{
            membership::get_member_events, message::send_message_event,
            state::get_state_event_for_key,
        },
        error::ErrorKind,
    },
    events::{
        AnyMessageLikeEventContent, MessageLikeEventContent, StateEventType,
        room::{
            encryption::RoomEncryptionEventContent,
            history_visibility::{HistoryVisibility, RoomHistoryVisibilityEventContent},
            member::{MembershipState, RoomMemberEvent},
            message::{MessageType, RoomMessageEventContent},
        },
    },
    serde::Raw,
};
use std::{collections::BTreeSet, sync::Arc};
use tokio::sync::Mutex;

/// Sends one message at a time: the steps of a verification have to arrive in
/// order, and sharing a room key does not go together with anything else.
#[derive(Clone)]
pub(super) struct RoomMessages {
    driver: CryptoDriver,
    net: Net,
    store: Arc<Store>,
    sending: Arc<Mutex<()>>,
}

impl RoomMessages {
    pub(super) fn new(driver: CryptoDriver, net: Net, store: Arc<Store>) -> Self {
        Self {
            driver,
            net,
            store,
            sending: Arc::default(),
        }
    }

    pub(super) async fn send_request(
        &self,
        outgoing: &OutgoingRequests,
        request: &RoomMessageRequest,
    ) -> Result<send_message_event::v3::Response, CryptoError> {
        let event_type = request.content.event_type().to_string();
        let content = serde_json::to_string(&request.content).and_then(Raw::from_json_string)?;
        self.send(
            outgoing,
            &request.room_id,
            &event_type,
            content,
            request.txn_id.clone(),
        )
        .await
    }

    /// Tells the event's ID, which is the ID of the flow.
    pub(super) async fn send_verification_request(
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
                room_id,
                &event_type,
                content,
                TransactionId::new(),
            )
            .await?;
        Ok(sent.event_id)
    }

    async fn send(
        &self,
        outgoing: &OutgoingRequests,
        room_id: &RoomId,
        event_type: &str,
        content: Raw<AnyMessageLikeEventContent>,
        txn_id: OwnedTransactionId,
    ) -> Result<send_message_event::v3::Response, CryptoError> {
        let _turn = self.sending.lock().await;
        let (event_type, content) = match self.encryption_of(room_id).await? {
            None => (event_type.to_owned(), content),
            Some(encryption) => {
                self.share_room_key(outgoing, room_id, encryption).await?;
                let guard = self.driver.guard().await?;
                let encrypted = guard
                    .encrypt_room_event_raw(room_id, event_type, &content)
                    .await?;
                (
                    "m.room.encrypted".to_owned(),
                    encrypted.content.cast_unchecked(),
                )
            }
        };
        let request = send_message_event::v3::Request::new_raw(
            room_id.to_owned(),
            txn_id,
            event_type.as_str().into(),
            content,
        );
        let response = self
            .net
            .send_with(request, SendOptions::until_cancelled())
            .await?;
        Ok(response)
    }

    /// `None` only if the server says there is no such state: content that
    /// can't be read says nothing about what the room asks for.
    async fn state_of<T: serde::de::DeserializeOwned>(
        &self,
        room_id: &RoomId,
        event_type: StateEventType,
    ) -> Result<Option<T>, CryptoError> {
        let request = get_state_event_for_key::v3::Request::new(
            room_id.to_owned(),
            event_type,
            String::new(),
        );
        match self.net.send(request).await {
            Ok(response) => Ok(Some(serde_json::from_str(response.event_or_content.get())?)),
            Err(error) if is_not_found(&error) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    async fn encryption_of(
        &self,
        room_id: &RoomId,
    ) -> Result<Option<RoomEncryptionEventContent>, CryptoError> {
        let encryption = self.state_of(room_id, StateEventType::RoomEncryption);
        match encryption.await? {
            None if self.is_known_encrypted(room_id).await? => {
                Err(CryptoError::RoomEncryptionLost(room_id.to_owned()))
            }
            encryption => Ok(encryption),
        }
    }

    async fn is_known_encrypted(&self, room_id: &RoomId) -> Result<bool, CryptoError> {
        let room_id = room_id.to_owned();
        let room = self.store.read(move |tx| tx.room(&room_id)).await?;
        Ok(room.is_some_and(|room| room.encrypted))
    }

    async fn share_room_key(
        &self,
        outgoing: &OutgoingRequests,
        room_id: &RoomId,
        encryption: RoomEncryptionEventContent,
    ) -> Result<(), CryptoError> {
        let users = self.active_members(room_id).await?;
        let visibility = self
            .state_of::<RoomHistoryVisibilityEventContent>(
                room_id,
                StateEventType::RoomHistoryVisibility,
            )
            .await?
            .map_or(HistoryVisibility::Shared, |content| {
                content.history_visibility
            });
        outgoing
            .query_users(users.iter().map(|user| &**user))
            .await?;
        outgoing
            .establish_sessions(users.iter().map(|user| &**user))
            .await?;
        let settings = EncryptionSettings::new(encryption, visibility, CollectStrategy::default());
        let guard = self.driver.guard().await?;
        let requests = guard
            .share_room_key(room_id, users.iter().map(|user| &**user), settings)
            .await?;
        drop(guard);
        for request in requests {
            outgoing.deliver_to_device(&request).await?;
        }
        Ok(())
    }

    /// Who the room key has to reach, also the invited: a verification in a
    /// new direct room starts before the other user joins.
    async fn active_members(&self, room_id: &RoomId) -> Result<BTreeSet<OwnedUserId>, CryptoError> {
        let request = get_member_events::v3::Request::new(room_id.to_owned());
        let response = self.net.send(request).await?;
        Ok(response
            .chunk
            .iter()
            .filter_map(|event| event.deserialize_as_unchecked::<RoomMemberEvent>().ok())
            .filter(|event| {
                matches!(
                    event.membership(),
                    MembershipState::Join | MembershipState::Invite
                )
            })
            .map(|event| event.state_key().clone())
            .collect())
    }
}

fn is_not_found(error: &NetError) -> bool {
    error.api_kind() == Some(&ErrorKind::NotFound)
}
