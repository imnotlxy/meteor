//! Olm-encrypted to-device messages of the account's own making, such as the
//! media keys of calls, and who may be trusted with them.
//!
//! Both ways, as [`key_trust`] alone decides: a device its owner cross-signed
//! is trusted, and so is any device of a user without a cross-signing
//! identity, as unverified, which Element's clients exchange keys with too.
//! Only a device its owner could have signed and didn't is turned away. A
//! sender the machine knows too little of, as one whose keys it hasn't
//! fetched yet or whose signature it hasn't seen, has its keys fetched again
//! before it is turned away.

use super::{driver::CryptoError, security::Security};
use matrix_sdk_common::deserialized_responses::{AlgorithmInfo, EncryptionInfo};
use matrix_sdk_crypto::{
    CollectStrategy, Device, OlmError, OlmMachine, types::events::room::encrypted::EncryptedEvent,
};
use meteor_net::SendOptions;
use ruma::{
    DeviceId, OwnedDeviceId, OwnedUserId, RoomId, TransactionId,
    api::client::to_device::send_event_to_device, events::AnyToDeviceEventContent, serde::Raw,
    to_device::DeviceIdOrAllDevices,
};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    iter,
};

const ENCRYPTED: &str = "m.room.encrypted";

/// A device of some user.
pub type DeviceOf = (OwnedUserId, OwnedDeviceId);

/// How far a device is trusted with keys.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyTrust {
    /// Its owner cross-signed it.
    CrossSigned,
    /// Its owner has no cross-signing identity, so nothing tells it from a
    /// device the server made up.
    Unverified,
}

/// How far keys may go to `device`, and be taken from it, if at all: the
/// one place that says so.
pub fn key_trust(cross_signed_by_owner: bool, owner_has_identity: bool) -> Option<KeyTrust> {
    match (cross_signed_by_owner, owner_has_identity) {
        (true, _) => Some(KeyTrust::CrossSigned),
        (false, false) => Some(KeyTrust::Unverified),
        (false, true) => None,
    }
}

async fn trust_in(machine: &OlmMachine, device: &Device) -> Result<Option<KeyTrust>, CryptoError> {
    let owner_has_identity = machine
        .get_identity(device.user_id(), None)
        .await?
        .is_some();
    Ok(key_trust(
        device.is_cross_signed_by_owner(),
        owner_has_identity,
    ))
}

impl Security {
    /// Sends `content` as an `event_type` to-device message, Olm-encrypted for
    /// each of `devices` that [`key_trust`] lets have it and the machine
    /// knows. Returns those it went to.
    ///
    /// The lease is only held for encrypting, which moves the Olm sessions
    /// on, and not for the sending. Only rate limits are waited out, for as
    /// long as the server asks: any other failure is the caller's.
    pub async fn send_encrypted_to_devices(
        &self,
        event_type: &str,
        content: &Value,
        devices: &BTreeSet<DeviceOf>,
    ) -> Result<BTreeSet<DeviceOf>, CryptoError> {
        let users: BTreeSet<OwnedUserId> = devices.iter().map(|(user, _)| user.clone()).collect();
        if users.is_empty() {
            return Ok(BTreeSet::new());
        }
        self.outgoing.query_unknown_devices(&users).await?;
        self.outgoing
            .establish_sessions(users.iter().map(AsRef::as_ref))
            .await?;
        let encrypted = self.encrypt_for_devices(event_type, content, devices).await;
        let (messages, reached) = encrypted.map_err(|error| match self.driver.lost_turn() {
            true => CryptoError::Outrun,
            false => error,
        })?;
        if reached.is_empty() {
            return Ok(reached);
        }
        let request = send_event_to_device::v3::Request::new_raw(
            ENCRYPTED.into(),
            TransactionId::new(),
            messages,
        );
        self.net
            .send_with(request, SendOptions::waiting_out_rate_limits())
            .await?;
        Ok(reached)
    }

    async fn encrypt_for_devices(
        &self,
        event_type: &str,
        content: &Value,
        devices: &BTreeSet<DeviceOf>,
    ) -> Result<(Messages, BTreeSet<DeviceOf>), CryptoError> {
        let mut messages = Messages::new();
        let mut reached = BTreeSet::new();
        let guard = self.driver.guard_between_syncs().await?;
        for (user_id, device_id) in devices {
            let Some(device) = guard.get_device(user_id, device_id, None).await? else {
                continue;
            };
            if trust_in(&guard, &device).await?.is_none() {
                continue;
            }
            let encrypted = device
                .encrypt_event_raw(event_type, content, CollectStrategy::AllDevices)
                .await;
            let encrypted = match encrypted {
                Ok(encrypted) => encrypted,
                Err(OlmError::Withheld(_) | OlmError::MissingSession) => continue,
                Err(error) => return Err(error.into()),
            };
            messages.entry(user_id.clone()).or_default().insert(
                DeviceIdOrAllDevices::DeviceId(device_id.clone()),
                encrypted.cast_unchecked(),
            );
            reached.insert((user_id.clone(), device_id.clone()));
        }
        Ok((messages, reached))
    }

    /// The device that sent an Olm-decrypted to-device message with `info`,
    /// and how far it is trusted, if [`key_trust`] lets keys come from it.
    /// `claimed` is the device the message itself names, which stands in for
    /// one the machine could not tell when decrypting, as long as its key is
    /// the one the message came under.
    pub async fn trusted_sender(
        &self,
        info: &EncryptionInfo,
        claimed: Option<&DeviceId>,
    ) -> Result<Option<(OwnedDeviceId, KeyTrust)>, CryptoError> {
        let AlgorithmInfo::OlmV1Curve25519AesSha2 {
            curve25519_public_key_base64: sender_key,
        } = &info.algorithm_info
        else {
            return Ok(None);
        };
        let Some(device_id) = info.sender_device.as_deref().or(claimed) else {
            return Ok(None);
        };
        let vouched = async |machine: &OlmMachine| -> Result<_, CryptoError> {
            let Some(device) = machine.get_device(&info.sender, device_id, None).await? else {
                return Ok(None);
            };
            let same_key = device
                .curve25519_key()
                .is_some_and(|key| key.to_base64() == *sender_key);
            if !same_key {
                return Ok(None);
            }
            Ok(trust_in(machine, &device)
                .await?
                .map(|trust| (device_id.to_owned(), trust)))
        };
        if let Some(trusted) = vouched(&self.driver.machine()).await? {
            return Ok(Some(trusted));
        }
        self.outgoing
            .query_users(iter::once(info.sender.as_ref()))
            .await?;
        vouched(&self.driver.machine()).await
    }

    /// The user that sent the Megolm-encrypted `event` of `room_id`, and its
    /// device if the machine can tell it, as the session the event is under
    /// vouches for them now.
    pub async fn megolm_sender(
        &self,
        room_id: &RoomId,
        event: &Raw<EncryptedEvent>,
    ) -> Result<(OwnedUserId, Option<OwnedDeviceId>), CryptoError> {
        // Working it out may store what the session's sender turned out to be.
        let guard = self.driver.guard().await?;
        let info = guard.get_room_event_encryption_info(event, room_id).await?;
        Ok((info.sender.clone(), info.sender_device.clone()))
    }
}

type Messages = BTreeMap<OwnedUserId, BTreeMap<DeviceIdOrAllDevices, Raw<AnyToDeviceEventContent>>>;
