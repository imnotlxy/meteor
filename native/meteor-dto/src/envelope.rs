//! Envelopes of the command protocol specified in
//! `native/headless/PROTOCOL.md`, and the [`AccountId`] that routes them.

use crate::{ErrorCode, HubError};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;

/// The version the `ready` event announces. Raised on any change a client of
/// the protocol would have to follow.
pub const PROTOCOL_VERSION: u32 = 4;

/// The opaque id of a signed-in account on this device, the name of its
/// directory under `accounts/`. It is not the Matrix user id: the same user
/// can sign in anew under another id.
#[derive(Clone, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
pub struct AccountId(String);

impl AccountId {
    pub fn new(id: impl Into<String>) -> Self {
        Self(id.into())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for AccountId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.0)
    }
}

/// One command: what a client writes as a line.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CommandEnvelope {
    /// Chosen by the client; its response carries the same id.
    pub id: u64,
    pub cmd: String,
    /// The account to run on; without one, the foreground account.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_id: Option<AccountId>,
    #[serde(default = "no_args")]
    pub args: Value,
    /// Base64 of the byte payload, for the commands that upload one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub payload: Option<String>,
}

fn no_args() -> Value {
    Value::Object(serde_json::Map::new())
}

/// The answer to one command.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResponseEnvelope {
    /// `None` only for a line too malformed to name its command.
    pub id: Option<u64>,
    #[serde(flatten)]
    pub outcome: ResponseOutcome,
    /// Base64 of the bytes a media command answered with.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ResponseOutcome {
    /// The command's JSON result, `null` for a command that returns none.
    Ok(Value),
    Error(ResponseError),
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResponseError {
    pub code: ErrorCode,
    /// Raw English details for logs; classify by `code`, never by this text.
    pub message: String,
}

impl From<HubError> for ResponseError {
    fn from(error: HubError) -> Self {
        Self {
            code: error.code,
            message: error.message,
        }
    }
}

/// One event pushed to the client.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EventEnvelope {
    pub event: String,
    /// The account the event belongs to, `None` for one of the whole app.
    pub account_id: Option<AccountId>,
    pub data: Value,
}

#[cfg(test)]
mod tests {
    use super::{
        AccountId, CommandEnvelope, ErrorCode, EventEnvelope, HubError, ResponseEnvelope,
        ResponseError, ResponseOutcome,
    };
    use serde::Serialize;
    use serde::de::DeserializeOwned;
    use serde_json::{Value, json};
    use std::fmt::Debug;

    fn assert_wire_form<T>(value: &T, wire: Value) -> serde_json::Result<()>
    where
        T: Serialize + DeserializeOwned + PartialEq + Debug,
    {
        assert_eq!(serde_json::to_value(value)?, wire);
        assert_eq!(&serde_json::from_value::<T>(wire)?, value);
        Ok(())
    }

    #[test]
    fn a_command_names_its_account_and_payload() -> serde_json::Result<()> {
        assert_wire_form(
            &CommandEnvelope {
                id: 7,
                cmd: "send_image".to_owned(),
                account_id: Some(AccountId::new("a1")),
                args: json!({ "roomId": "!r:s" }),
                payload: Some("AAEC".to_owned()),
            },
            json!({
                "id": 7,
                "cmd": "send_image",
                "accountId": "a1",
                "args": { "roomId": "!r:s" },
                "payload": "AAEC",
            }),
        )
    }

    #[test]
    fn a_command_needs_only_an_id_and_a_name() -> serde_json::Result<()> {
        let command: CommandEnvelope = serde_json::from_value(json!({ "id": 1, "cmd": "logout" }))?;
        assert_eq!(command.account_id, None);
        assert_eq!(command.args, json!({}));
        assert_eq!(command.payload, None);
        Ok(())
    }

    #[test]
    fn a_result_is_under_ok_even_when_there_is_none() -> serde_json::Result<()> {
        assert_wire_form(
            &ResponseEnvelope {
                id: Some(1),
                outcome: ResponseOutcome::Ok(Value::Null),
                bytes: None,
            },
            json!({ "id": 1, "ok": null }),
        )
    }

    #[test]
    fn media_bytes_sit_next_to_the_result() -> serde_json::Result<()> {
        assert_wire_form(
            &ResponseEnvelope {
                id: Some(2),
                outcome: ResponseOutcome::Ok(json!({ "width": 4 })),
                bytes: Some("AAEC".to_owned()),
            },
            json!({ "id": 2, "ok": { "width": 4 }, "bytes": "AAEC" }),
        )
    }

    #[test]
    fn a_failure_carries_its_wire_code() -> serde_json::Result<()> {
        let error = HubError::new(ErrorCode::NotPorted, "Command login is not ported");
        assert_wire_form(
            &ResponseEnvelope {
                id: None,
                outcome: ResponseOutcome::Error(ResponseError::from(error)),
                bytes: None,
            },
            json!({
                "id": null,
                "error": { "code": "notPorted", "message": "Command login is not ported" },
            }),
        )
    }

    #[test]
    fn an_unknown_error_code_reads_as_unknown_and_keeps_the_id() -> serde_json::Result<()> {
        let response: ResponseEnvelope = serde_json::from_value(json!({
            "id": 9,
            "error": { "code": "codeFromANewerBuild", "message": "details" },
        }))?;
        assert_eq!(
            response,
            ResponseEnvelope {
                id: Some(9),
                outcome: ResponseOutcome::Error(ResponseError {
                    code: ErrorCode::Unknown,
                    message: "details".to_owned(),
                }),
                bytes: None,
            }
        );
        Ok(())
    }

    #[test]
    fn an_event_always_says_whose_it_is() -> serde_json::Result<()> {
        assert_wire_form(
            &EventEnvelope {
                event: "timeline_changed".to_owned(),
                account_id: Some(AccountId::new("a1")),
                data: json!({ "revision": 3 }),
            },
            json!({ "event": "timeline_changed", "accountId": "a1", "data": { "revision": 3 } }),
        )?;
        assert_wire_form(
            &EventEnvelope {
                event: "session_restored".to_owned(),
                account_id: None,
                data: json!(true),
            },
            json!({ "event": "session_restored", "accountId": null, "data": true }),
        )
    }
}
