//! One attempt to get a row to the server, which starts from the row's clear
//! content every time.

use super::{
    limits::{LimitScope, crypto_net_error, plain_net_error},
    queue::SendQueue,
    request::{ChangedIdentity, QueuedRequest, SendFailure},
};
use crate::{
    crypto::{CryptoError, HoldBack, pause},
    rooms::{is_known_encrypted, stored_encryption},
    runtime::{MembersError, Session, reload_members_in_key_turn, settle_room_encryption},
};
use futures_util::future::BoxFuture;
use matrix_sdk_crypto::{
    CollectStrategy, EncryptionSettings, OlmError, SessionRecipientCollectionError,
};
use meteor_faults::crash_point;
use meteor_net::{NetError, SendOptions, SessionValidity};
use meteor_store::{ReadTx, RoomEncryption, SendKind, SendRow, StoreError};
use ruma::{
    OwnedEventId, OwnedUserId, RoomId, TransactionId,
    api::{
        client::{
            message::send_message_event, redact::redact_event, state::get_state_event_for_key,
        },
        error::ErrorKind,
    },
    events::{
        AnyMessageLikeEventContent, MessageLikeEventType, StateEventType,
        room::{
            encryption::RoomEncryptionEventContent,
            history_visibility::{HistoryVisibility, RoomHistoryVisibilityEventContent},
            member::MembershipState,
        },
    },
    serde::Raw,
};
use serde_json::Value;
use std::{collections::BTreeSet, sync::Arc};

const PAYLOAD_TOO_LARGE: u16 = 413;

/// Why media did not reach the server.
#[derive(Debug)]
pub enum UploadError {
    Net(NetError),
    /// Going again won't help.
    Failed(SendFailure),
}

impl From<NetError> for UploadError {
    fn from(error: NetError) -> Self {
        Self::Net(error)
    }
}

/// Uploads the media of a row of [`SendKind::Upload`].
pub trait MediaUploader: Send + Sync {
    /// The fields the event of the media gets, which replace what it says
    /// so far, down to a null taking a field out. Sending again goes through
    /// here again, so this is free to find what it uploaded before.
    fn upload<'a>(
        &'a self,
        room_id: &'a RoomId,
        request: &'a Value,
    ) -> BoxFuture<'a, Result<Value, UploadError>>;
}

/// For a process that has no way to read media from.
pub struct NoUploader;

impl MediaUploader for NoUploader {
    fn upload<'a>(
        &'a self,
        _room_id: &'a RoomId,
        _request: &'a Value,
    ) -> BoxFuture<'a, Result<Value, UploadError>> {
        Box::pin(std::future::ready(Err(NetError::NotSignedIn.into())))
    }
}

/// What came of an attempt that got through.
#[derive(Debug)]
pub(super) enum Delivered {
    Event(OwnedEventId),
    Media(Value),
}

/// Why an attempt ended early.
#[derive(Debug)]
pub(super) enum Stopped {
    /// Nothing says it won't work next time.
    Waits,
    Failed(SendFailure),
    /// The account is going away, and the row with it, until the next start.
    Ended,
}

fn stopped_by_server(error: &NetError) -> Stopped {
    let session_over = matches!(error.session_validity(), SessionValidity::Invalid);
    if error.is_transient() || session_over || error.is_unknown_token() {
        return Stopped::Waits;
    }
    let too_large = error
        .status()
        .is_some_and(|status| status.as_u16() == PAYLOAD_TOO_LARGE);
    Stopped::Failed(match error.api_kind() {
        Some(ErrorKind::Forbidden) => SendFailure::Forbidden,
        Some(ErrorKind::TooLarge) => SendFailure::TooLarge,
        _ if too_large => SendFailure::TooLarge,
        _ => SendFailure::Refused,
    })
}

impl From<NetError> for Stopped {
    fn from(error: NetError) -> Self {
        stopped_by_server(&error)
    }
}

impl From<UploadError> for Stopped {
    fn from(error: UploadError) -> Self {
        match error {
            UploadError::Net(error) => stopped_by_server(&error),
            UploadError::Failed(failure) => Self::Failed(failure),
        }
    }
}

impl From<StoreError> for Stopped {
    fn from(error: StoreError) -> Self {
        eprintln!("meteor: the send queue could not read the store: {error}");
        Self::Waits
    }
}

