//! Who deleted a message, and why.

use crate::names::name_without_profile;
use meteor_dto::ChatRedactionData;
use ruma::{OwnedUserId, UserId};
use serde_json::Value;

/// A redaction as far as the deleted message shows it.
#[derive(Clone, Debug, PartialEq)]
pub struct Redaction {
    pub redacted_by: OwnedUserId,
    pub reason: Option<String>,
}

/// The sender and reason of a redaction event.
pub fn redaction_from_event_json(event: &Value) -> Option<Redaction> {
    let redacted_by = UserId::parse(event.get("sender")?.as_str()?).ok()?;
    let reason = event
        .get("content")
        .and_then(|content| content.get("reason"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|reason| !reason.is_empty())
        .map(str::to_owned);
    Some(Redaction {
        redacted_by,
        reason,
    })
}

/// How a deleted message is described. `redacted_by_name` is `None` while
/// the deleter's name is unknown, which leaves their localpart to show;
/// `redaction` is `None` when only the stripped event says it was deleted.
pub fn chat_redaction(
    redaction: Option<&Redaction>,
    redacted_by_name: Option<String>,
    own_user_id: &UserId,
) -> ChatRedactionData {
    match redaction {
        Some(redaction) => ChatRedactionData {
            is_redacted_by_me: redaction.redacted_by == own_user_id,
            redacted_by_name: Some(
                redacted_by_name.unwrap_or_else(|| name_without_profile(&redaction.redacted_by)),
            ),
            redacted_by_id: Some(redaction.redacted_by.to_string()),
            reason: redaction.reason.clone(),
        },
        None => ChatRedactionData {
            redacted_by_id: None,
            redacted_by_name: None,
            is_redacted_by_me: false,
            reason: None,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::{Redaction, chat_redaction, redaction_from_event_json};
    use ruma::{OwnedUserId, user_id};
    use serde_json::json;

    fn alice() -> OwnedUserId {
        user_id!("@alice:localhost").to_owned()
    }

    #[test]
    fn reads_the_sender_and_the_trimmed_reason() {
        let redaction = redaction_from_event_json(&json!({
            "sender": "@alice:localhost",
            "content": { "reason": "  spam " },
        }));
        assert_eq!(
            redaction,
            Some(Redaction {
                redacted_by: alice(),
                reason: Some("spam".to_owned()),
            })
        );
    }

    #[test]
    fn a_blank_reason_is_no_reason_and_a_bad_sender_no_redaction() {
        let redaction = redaction_from_event_json(&json!({
            "sender": "@alice:localhost",
            "content": { "reason": "   " },
        }));
        assert_eq!(redaction.and_then(|redaction| redaction.reason), None);
        assert_eq!(
            redaction_from_event_json(&json!({ "sender": "alice" })),
            None
        );
    }

    #[test]
    fn the_name_falls_back_to_the_localpart_and_own_deletions_are_marked() {
        let redaction = Redaction {
            redacted_by: alice(),
            reason: None,
        };
        let data = chat_redaction(Some(&redaction), None, user_id!("@alice:localhost"));
        assert_eq!(data.redacted_by_name.as_deref(), Some("alice"));
        assert!(data.is_redacted_by_me);
        let data = chat_redaction(
            Some(&redaction),
            Some("Alice".to_owned()),
            user_id!("@bob:localhost"),
        );
        assert_eq!(data.redacted_by_name.as_deref(), Some("Alice"));
        assert!(!data.is_redacted_by_me);
    }

    #[test]
    fn an_unknown_deleter_stays_unknown() {
        let data = chat_redaction(None, None, user_id!("@alice:localhost"));
        assert_eq!(data.redacted_by_id, None);
        assert!(!data.is_redacted_by_me);
    }
}
