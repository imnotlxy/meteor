//! The way into rooms for what the machine sends, which are the steps of
//! verifications, encrypted like anything else in an encrypted room.
//!
//! These don't go through rows: they belong to a verification under way, which
//! doesn't outlive this run, so a restart has nothing left to send. They do go
//! through the same gates as the rows of the room, as the room has one key.
//!
//! Only a handful of these go out per verification, so everything is asked
//! of the server each time rather than taken from what sync stored: a room
//! this device just created isn't there yet.

use super::limits::{LimitScope, RoomGates, crypto_net_error, plain_net_error};
use crate::{
    crypto::{CryptoError, OutgoingRequests, RoomEvents},
    rooms::is_known_encrypted,
};
use futures_util::future::BoxFuture;
use matrix_sdk_crypto::{CollectStrategy, EncryptionSettings};
use meteor_net::{Net, NetError};
use meteor_store::Store;
use ruma::{
    OwnedTransactionId, OwnedUserId, RoomId,
    api::{
        client::{
            membership::get_member_events, message::send_message_event,
            state::get_state_event_for_key,
        },
        error::ErrorKind,
    },
    events::{
        AnyMessageLikeEventContent, MessageLikeEventType, StateEventType,
        room::{
            encryption::RoomEncryptionEventContent,
            history_visibility::{HistoryVisibility, RoomHistoryVisibilityEventContent},
            member::{MembershipState, SyncRoomMemberEvent},
        },
    },
    serde::Raw,
};
use std::{collections::BTreeSet, sync::Arc};
use tokio::sync::Mutex;

/// Sends one message at a time, as the steps of a verification have to arrive
/// in order.
pub struct MachineMessages {
    net: Net,
    store: Arc<Store>,
    gates: Arc<RoomGates>,
    sending: Mutex<()>,
}

impl RoomEvents for MachineMessages {
    fn send<'a>(
        &'a self,
        outgoing: &'a OutgoingRequests,
        room_id: &'a RoomId,
        event_type: &'a str,
        content: Raw<AnyMessageLikeEventContent>,
        txn_id: OwnedTransactionId,
    ) -> BoxFuture<'a, Result<send_message_event::v3::Response, CryptoError>> {
        Box::pin(async move {
            let _turn = self.sending.lock().await;
            let (event_type, content) = self
                .prepared(outgoing, room_id, event_type, content)
                .await?;
            let request = send_message_event::v3::Request::new_raw(
                room_id.to_owned(),
                txn_id,
                event_type,
                content,
            );
            let sent = self
                .gates
                .past_limits(LimitScope::Events, plain_net_error, || {
                    self.net.send(request.clone())
                })
                .await?;
            Ok(sent)
        })
    }
}

impl MachineMessages {
    pub fn new(net: Net, store: Arc<Store>, gates: Arc<RoomGates>) -> Self {
        Self {
            net,
            store,
            gates,
            sending: Mutex::default(),
        }
    }

    async fn prepared(
        &self,
        outgoing: &OutgoingRequests,
        room_id: &RoomId,
        event_type: &str,
        content: Raw<AnyMessageLikeEventContent>,
    ) -> Result<(MessageLikeEventType, Raw<AnyMessageLikeEventContent>), CryptoError> {
        let _key_turn = self.gates.key_turn(room_id).await;
        let Some(encryption) = self.encryption_of(room_id).await? else {
            return Ok((event_type.into(), content));
        };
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
        let settings = EncryptionSettings::new(encryption, visibility, CollectStrategy::default());
        let encrypted = self
            .gates
            .past_limits(LimitScope::ToDevice, crypto_net_error, || {
                outgoing.encrypt_for(room_id, &users, settings.clone(), event_type, &content)
            })
            .await?;
        Ok((
            MessageLikeEventType::RoomEncrypted,
            encrypted.cast_unchecked(),
        ))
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
            None if self.known_to_be_encrypted(room_id).await? => {
                Err(CryptoError::RoomEncryptionLost(room_id.to_owned()))
            }
            encryption => Ok(encryption),
        }
    }

    async fn known_to_be_encrypted(&self, room_id: &RoomId) -> Result<bool, CryptoError> {
        let room_id = room_id.to_owned();
        let known = self.store.read(move |tx| is_known_encrypted(tx, &room_id));
        Ok(known.await?)
    }

    /// Who the room key has to reach, also the invited: a verification in a
    /// new direct room starts before the other user joins.
    async fn active_members(&self, room_id: &RoomId) -> Result<BTreeSet<OwnedUserId>, CryptoError> {
        let request = get_member_events::v3::Request::new(room_id.to_owned());
        let response = self.net.send(request).await?;
        Ok(response
            .chunk
            .iter()
            .filter_map(|event| event.deserialize_as_unchecked::<SyncRoomMemberEvent>().ok())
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
