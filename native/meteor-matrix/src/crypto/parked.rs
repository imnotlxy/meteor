//! Call media keys that a process other than the app took in, kept for the
//! app: the notification process takes in every to-device message waiting on
//! the server, and the server sends none of them again.
//!
//! They wait in the crypto store, next to the Olm sessions they came under and
//! as safe as those, written and taken under the lease. Only the latest key of
//! each sender, membership and index waits, and the app takes them all with
//! its next round, where they reach the call they are for, or nothing if it is
//! over.

use super::driver::CryptoError;
use crate::rtc::KeyMessage;
use matrix_sdk_common::deserialized_responses::{
    AlgorithmInfo, EncryptionInfo, ProcessedToDeviceEvent,
};
use matrix_sdk_crypto::OlmMachine;
use ruma::{events::AnyToDeviceEvent, serde::Raw};
use serde::{Deserialize, Serialize};
use serde_json::Value;

const PARKED_CALL_KEYS: &str = "meteor.parked-call-media-keys";

#[derive(Serialize, Deserialize)]
struct Parked {
    event: Raw<AnyToDeviceEvent>,
    info: EncryptionInfo,
}

#[derive(Deserialize)]
struct Envelope {
    #[serde(rename = "type")]
    event_type: String,
    #[serde(default)]
    content: Value,
}

/// What tells two keys apart: the latest under the same slot is the one that
/// counts.
type Slot = (String, String, String, String, String, u8);

impl Parked {
    fn slot(&self) -> Option<Slot> {
        let envelope: Envelope = self.event.deserialize_as_unchecked().ok()?;
        let message = KeyMessage::parse(&envelope.event_type, &envelope.content)?;
        let sender_key = match &self.info.algorithm_info {
            AlgorithmInfo::OlmV1Curve25519AesSha2 {
                curve25519_public_key_base64,
            } => curve25519_public_key_base64.clone(),
            _ => return None,
        };
        Some((
            self.info.sender.to_string(),
            sender_key,
            envelope.event_type,
            message.room_id,
            message.member_id,
            message.key.index,
        ))
    }
}

/// Keeps the call media keys among `events` for the app.
pub(super) async fn park_call_keys(
    machine: &OlmMachine,
    events: &[ProcessedToDeviceEvent],
) -> Result<(), CryptoError> {
    let fresh: Vec<Parked> = events
        .iter()
        .filter_map(|event| match event {
            ProcessedToDeviceEvent::Decrypted {
                raw,
                encryption_info,
            } => Some(Parked {
                event: raw.clone(),
                info: encryption_info.clone(),
            }),
            _ => None,
        })
        .filter(|parked| parked.slot().is_some())
        .collect();
    if fresh.is_empty() {
        return Ok(());
    }
    let mut parked = read(machine).await?;
    parked.extend(fresh);
    let mut latest: Vec<Parked> = Vec::new();
    for key in parked.into_iter().rev() {
        let slot = key.slot();
        if latest.iter().all(|kept| kept.slot() != slot) {
            latest.push(key);
        }
    }
    latest.reverse();
    let bytes = serde_json::to_vec(&latest)?;
    machine
        .store()
        .set_custom_value(PARKED_CALL_KEYS, bytes)
        .await?;
    Ok(())
}

/// The call media keys kept for the app, oldest first, which are kept no
/// longer.
pub(super) async fn take_parked_call_keys(
    machine: &OlmMachine,
) -> Result<Vec<ProcessedToDeviceEvent>, CryptoError> {
    let parked = read(machine).await?;
    if parked.is_empty() {
        return Ok(Vec::new());
    }
    machine
        .store()
        .remove_custom_value(PARKED_CALL_KEYS)
        .await?;
    Ok(parked
        .into_iter()
        .map(|parked| ProcessedToDeviceEvent::Decrypted {
            raw: parked.event,
            encryption_info: parked.info,
        })
        .collect())
}

async fn read(machine: &OlmMachine) -> Result<Vec<Parked>, CryptoError> {
    let Some(bytes) = machine.store().get_custom_value(PARKED_CALL_KEYS).await? else {
        return Ok(Vec::new());
    };
    match serde_json::from_slice(&bytes) {
        Ok(parked) => Ok(parked),
        Err(error) => {
            eprintln!("meteor: dropping unreadable parked call media keys: {error}");
            Ok(Vec::new())
        }
    }
}

#[cfg(test)]
#[path = "parked_tests.rs"]
mod tests;
