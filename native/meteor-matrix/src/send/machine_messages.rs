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
//!
//! The sticky and delayed events of calls go out the same way, through
//! requests of their own: see [`MachineMessages::send_through`].

use super::{
    limits::{LimitScope, RoomGates, crypto_net_error, plain_net_error},
    pipeline::{KeyMembers, Recipients},
};
use crate::{
    crypto::{CryptoError, HoldBack, OutgoingRequests, RoomEvents},
    rooms::is_known_encrypted,
};
use futures_util::future::BoxFuture;
use meteor_net::{AuthInput, EndpointFailure, Net, NetError, PathInput};
use meteor_store::Store;
use ruma::{
    OwnedTransactionId, OwnedUserId, RoomId, UserId,
    api::{
        OutgoingRequest,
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

type Members = BTreeSet<OwnedUserId>;

/// Sends one message at a time, as the steps of a verification have to arrive
/// in order.
pub struct MachineMessages {
    net: Net,
    store: Arc<Store>,
    gates: Arc<RoomGates>,
    sending: Mutex<()>,
    asks_for_devices: bool,
}

impl RoomEvents for MachineMessages {
    fn send<'a>(
        &'a self,
        outgoing: &'a OutgoingRequests,
        verifying: Option<&'a UserId>,
        room_id: &'a RoomId,
        event_type: &'a str,
        content: Raw<AnyMessageLikeEventContent>,
        txn_id: OwnedTransactionId,
    ) -> BoxFuture<'a, Result<send_message_event::v3::Response, CryptoError>> {
        Box::pin(async move {
            let _turn = self.sending.lock().await;
            let hold_back = HoldBack::AllButTheVerified(verifying.map(ToOwned::to_owned));
            let (event_type, content) = self
                .prepared(outgoing, room_id, hold_back, event_type, content)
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
            asks_for_devices: false,
        }
    }

    /// For a process that doesn't sync, and so hears of no device that came
    /// or went: it asks the server for the devices of everyone in the room
    /// before each message.
    pub(crate) fn asking_for_devices(mut self) -> Self {
        self.asks_for_devices = true;
        self
    }

    /// Sends `content` through the request `request` makes of the type and
    /// content to send, which are those of an encrypted event in an encrypted
    /// room. Unlike [`RoomEvents::send`], it doesn't wait for another to go
    /// first.
    pub(crate) async fn send_through<R>(
        &self,
        outgoing: &OutgoingRequests,
        room_id: &RoomId,
        event_type: &str,
        content: Raw<AnyMessageLikeEventContent>,
        request: impl FnOnce(MessageLikeEventType, Raw<AnyMessageLikeEventContent>) -> R,
    ) -> Result<R::IncomingResponse, CryptoError>
    where
        R: OutgoingRequest + Clone,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        let hold_back = HoldBack::EveryChangedIdentity;
        let (event_type, content) = self
            .prepared(outgoing, room_id, hold_back, event_type, content)
            .await?;
        let request = request(event_type, content);
        let sent = self
            .gates
            .past_limits(LimitScope::Events, plain_net_error, || {
                self.net.send(request.clone())
            })
            .await?;
        Ok(sent)
    }

    /// Whether a message to the room goes out encrypted, as the server has
    /// it now.
    pub(crate) async fn encrypts(&self, room_id: &RoomId) -> Result<bool, CryptoError> {
        Ok(self.encryption_of(room_id).await?.is_some())
    }

    /// Sends `request`, which carries nothing to encrypt, like a state event,
    /// past the same rate limits as the messages.
    pub(crate) async fn send_plain<R>(&self, request: R) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest + Clone,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        self.gates
            .past_limits(LimitScope::Events, plain_net_error, || {
                self.net.send(request.clone())
            })
            .await
    }

    async fn prepared(
        &self,
        outgoing: &OutgoingRequests,
        room_id: &RoomId,
        hold_back: HoldBack,
        event_type: &str,
        content: Raw<AnyMessageLikeEventContent>,
    ) -> Result<(MessageLikeEventType, Raw<AnyMessageLikeEventContent>), CryptoError> {
        let _key_turn = self.gates.key_turn(room_id).await;
        let Some(encryption) = self.encryption_of(room_id).await? else {
            return Ok((event_type.into(), content));
        };
        let visibility = self
            .state_of::<RoomHistoryVisibilityEventContent>(
                room_id,
                StateEventType::RoomHistoryVisibility,
            )
            .await?
            .map_or(HistoryVisibility::Shared, |content| {
                content.history_visibility
            });
        let (joined, invited) = self.members(room_id).await?;
        let members = KeyMembers { joined, invited };
        let Recipients { users, settings } = members.recipients(encryption, visibility);
        if self.asks_for_devices {
            outgoing
                .query_users(users.iter().map(AsRef::as_ref))
                .await?;
        }
        let encrypted = self
            .gates
            .past_limits(LimitScope::ToDevice, crypto_net_error, || {
                outgoing.encrypt_for(
                    room_id,
                    &users,
                    settings.clone(),
                    hold_back.clone(),
                    event_type,
                    &content,
                )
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

    /// The joined and the invited, as the server has them now: a verification
    /// in a new direct room starts before the other user joins.
    async fn members(&self, room_id: &RoomId) -> Result<(Members, Members), CryptoError> {
        let request = get_member_events::v3::Request::new(room_id.to_owned());
        let response = self.net.send(request).await?;
        let members: Vec<_> = response
            .chunk
            .iter()
            .filter_map(|event| event.deserialize_as_unchecked::<SyncRoomMemberEvent>().ok())
            .collect();
        let with = |membership: MembershipState| {
            let members = members
                .iter()
                .filter(|event| event.membership() == &membership);
            members.map(|event| event.state_key().clone()).collect()
        };
        Ok((with(MembershipState::Join), with(MembershipState::Invite)))
    }
}

fn is_not_found(error: &NetError) -> bool {
    error.api_kind() == Some(&ErrorKind::NotFound)
}
