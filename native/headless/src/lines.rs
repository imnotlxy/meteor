//! Reading commands from their lines and writing responses and events.

use crate::wire::{
    CommandEnvelope, EventEnvelope, PROTOCOL_VERSION, ResponseEnvelope, ResponseError,
    ResponseOutcome, account_id,
};
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use hub::headless::{CommandOutput, ErrorCode, HubError, TimelineView};
use serde_json::{Map, Value, json};
use std::sync::Arc;

/// The largest `id`: what a JSON number holds exactly in every language.
const MAX_ID: u64 = (1 << 53) - 1;

/// A command that can run, its payload decoded.
pub struct Command {
    pub id: u64,
    pub cmd: String,
    pub account: Option<String>,
    pub args: Value,
    pub payload: Vec<u8>,
}

/// The command on a line, or the response that turns the line down.
pub fn read_command(line: &[u8]) -> Result<Command, String> {
    let value: Value = serde_json::from_slice(line)
        .map_err(|error| rejection(None, format!("Unreadable line: {error}")))?;
    let id = value
        .get("id")
        .and_then(Value::as_u64)
        .filter(|id| *id <= MAX_ID);
    let command: CommandEnvelope = serde_json::from_value(value)
        .map_err(|error| rejection(id, format!("Not a command: {error}")))?;
    let Some(id) = id else {
        return Err(rejection(None, "The id is out of range".to_owned()));
    };
    if !command.args.is_object() {
        return Err(rejection(Some(id), "args is not an object".to_owned()));
    }
    let payload = match &command.payload {
        Some(payload) => STANDARD
            .decode(payload)
            .map_err(|error| rejection(Some(id), format!("Unreadable payload: {error}")))?,
        None => Vec::new(),
    };
    Ok(Command {
        id,
        cmd: command.cmd,
        account: command.account_id.as_ref().map(crate::wire::account_name),
        args: command.args,
        payload,
    })
}

fn rejection(id: Option<u64>, message: String) -> String {
    let error = HubError::new(ErrorCode::Invalid, message);
    response(id, Err(error))
}

/// The line of a command's result.
pub fn response(id: Option<u64>, result: Result<CommandOutput, HubError>) -> String {
    let (outcome, bytes) = match result {
        Ok(output) => match output
            .json
            .as_deref()
            .map_or(Ok(Value::Null), serde_json::from_str)
        {
            Ok(value) => (
                ResponseOutcome::Ok(value),
                output.bytes.map(|bytes| STANDARD.encode(bytes)),
            ),
            Err(error) => (
                failure(HubError::new(
                    ErrorCode::Unknown,
                    format!("The result is not JSON: {error}"),
                )),
                None,
            ),
        },
        Err(error) => (failure(error), None),
    };
    encode(&ResponseEnvelope { id, outcome, bytes })
}

fn failure(error: HubError) -> ResponseOutcome {
    ResponseOutcome::Error(ResponseError::from(error))
}

/// The line of a result that the process itself made up.
pub fn value_response(id: u64, result: Result<Value, HubError>) -> String {
    let result = result.map(|value| CommandOutput {
        json: Some(value.to_string()),
        bytes: None,
    });
    response(Some(id), result)
}

/// The line of an event, `None` if its payload is not JSON.
pub fn event(name: &str, json: &str, account: Option<String>) -> Option<String> {
    let data = serde_json::from_str(json)
        .inspect_err(|error| eprintln!("meteor-headless: event {name} is not JSON: {error}"))
        .ok()?;
    Some(encode(&EventEnvelope {
        event: name.to_owned(),
        account_id: account.map(account_id),
        data,
    }))
}

pub fn ready() -> String {
    encode(&EventEnvelope {
        event: "ready".to_owned(),
        account_id: None,
        data: json!({ "protocolVersion": PROTOCOL_VERSION }),
    })
}

fn encode(line: &impl serde::Serialize) -> String {
    match serde_json::to_string(line) {
        Ok(line) => line,
        Err(error) => unreachable!("every line is plain JSON, yet: {error}"),
    }
}

/// The result of `timeline_snapshot`.
pub fn timeline(view: TimelineView) -> Result<Value, HubError> {
    let items = view
        .items
        .iter()
        .map(|item| message(item, view.decrypting))
        .collect::<Result<Vec<_>, _>>()?;
    Ok(json!({
        "revision": view.revision,
        "readMarkerIndex": view.read_marker_index,
        "items": items,
    }))
}

/// The room list rows as one JSON list.
pub fn rows(rows: Vec<Arc<[u8]>>) -> Result<Value, HubError> {
    let rows = rows
        .iter()
        .map(|row| {
            serde_json::from_slice(row).map_err(|error| {
                HubError::new(ErrorCode::Unknown, format!("Unreadable row: {error}"))
            })
        })
        .collect::<Result<Vec<Value>, _>>()?;
    Ok(Value::Array(rows))
}

fn message(encoded: &[u8], decrypting: bool) -> Result<Value, HubError> {
    let mut item: Map<String, Value> = serde_json::from_slice(encoded)
        .map_err(|error| HubError::new(ErrorCode::Unknown, format!("Unreadable item: {error}")))?;
    let undecryptable = item
        .get("content")
        .and_then(|content| content.get("kind"))
        .is_some_and(|kind| kind == "unableToDecrypt");
    if undecryptable {
        let state = if decrypting { "decrypting" } else { "failed" };
        item.insert("decryption".to_owned(), json!(state));
    }
    Ok(Value::Object(item))
}