impl From<CryptoError> for Stopped {
    fn from(error: CryptoError) -> Self {
        match error {
            CryptoError::Net(error) => stopped_by_server(&error),
            CryptoError::ShuttingDown | CryptoError::Closed => Self::Ended,
            CryptoError::ConnectionBusy | CryptoError::ConnectionMovedOn | CryptoError::Outrun => {
                Self::Waits
            }
            CryptoError::State(error) => error.into(),
            error => {
                eprintln!("meteor: encrypting failed: {error}");
                Self::Failed(SendFailure::Encryption)
            }
        }
    }
}

impl From<MembersError> for Stopped {
    fn from(error: MembersError) -> Self {
        match error {
            MembersError::Crypto(error) => error.into(),
            MembersError::Store(error) => error.into(),
            MembersError::Net(error) => error.into(),
        }
    }
}

/// What the room says about who gets to read a message.
pub(super) struct Recipients {
    pub(super) users: BTreeSet<OwnedUserId>,
    pub(super) settings: EncryptionSettings,
}

/// The members of an encrypted room who may get its key, from the store for
/// the queue and from the server for what the machine sends.
pub(super) struct KeyMembers {
    pub(super) joined: BTreeSet<OwnedUserId>,
    pub(super) invited: BTreeSet<OwnedUserId>,
}

impl KeyMembers {
    /// Invited members read from their invite on, unless the room says they
    /// have to join for that.
    pub(super) fn recipients(
        mut self,
        encryption: RoomEncryptionEventContent,
        visibility: HistoryVisibility,
    ) -> Recipients {
        if visibility != HistoryVisibility::Joined {
            self.joined.append(&mut self.invited);
        }
        let strategy = CollectStrategy::default();
        Recipients {
            users: self.joined,
            settings: EncryptionSettings::new(encryption, visibility, strategy),
        }
    }
}

/// What the store knows of an encrypted room with all its members.
struct EncryptedRoom {
    members: KeyMembers,
    /// A room this account just created has none until its first sync.
    encryption: Option<RoomEncryptionEventContent>,
    visibility: HistoryVisibility,
}

/// What the store says about sending to a room.
enum RoomForSending {
    NotJoined,
    Clear,
    /// A room can only go out in the clear once it is proven to be unencrypted.
    EncryptionUnknown,
    /// A list that misses somebody leaves them out of the key, for good.
    MembersUnknown,
    Encrypted(EncryptedRoom),
}

fn state_content<T: serde::de::DeserializeOwned>(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    event_type: StateEventType,
) -> Result<Option<T>, StoreError> {
    let state = tx.state_event(room_id, &event_type, "")?;
    Ok(state.and_then(|state| state.raw.get_field("content").ok().flatten()))
}

