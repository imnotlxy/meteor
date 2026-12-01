//! What the domains share to read arguments and shape results.

use super::CommandResult;
use crate::ffi::runtime::CommandOutput;
use meteor_dto::{ErrorCode, HubError};
use serde::de::DeserializeOwned;

pub(super) fn parse<T: DeserializeOwned>(args: &str) -> Result<T, HubError> {
    let args = if args.is_empty() { "{}" } else { args };
    serde_json::from_str(args)
        .map_err(|error| HubError::invalid(format!("Invalid command arguments: {error}")))
}

pub(super) fn non_blank(text: Option<String>) -> Option<String> {
    text.filter(|text| !text.trim().is_empty())
}

pub(super) fn unit() -> CommandResult {
    Ok(CommandOutput::default())
}

pub(super) fn flag(success: bool, error: Option<HubError>, fallback: &str) -> CommandResult {
    if success {
        unit()
    } else {
        Err(error.unwrap_or_else(|| HubError::new(ErrorCode::Unknown, fallback)))
    }
}

pub(super) fn optional_bytes(bytes: Option<Vec<u8>>) -> CommandOutput {
    CommandOutput::bytes(bytes.unwrap_or_default())
}

/// Adapts results to a [`CommandResult`].
pub(super) trait UnitResultExt {
    fn unit(self) -> CommandResult;
}

impl<E: Into<HubError>> UnitResultExt for Result<(), E> {
    fn unit(self) -> CommandResult {
        self.map_err(Into::into).and_then(|()| unit())
    }
}

pub(super) trait BytesResultExt {
    fn optional_bytes(self) -> CommandResult;
}

impl<E: Into<HubError>> BytesResultExt for Result<Option<Vec<u8>>, E> {
    fn optional_bytes(self) -> CommandResult {
        self.map(optional_bytes).map_err(Into::into)
    }
}

#[cfg(test)]
mod tests {
    use super::parse;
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
}
