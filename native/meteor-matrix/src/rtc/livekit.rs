//! How MatrixRTC names things on a LiveKit SFU (MSC4195): the LiveKit room of
//! a slot and the participant identity of a member, both hashes, so that the
//! SFU learns neither room nor user. Other members' identities are derived
//! here to tell which LiveKit participant is which member.

use ruma::{
    CanonicalJsonValue,
    serde::{
        Base64,
        base64::{Standard, UrlSafe},
    },
};
use serde::Deserialize;
use sha2::{Digest, Sha256};

/// The slot of the call modes from before slots, which the JWT service's
/// `/sfu/get` puts every call of a room in.
pub const LEGACY_SLOT_ID: &str = "m.call#ROOM";

/// The LiveKit room of the slot `slot_id` in `room_id`.
pub fn livekit_room_name(room_id: &str, slot_id: &str) -> String {
    hashed(&[room_id, slot_id])
}

/// The LiveKit identity of the member `member_id` that `sender` sent.
pub fn livekit_identity(sender: &str, member_id: &str) -> String {
    hashed(&[sender, member_id])
}

/// The LiveKit identity that `/sfu/get` gives, which clients from before
/// MSC4195 match a member against.
pub fn legacy_livekit_identity(user_id: &str, device_id: &str) -> String {
    format!("{user_id}:{device_id}")
}

/// Unpadded base64 of the SHA-256 of `parts` as a canonical JSON array.
fn hashed(parts: &[&str]) -> String {
    let array = CanonicalJsonValue::Array(
        parts
            .iter()
            .map(|part| CanonicalJsonValue::String((*part).to_owned()))
            .collect(),
    );
    Base64::<Standard>::new(Sha256::digest(array.to_string().as_bytes()).to_vec()).encode()
}

/// What a LiveKit token grants: who joins which LiveKit room. Read without
/// checking the signature, which only the SFU can.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LiveKitClaims {
    pub identity: String,
    pub room: String,
}

#[derive(Deserialize)]
struct Payload {
    sub: String,
    video: VideoGrant,
}

#[derive(Deserialize)]
struct VideoGrant {
    room: String,
}

impl LiveKitClaims {
    /// `None` if `jwt` is no JWT with an identity and a room.
    pub fn of(jwt: &str) -> Option<Self> {
        let mut parts = jwt.split('.');
        let (Some(_header), Some(payload), Some(_signature), None) =
            (parts.next(), parts.next(), parts.next(), parts.next())
        else {
            return None;
        };
        let payload = Base64::<UrlSafe>::parse(payload).ok()?;
        let payload: Payload = serde_json::from_slice(payload.as_bytes()).ok()?;
        Some(Self {
            identity: payload.sub,
            room: payload.video.room,
        })
    }
}

#[cfg(test)]
#[path = "livekit_tests.rs"]
mod tests;
