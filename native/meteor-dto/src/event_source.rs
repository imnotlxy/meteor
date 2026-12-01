use crate::Dart;
use serde::Serialize;

/// An event as the store holds it, for the developer options' "View source".
#[derive(Debug, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct EventSourceData {
    pub event_id: String,
    pub room_id: String,
    pub sender: String,
    #[dart(name = "timestamp", reads_as = "DateTime")]
    pub timestamp_millis: u64,
    /// The event as it came from the server, indented; `m.room.encrypted`
    /// for an encrypted one.
    pub json: String,
    /// The clear event of an encrypted one, indented.
    pub decrypted_json: Option<String>,
    /// Why an encrypted event has no [`Self::decrypted_json`].
    pub decryption_failure: Option<DecryptionFailureData>,
}

/// Why an encrypted event could not be decrypted.
#[derive(Debug, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    tag = "kind"
)]
#[dart(external = "models/event_source.dart")]
pub enum DecryptionFailureData {
    /// The key of its session has not reached this device.
    MissingKey {
        session_id: Option<String>,
    },
    /// The sender's device declined to share the key, with the code it gave,
    /// e.g. `m.unverified`.
    Withheld {
        code: String,
    },
    /// The key this device has starts after this message.
    UnknownMessageIndex,
    MalformedEvent,
    /// The key is there but does not open the message.
    DecryptionFailed,
    /// The decrypted content is no valid event.
    InvalidPayload,
    MismatchedIdentityKeys,
    SenderNotTrusted,
    /// A redaction removed the ciphertext.
    Redacted,
    Unknown,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn serializes_as_the_dart_model_reads_it() {
        let source = EventSourceData {
            event_id: "$e".to_owned(),
            room_id: "!r".to_owned(),
            sender: "@s".to_owned(),
            timestamp_millis: 5,
            json: "{}".to_owned(),
            decrypted_json: None,
            decryption_failure: Some(DecryptionFailureData::MissingKey {
                session_id: Some("S1".to_owned()),
            }),
        };
        assert_eq!(
            serde_json::to_value(&source).ok(),
            Some(json!({
                "eventId": "$e",
                "roomId": "!r",
                "sender": "@s",
                "timestampMillis": 5,
                "json": "{}",
                "decryptedJson": null,
                "decryptionFailure": { "kind": "missingKey", "sessionId": "S1" },
            }))
        );
        assert_eq!(
            serde_json::to_value(DecryptionFailureData::Withheld {
                code: "m.unverified".to_owned()
            })
            .ok(),
            Some(json!({ "kind": "withheld", "code": "m.unverified" }))
        );
        assert_eq!(
            serde_json::to_value(DecryptionFailureData::UnknownMessageIndex).ok(),
            Some(json!({ "kind": "unknownMessageIndex" }))
        );
    }
}
