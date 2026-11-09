//! An event as the store holds it, for the developer options' "View source".

use super::{Timelines, decrypt::decrypt_explained, pagination::store_error};
use crate::rooms::event_log::is_undecrypted;
use matrix_sdk_common::deserialized_responses::UnableToDecryptReason;
use meteor_dto::{DecryptionFailureData, EventSourceData, HubError, HubResult};
use meteor_store::StoredEvent;
use ruma::{EventId, RoomId};

impl Timelines {
    /// An undecrypted event is tried once more to tell why it stays so, and
    /// kept decrypted if its key came in meanwhile.
    pub async fn event_source(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> HubResult<EventSourceData> {
        let mut event = match self.stored_event(room_id, event_id).await? {
            Some(event) => event,
            None => {
                self.fetch_event(room_id, event_id).await?;
                self.stored_event(room_id, event_id)
                    .await?
                    .ok_or_else(|| HubError::invalid("The event is not in the room"))?
            }
        };
        let mut failure = None;
        if is_undecrypted(&event) && !event.redacted {
            let machine = self.inner.crypto.machine();
            match decrypt_explained(&machine, room_id, &event).await {
                Ok(clear) => {
                    #[cfg(test)]
                    self.pause_before_keeping().await;
                    self.keep_decrypted(room_id, clear)
                        .await
                        .map_err(store_error)?;
                    // What the store holds now, which a redaction that
                    // overtook the key left without the clear copy.
                    event = self
                        .stored_event(room_id, event_id)
                        .await?
                        .ok_or_else(|| HubError::invalid("The event is not in the room"))?;
                }
                Err(reason) => failure = Some(failure_of(reason, &event)),
            }
        }
        if event.redacted && is_undecrypted(&event) {
            failure = Some(DecryptionFailureData::Redacted);
        }
        Ok(EventSourceData {
            event_id: event.event_id.to_string(),
            room_id: event.room_id.to_string(),
            sender: event.sender.to_string(),
            timestamp_millis: event.ts.get().into(),
            json: indented(event.raw.json().get()),
            decrypted_json: event
                .decrypted
                .as_ref()
                .map(|raw| indented(raw.json().get())),
            decryption_failure: failure,
        })
    }
}

/// Stops "View source" between decrypting an event and storing it.
#[cfg(test)]
pub(super) struct KeepingPause {
    pub(super) reached: tokio::sync::oneshot::Sender<()>,
    pub(super) resume: tokio::sync::oneshot::Receiver<()>,
}

#[cfg(test)]
impl Timelines {
    pub(super) fn pause_next_keeping(&self, pause: KeepingPause) {
        *super::lock(&self.inner.keeping_pause) = Some(pause);
    }

    async fn pause_before_keeping(&self) {
        let pause = super::lock(&self.inner.keeping_pause).take();
        if let Some(KeepingPause { reached, resume }) = pause {
            let _ = reached.send(());
            let _ = resume.await;
        }
    }
}

fn failure_of(reason: Option<UnableToDecryptReason>, event: &StoredEvent) -> DecryptionFailureData {
    let Some(reason) = reason else {
        return DecryptionFailureData::Unknown;
    };
    match reason {
        UnableToDecryptReason::MissingMegolmSession {
            withheld_code: Some(code),
        } => DecryptionFailureData::Withheld {
            code: code.as_str().to_owned(),
        },
        UnableToDecryptReason::MissingMegolmSession {
            withheld_code: None,
        } => DecryptionFailureData::MissingKey {
            session_id: event.utd_session_id.clone(),
        },
        UnableToDecryptReason::UnknownMegolmMessageIndex => {
            DecryptionFailureData::UnknownMessageIndex
        }
        UnableToDecryptReason::MalformedEncryptedEvent => DecryptionFailureData::MalformedEvent,
        UnableToDecryptReason::MegolmDecryptionFailure => DecryptionFailureData::DecryptionFailed,
        UnableToDecryptReason::PayloadDeserializationFailure => {
            DecryptionFailureData::InvalidPayload
        }
        UnableToDecryptReason::MismatchedIdentityKeys => {
            DecryptionFailureData::MismatchedIdentityKeys
        }
        UnableToDecryptReason::SenderIdentityNotTrusted(_) => {
            DecryptionFailureData::SenderNotTrusted
        }
        _ => DecryptionFailureData::Unknown,
    }
}

/// `json` with each member on a line of its own, indented by two spaces.
/// Unlike a round trip through `serde_json::Value`, it keeps the members in
/// the order the server sent and every number and escape as written.
pub(crate) fn indented(json: &str) -> String {
    const INDENT: &str = "  ";
    let mut out = String::with_capacity(json.len() * 2);
    let mut depth = 0usize;
    let mut in_string = false;
    let mut escaped = false;
    let mut chars = json.chars().peekable();
    let newline = |out: &mut String, depth: usize| {
        out.push('\n');
        for _ in 0..depth {
            out.push_str(INDENT);
        }
    };
    while let Some(c) = chars.next() {
        if in_string {
            out.push(c);
            match c {
                _ if escaped => escaped = false,
                '\\' => escaped = true,
                '"' => in_string = false,
                _ => {}
            }
            continue;
        }
        match c {
            '"' => {
                in_string = true;
                out.push(c);
            }
            '{' | '[' => {
                out.push(c);
                while chars.next_if(|next| next.is_whitespace()).is_some() {}
                if let Some(&close @ ('}' | ']')) = chars.peek() {
                    out.push(close);
                    chars.next();
                } else {
                    depth += 1;
                    newline(&mut out, depth);
                }
            }
            '}' | ']' => {
                depth = depth.saturating_sub(1);
                newline(&mut out, depth);
                out.push(c);
            }
            ',' => {
                out.push(c);
                newline(&mut out, depth);
            }
            ':' => out.push_str(": "),
            _ if c.is_whitespace() => {}
            _ => out.push(c),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::indented;

    #[test]
    fn indenting_keeps_order_numbers_and_strings_as_written() {
        let json = r#"{"z":1.50,"a":{"s":"{x}, [y]: \"q\\","e":{},"l":[ ]},"n":[1,2]}"#;
        assert_eq!(
            indented(json),
            r#"{
  "z": 1.50,
  "a": {
    "s": "{x}, [y]: \"q\\",
    "e": {},
    "l": []
  },
  "n": [
    1,
    2
  ]
}"#
        );
    }

    #[test]
    fn indenting_drops_the_whitespace_between_tokens() {
        assert_eq!(indented("{ \"a\" :\n 1 }"), "{\n  \"a\": 1\n}");
    }
}
