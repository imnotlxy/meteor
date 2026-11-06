//! Command dispatcher behind `meteor_command`.
//!
//! Each command is identified by a snake_case name, takes a camelCase JSON
//! argument object (plus an optional raw byte payload for uploads) and resolves
//! to a [`CommandOutput`] or a [`HubError`]. The Dart counterpart is
//! `lib/services/native/hub.dart`; keep names and shapes in sync.
//!
//! Every domain owns a file here with its argument structs and match arms; a
//! domain hands back a [`Call`] it does not answer to, so the chain in
//! [`dispatch`] stays the same as commands are ported.

mod account;
mod encryption;
mod media;
mod messages;
mod push;
mod rooms;
mod search;
mod session;
#[allow(
    dead_code,
    reason = "the domains use these as their commands are ported"
)]
mod support;
mod timeline;

use super::runtime::CommandOutput;
use futures_util::future::BoxFuture;
use meteor_dto::{ErrorCode, HubError};

type CommandResult = Result<CommandOutput, HubError>;

/// One issued command, on its way through the domains.
#[allow(
    dead_code,
    reason = "the domains read these as their commands are ported"
)]
pub(super) struct Call<'a> {
    pub(super) name: &'a str,
    pub(super) args: &'a str,
    pub(super) payload: Vec<u8>,
}

/// The future of the domain that answers to the call, or the call back when
/// the domain does not.
///
/// Each command runs as its own boxed future. In one `async` match, the
/// locals of every command would share a single poll frame, which then sits
/// under the deepest call of each command on the hub thread's stack.
type Routed<'a> = Result<BoxFuture<'a, CommandResult>, Call<'a>>;

pub(super) fn dispatch(call: Call<'_>) -> BoxFuture<'_, CommandResult> {
    session::dispatch(call)
        .or_else(rooms::dispatch)
        .or_else(messages::dispatch)
        .or_else(timeline::dispatch)
        .or_else(encryption::dispatch)
        .or_else(media::dispatch)
        .or_else(account::dispatch)
        .or_else(search::dispatch)
        .or_else(push::dispatch)
        .unwrap_or_else(|call| not_ported(call.name))
}

fn not_ported<'a>(name: &str) -> BoxFuture<'a, CommandResult> {
    let error = HubError::new(
        ErrorCode::NotPorted,
        format!("Command {name} is not ported"),
    );
    Box::pin(std::future::ready(Err(error)))
}

#[cfg(test)]
mod tests {
    use super::{Call, dispatch};
    use meteor_dto::ErrorCode;

    #[tokio::test]
    async fn a_command_no_domain_answers_to_fails_with_a_typed_code() {
        let call = Call {
            name: "login",
            args: "{}",
            payload: Vec::new(),
        };
        let code = dispatch(call).await.err().map(|error| error.code);
        assert_eq!(code, Some(ErrorCode::NotPorted));
    }
}
