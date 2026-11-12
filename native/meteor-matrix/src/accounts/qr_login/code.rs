//! What a QR code for signing in says. A 2024 code is read and written by
//! `matrix-sdk-crypto`; an MSC4388 code here, as the proposal has it now,
//! with one byte for the length of each field, where the crate still has two.

use matrix_sdk_crypto::types::qr_login::{
    Msc4108IntentData, QrCodeData, QrCodeIntent, QrCodeIntentData,
};
use matrix_sdk_crypto::vodozemac::Curve25519PublicKey;
use url::Url;

const MSC4388_PREFIX: &[u8] = b"IO_ELEMENT_MSC4388";
const MSC4388_TYPE: u8 = 0x03;
const FROM_NEW_DEVICE: u8 = 0x00;
const FROM_EXISTING_DEVICE: u8 = 0x01;

#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub(super) enum CodeError {
    #[error("the QR code is not one for signing in")]
    NotALoginCode,
    /// A session or a homeserver whose name the code has no room for.
    #[error("a field is too long for a QR code")]
    FieldTooLong,
}

/// An MSC4388 code.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct SequencedCode {
    pub(super) from_new_device: bool,
    pub(super) public_key: Curve25519PublicKey,
    pub(super) rendezvous_id: String,
    /// The homeserver's address as the code spells it, which both devices
    /// authenticate byte for byte, and not as a URL parser would write it.
    pub(super) base_url: String,
}

impl SequencedCode {
    pub(super) fn to_bytes(&self) -> Result<Vec<u8>, CodeError> {
        let intent = if self.from_new_device {
            FROM_NEW_DEVICE
        } else {
            FROM_EXISTING_DEVICE
        };
        let mut code = MSC4388_PREFIX.to_vec();
        code.extend([MSC4388_TYPE, intent]);
        code.extend(self.public_key.as_bytes());
        for field in [&self.rendezvous_id, &self.base_url] {
            let length = u8::try_from(field.len()).map_err(|_| CodeError::FieldTooLong)?;
            code.push(length);
            code.extend(field.as_bytes());
        }
        Ok(code)
    }

    fn read(fields: &[u8]) -> Option<Self> {
        let (&[kind, intent], fields) = fields.split_first_chunk::<2>()?;
        if kind != MSC4388_TYPE {
            return None;
        }
        let from_new_device = match intent {
            FROM_NEW_DEVICE => true,
            FROM_EXISTING_DEVICE => false,
            _ => return None,
        };
        let (key, fields) = fields.split_first_chunk::<{ Curve25519PublicKey::LENGTH }>()?;
        let (rendezvous_id, fields) = length_prefixed(fields)?;
        let (base_url, _) = length_prefixed(fields)?;
        if rendezvous_id.is_empty() || Url::parse(&base_url).is_err() {
            return None;
        }
        Some(Self {
            from_new_device,
            public_key: Curve25519PublicKey::from_bytes(*key),
            rendezvous_id,
            base_url,
        })
    }
}

fn length_prefixed(bytes: &[u8]) -> Option<(String, &[u8])> {
    let (&length, rest) = bytes.split_first()?;
    let (field, rest) = rest.split_at_checked(length.into())?;
    Some((String::from_utf8(field.to_vec()).ok()?, rest))
}

/// A QR code that was scanned.
pub(super) enum Scanned {
    Etag(QrCodeData),
    Sequenced(SequencedCode),
}

impl Scanned {
    pub(super) fn read(bytes: &[u8]) -> Result<Self, CodeError> {
        if let Some(fields) = bytes.strip_prefix(MSC4388_PREFIX) {
            return SequencedCode::read(fields)
                .map(Self::Sequenced)
                .ok_or(CodeError::NotALoginCode);
        }
        match QrCodeData::from_bytes(bytes) {
            Ok(code) if matches!(code.intent_data(), QrCodeIntentData::Msc4108 { .. }) => {
                Ok(Self::Etag(code))
            }
            _ => Err(CodeError::NotALoginCode),
        }
    }

    pub(super) fn is_from_new_device(&self) -> bool {
        match self {
            Self::Etag(code) => code.intent() == QrCodeIntent::Login,
            Self::Sequenced(code) => code.from_new_device,
        }
    }

    /// The server a 2024 code of an existing device names.
    pub(super) fn server_name(&self) -> Option<&str> {
        match self {
            Self::Etag(code) => match code.intent_data() {
                QrCodeIntentData::Msc4108 {
                    data: Msc4108IntentData::Reciprocate { server_name },
                    ..
                } => Some(server_name),
                _ => None,
            },
            Self::Sequenced(_) => None,
        }
    }
}

#[cfg(test)]
#[path = "code_tests.rs"]
mod tests;