#[cfg(test)]
mod tests {
    use super::{Command, event, read_command, response, timeline};
    use hub::headless::{CommandOutput, ErrorCode, HubError, TimelineView};
    use serde_json::{Value, json};

    fn parsed(line: &str) -> Value {
        match serde_json::from_str(line) {
            Ok(value) => value,
            Err(error) => panic!("{line} is not JSON: {error}"),
        }
    }

    fn turned_down(line: &str) -> Value {
        match read_command(line.as_bytes()) {
            Ok(command) => panic!("{} was accepted", command.cmd),
            Err(response) => parsed(&response),
        }
    }

    fn accepted(line: &str) -> Command {
        match read_command(line.as_bytes()) {
            Ok(command) => command,
            Err(response) => panic!("turned down: {response}"),
        }
    }

    #[test]
    fn a_command_keeps_its_account_arguments_and_payload() {
        let command = accepted(
            r#"{"id":7,"cmd":"send_image","accountId":"a1","args":{"x":1},"payload":"AAEC"}"#,
        );
        assert_eq!(command.id, 7);
        assert_eq!(command.cmd, "send_image");
        assert_eq!(command.account.as_deref(), Some("a1"));
        assert_eq!(command.args, json!({ "x": 1 }));
        assert_eq!(command.payload, [0, 1, 2]);
    }

    #[test]
    fn a_line_without_json_gets_a_null_id() {
        let response = turned_down("not json");
        assert_eq!(response["id"], Value::Null);
        assert_eq!(response["error"]["code"], "invalid");
    }

    #[test]
    fn a_line_without_a_name_keeps_the_id_it_has() {
        let response = turned_down(r#"{"id":5}"#);
        assert_eq!(response["id"], 5);
        assert_eq!(response["error"]["code"], "invalid");
    }

    #[test]
    fn ids_end_where_json_numbers_stop_being_exact() {
        accepted(r#"{"id":9007199254740991,"cmd":"x"}"#);
        let response = turned_down(r#"{"id":9007199254740992,"cmd":"x"}"#);
        assert_eq!(response["id"], Value::Null);
        assert_eq!(turned_down(r#"{"id":-1,"cmd":"x"}"#)["id"], Value::Null);
        assert_eq!(turned_down(r#"{"id":"1","cmd":"x"}"#)["id"], Value::Null);
    }

    #[test]
    fn arguments_are_an_object_and_a_payload_is_base64() {
        for line in [
            r#"{"id":3,"cmd":"x","args":[]}"#,
            r#"{"id":3,"cmd":"x","payload":"?"}"#,
        ] {
            let response = turned_down(line);
            assert_eq!(response["id"], 3);
            assert_eq!(response["error"]["code"], "invalid");
        }
    }

    #[test]
    fn a_result_without_json_still_has_the_ok_key() {
        let line = response(Some(1), Ok(CommandOutput::default()));
        assert_eq!(parsed(&line), json!({ "id": 1, "ok": null }));
    }

    #[test]
    fn bytes_travel_as_base64_next_to_the_result() {
        let line = response(Some(2), Ok(CommandOutput::bytes(vec![0, 1, 2])));
        assert_eq!(
            parsed(&line),
            json!({ "id": 2, "ok": null, "bytes": "AAEC" })
        );
    }

    #[test]
    fn a_failure_has_its_wire_code_and_no_ok_key() {
        let error = HubError::new(ErrorCode::NotPorted, "details");
        let line = response(Some(4), Err(error));
        assert_eq!(
            parsed(&line),
            json!({ "id": 4, "error": { "code": "notPorted", "message": "details" } }),
        );
    }

    #[test]
    fn the_event_line_says_whose_it_is_even_when_it_is_nobodys() {
        let line = event("session_restored", "true", None);
        assert_eq!(
            line.as_deref().map(parsed),
            Some(json!({ "event": "session_restored", "accountId": null, "data": true })),
        );
    }

    #[test]
    fn a_line_stays_on_one_line() {
        let line = event("room_summary", r#"{"name":"two\nlines"}"#, None);
        assert!(line.is_some_and(|line| !line.contains('\n')));
    }

    fn view(decrypting: bool) -> TimelineView {
        TimelineView {
            revision: 3,
            read_marker_index: None,
            items: vec![
                br#"{"id":"a","content":{"kind":"text"}}"#.to_vec(),
                br#"{"id":"b","content":{"kind":"unableToDecrypt"}}"#.to_vec(),
            ],
            decrypting,
        }
    }

    fn decryption_states(view: TimelineView) -> Vec<Value> {
        let Ok(snapshot) = timeline(view) else {
            panic!("the snapshot has unreadable items");
        };
        let items = snapshot["items"].as_array().cloned().unwrap_or_default();
        items
            .iter()
            .map(|item| item["decryption"].clone())
            .collect()
    }

    #[test]
    fn only_an_undecryptable_message_has_a_decryption_state() {
        assert_eq!(
            decryption_states(view(false)),
            [Value::Null, json!("failed")]
        );
    }

    #[test]
    fn an_undecryptable_message_is_decrypting_while_a_retry_runs() {
        assert_eq!(
            decryption_states(view(true)),
            [Value::Null, json!("decrypting")],
        );
    }
}
