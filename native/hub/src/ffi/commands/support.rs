//! What the domains share to read arguments and shape results.

use super::CommandResult;
use crate::ffi::runtime::CommandOutput;
use meteor_dto::{HubError, HubResult, RoomArgs};
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId};
use serde::{Deserialize, Serialize, de::DeserializeOwned};

pub(super) fn parse<T: DeserializeOwned>(args: &str) -> Result<T, HubError> {
    let args = if args.is_empty() { "{}" } else { args };
    serde_json::from_str(args)
        .map_err(|error| HubError::invalid(format!("Invalid command arguments: {error}")))
}

pub(super) fn non_blank(text: Option<String>) -> Option<String> {
    text.filter(|text| !text.trim().is_empty())
}

pub(super) fn room_id(room_id: &str) -> HubResult<OwnedRoomId> {
    RoomId::parse(room_id).map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))
}

pub(super) fn event_id(event_id: &str) -> HubResult<OwnedEventId> {
    EventId::parse(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))
}

pub(super) fn optional_event_id(id: Option<&str>) -> HubResult<Option<OwnedEventId>> {
    id.map(event_id).transpose()
}

/// What a command without arguments takes: nothing, rather than anything.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct NoArgs {}

/// A command's answer as raw bytes, which reach Dart without a copy; `None`
/// reads there as no media.
pub(super) struct Bytes(pub(super) Option<Vec<u8>>);

/// What a handler answers with, on its way to Dart: [`Bytes`] as they are,
/// anything else as its JSON.
pub(super) trait Answer {
    fn into_output(self) -> CommandResult;
}

impl<T: Serialize> Answer for T {
    fn into_output(self) -> CommandResult {
        CommandOutput::json(&self)
    }
}

impl Answer for Bytes {
    fn into_output(self) -> CommandResult {
        Ok(CommandOutput::bytes(self.0.unwrap_or_default()))
    }
}

pub(super) fn room_of(args: &RoomArgs) -> HubResult<OwnedRoomId> {
    room_id(&args.room_id)
}

#[cfg(test)]
mod tests {
    use super::{NoArgs, parse};
    use meteor_dto::ErrorCode;
    use std::collections::HashMap;

    #[test]
    fn empty_arguments_read_as_an_empty_object() {
        assert_eq!(
            parse::<HashMap<String, String>>("").ok(),
            Some(HashMap::new())
        );
    }

    #[test]
    fn unreadable_arguments_are_invalid() {
        let code = parse::<HashMap<String, String>>("[")
            .err()
            .map(|error| error.code);
        assert_eq!(code, Some(ErrorCode::Invalid));
    }

    #[test]
    fn a_command_without_arguments_takes_none() {
        assert!(parse::<NoArgs>("").is_ok());
        assert!(parse::<NoArgs>("{}").is_ok());
        let code = parse::<NoArgs>(r#"{"roomId":"!r:x"}"#)
            .err()
            .map(|error| error.code);
        assert_eq!(code, Some(ErrorCode::Invalid));
    }
}