fn room_for_sending(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<RoomForSending, StoreError> {
    let Some(room) = tx.room(room_id)? else {
        return Ok(RoomForSending::NotJoined);
    };
    if room.membership != MembershipState::Join {
        return Ok(RoomForSending::NotJoined);
    }
    match stored_encryption(tx, &room)? {
        RoomEncryption::NotEncrypted => return Ok(RoomForSending::Clear),
        RoomEncryption::Unknown => return Ok(RoomForSending::EncryptionUnknown),
        RoomEncryption::Encrypted => {}
    }
    if !room.members_complete {
        return Ok(RoomForSending::MembersUnknown);
    }
    let encryption: Option<RoomEncryptionEventContent> =
        state_content(tx, room_id, StateEventType::RoomEncryption)?;
    let visibility: Option<RoomHistoryVisibilityEventContent> =
        state_content(tx, room_id, StateEventType::RoomHistoryVisibility)?;
    let visibility = visibility.map_or(HistoryVisibility::Shared, |content| {
        content.history_visibility
    });
    let members = tx.members(room_id)?;
    let with = |membership: MembershipState| {
        let members = members
            .iter()
            .filter(|member| member.membership == membership);
        members.map(|member| member.user_id.clone()).collect()
    };
    Ok(RoomForSending::Encrypted(EncryptedRoom {
        members: KeyMembers {
            joined: with(MembershipState::Join),
            invited: with(MembershipState::Invite),
        },
        encryption,
        visibility,
    }))
}

/// Puts the rows of the send queue into rooms, encrypted where they have to be.
#[derive(Clone)]
pub struct RoomMessages {
    session: Arc<Session>,
}

impl RoomMessages {
    pub fn new(session: Arc<Session>) -> Self {
        Self { session }
    }

    pub fn queue(&self) -> &Arc<SendQueue> {
        &self.session.send
    }

    pub(super) fn session(&self) -> &Arc<Session> {
        &self.session
    }

    /// Requests of the machine that come up on the way here take the same way
    /// as all others.
    /// Failing here fails the send: the row says the room is encrypted, so
    /// nothing goes out in the clear for want of the details.
    async fn encryption_on_server(
        &self,
        room_id: &RoomId,
    ) -> Result<RoomEncryptionEventContent, Stopped> {
        let request = get_state_event_for_key::v3::Request::new(
            room_id.to_owned(),
            StateEventType::RoomEncryption,
            String::new(),
        );
        let response = self
            .session
            .net
            .send_with(request, SendOptions::until_cancelled())
            .await?;
        let content = response.into_content().deserialize_as_unchecked();
        content.map_err(|_| Stopped::Failed(SendFailure::Encryption))
    }

    /// The store can't say for a room it has no state of yet, and guessing
    /// could give the key to an invited member the room keeps out. A room
    /// without this state has the default of the spec.
    async fn visibility_on_server(&self, room_id: &RoomId) -> Result<HistoryVisibility, Stopped> {
        let request = get_state_event_for_key::v3::Request::new(
            room_id.to_owned(),
            StateEventType::RoomHistoryVisibility,
            String::new(),
        );
        let answer = self
            .session
            .net
            .send_with(request, SendOptions::until_cancelled())
            .await;
        let response = match answer {
            Ok(response) => response,
            Err(error) if matches!(error.api_kind(), Some(ErrorKind::NotFound)) => {
                return Ok(HistoryVisibility::Shared);
            }
            Err(error) => return Err(error.into()),
        };
        let content = response.into_content();
        let content = content.deserialize_as_unchecked::<RoomHistoryVisibilityEventContent>();
        match content {
            Ok(content) => Ok(content.history_visibility),
            Err(_) => Err(Stopped::Failed(SendFailure::Encryption)),
        }
    }

    /// For who holds the room's key turn.
    async fn recipients(&self, room_id: &RoomId) -> Result<Option<Recipients>, Stopped> {
        loop {
            let read_room = room_id.to_owned();
            let room = self
                .session
                .store
                .read(move |tx| room_for_sending(tx, &read_room))
                .await?;
            match room {
                RoomForSending::NotJoined => {
                    return Err(Stopped::Failed(SendFailure::NotJoined));
                }
                RoomForSending::Clear => return Ok(None),
                RoomForSending::Encrypted(room) => {
                    let (encryption, visibility) = match room.encryption {
                        Some(encryption) => (encryption, room.visibility),
                        None => (
                            self.encryption_on_server(room_id).await?,
                            self.visibility_on_server(room_id).await?,
                        ),
                    };
                    return Ok(Some(room.members.recipients(encryption, visibility)));
                }
                RoomForSending::EncryptionUnknown => {
                    settle_room_encryption(&self.session, room_id, SendOptions::until_cancelled())
                        .await?;
                }
                RoomForSending::MembersUnknown => {
                    let options = SendOptions::until_cancelled();
                    reload_members_in_key_turn(&self.session, room_id, options).await?;
                }
            }
        }
    }

    /// The event as the room is to get it.
    async fn prepared(
        &self,
        room_id: &RoomId,
        event_type: &str,
        content: Raw<AnyMessageLikeEventContent>,
    ) -> Result<(MessageLikeEventType, Raw<AnyMessageLikeEventContent>), Stopped> {
        let clear = (event_type.into(), content.clone());
        let gates = self.session.send.gates();
        let _key_turn = gates.key_turn(room_id).await;
        // No client reads reactions from encrypted ones, as servers couldn't
        // aggregate them.
        if event_type == "m.reaction" {
            self.recipients(room_id).await?;
            return Ok(clear);
        }
        let Some(Recipients { users, settings }) = self.recipients(room_id).await? else {
            return Ok(clear);
        };
        let outgoing = self.session.security.outgoing();
        let encrypted = gates
            .past_limits(LimitScope::ToDevice, crypto_net_error, || {
                outgoing.encrypt_for(
                    room_id,
                    &users,
                    settings.clone(),
                    HoldBack::EveryChangedIdentity,
                    event_type,
                    &content,
                )
            })
            .await;
        let encrypted = match encrypted {
            Err(CryptoError::Olm(OlmError::SessionRecipientCollectionError(
                SessionRecipientCollectionError::VerifiedUserChangedIdentity(changed),
            ))) => return Err(self.held_back_for(room_id, changed).await),
            encrypted => encrypted?,
        };
        Ok((
            MessageLikeEventType::RoomEncrypted,
            encrypted.cast_unchecked(),
        ))
    }

    /// The names the user knows `changed` by in the room, for telling why the
    /// message waits.
    async fn held_back_for(&self, room_id: &RoomId, changed: Vec<OwnedUserId>) -> Stopped {
        let read_room = room_id.to_owned();
        let members = self
            .session
            .store
            .read(move |tx| {
                let named = changed.into_iter().map(|user_id| {
                    let member = tx.member(&read_room, &user_id)?;
                    let display_name = member.and_then(|member| member.display_name);
                    Ok(ChangedIdentity {
                        display_name: display_name
                            .unwrap_or_else(|| user_id.localpart().to_owned()),
                        user_id,
                    })
                });
                named.collect::<Result<Vec<_>, StoreError>>()
            })
            .await;
        match members {
            Ok(members) => Stopped::Failed(SendFailure::VerifiedIdentityChanged(members)),
            Err(error) => error.into(),
        }
    }

    async fn put(
        &self,
        room_id: &RoomId,
        txn_id: &TransactionId,
        event_type: &str,
        content: Raw<AnyMessageLikeEventContent>,
    ) -> Result<send_message_event::v3::Response, Stopped> {
        let (event_type, content) = self.prepared(room_id, event_type, content).await?;
        let request = send_message_event::v3::Request::new_raw(
            room_id.to_owned(),
            txn_id.to_owned(),
            event_type,
            content,
        );
        crash_point!("send.put.before");
        pause::at("send.put").await;
        let net = &self.session.net;
        let response = self
            .session
            .send
            .gates()
            .past_limits(LimitScope::Events, plain_net_error, || {
                net.send(request.clone())
            })
            .await?;
        crash_point!("send.put.after");
        Ok(response)
    }

    async fn redact(
        &self,
        row: &SendRow,
        request: &QueuedRequest,
    ) -> Result<OwnedEventId, Stopped> {
        let Some(target) = request.target_event() else {
            return Err(Stopped::Failed(SendFailure::Refused));
        };
        let mut redaction =
            redact_event::v3::Request::new(row.room_id.clone(), target.clone(), row.txn_id.clone());
        redaction.reason = request.content["reason"].as_str().map(str::to_owned);
        crash_point!("send.put.before");
        let net = &self.session.net;
        let response = self
            .session
            .send
            .gates()
            .past_limits(LimitScope::Redactions, plain_net_error, || {
                net.send(redaction.clone())
            })
            .await?;
        crash_point!("send.put.after");
        Ok(response.event_id)
    }

    /// The server told the upload that the room is encrypted, and only a sync
    /// tells this client how to encrypt for it. Until then the keys of the
    /// file wait, as they would go out in the clear.
    async fn known_to_be_encrypted(&self, room_id: &RoomId) -> Result<bool, Stopped> {
        let read_room = room_id.to_owned();
        let known = self
            .session
            .store
            .read(move |tx| is_known_encrypted(tx, &read_room))
            .await?;
        Ok(known)
    }

    /// Tries to get `row` to the server. Sending it again is safe from
    /// anywhere in here, and only that.
    pub(super) async fn attempt(&self, row: &SendRow) -> Result<Delivered, Stopped> {
        let Ok(request) = QueuedRequest::of(row) else {
            return Err(Stopped::Failed(SendFailure::Refused));
        };
        match row.kind {
            SendKind::Upload => {
                let uploader = self.session.send.uploader();
                let fields = uploader.upload(&row.room_id, &request.content).await?;
                Ok(Delivered::Media(fields))
            }
            SendKind::Redaction => Ok(Delivered::Event(self.redact(row, &request).await?)),
            SendKind::Message | SendKind::Edit | SendKind::Reaction | SendKind::PollResponse => {
                if request.holds_keys && !self.known_to_be_encrypted(&row.room_id).await? {
                    return Err(Stopped::Waits);
                }
                let content = Raw::new(&request.content)
                    .map_err(|_| Stopped::Failed(SendFailure::Refused))?
                    .cast_unchecked();
                let response = self
                    .put(&row.room_id, &row.txn_id, &request.event_type, content)
                    .await?;
                Ok(Delivered::Event(response.event_id))
            }
        }
    }
}

/// A room may have gone from under a failure like this, which only the server
/// can tell.
pub(super) fn may_have_left(failure: &SendFailure) -> bool {
    matches!(failure, SendFailure::Forbidden | SendFailure::NotJoined)
}
