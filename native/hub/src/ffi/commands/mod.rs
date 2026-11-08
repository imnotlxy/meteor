//! Command dispatcher behind `meteor_account_command`.
//!
//! Each command is identified by a snake_case name, takes a camelCase JSON
//! argument object (plus an optional raw byte payload for uploads) and resolves
//! to a [`CommandOutput`] or a [`HubError`]. The Dart counterpart is
//! `lib/services/native/hub.dart`; keep names and shapes in sync. What a
//! command runs on was fixed where it was issued, see [`Call::account`].
//!
//! Every domain owns a file here with its argument structs and match arms; a
//! domain hands back a [`Call`] it does not answer to, so the chain in
//! [`dispatch`] stays the same as commands are ported.

mod account;
mod calls;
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

pub(super) use push::{fetch_notification, notification_action};

use super::runtime::CommandOutput;
use futures_util::future::BoxFuture;
use meteor_dto::{ErrorCode, HubError};
use meteor_matrix::accounts::{Account, AccountManager, Issued};
use meteor_net::RetryWatch;
use std::sync::Arc;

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
    pub(super) manager: &'a AccountManager,
    pub(super) issued: Issued,
    /// How the caller follows the command's requests.
    pub(super) retries: RetryWatch,
}

/// Commands that go on for as long as the server fails, until the page they
/// belong to gives up on them. Everything else survives a hot restart.
const ENDED_BY_THEIR_PAGE: [&str; 7] = [
    "discover_rooms",
    "search_direct_chat_users",
    "set_room_pinned",
    "set_room_favourite_orders",
    "set_room_folders",
    "save_room_folder",
    "delete_room_folder",
];

pub(super) fn ends_with_its_isolate(command: &str) -> bool {
    ENDED_BY_THEIR_PAGE.contains(&command)
}

impl Call<'_> {
    /// The account the command was issued for, which is never another one by
    /// the time it runs: this fails once that account has ended.
    fn account(&self) -> Result<&Arc<Account>, HubError> {
        self.issued.account()
    }
}

/// The future of the domain that answers to the call, or the call back when
/// the domain does not.
///
/// Each command runs as its own boxed future. In one `async` match, the
/// locals of every command would share a single poll frame, which then sits
/// under the deepest call of each command on the hub thread's stack.
type Routed<'a> = Result<BoxFuture<'a, CommandResult>, Call<'a>>;

/// Commands that let go of something the account holds. Everything an account
/// holds went with it, so once it has ended they are done, and a page closing
/// after a switch has nothing to fail at.
const RELEASES: &[&str] = &[
    "timeline_close",
    "thread_timeline_close",
    "focused_timeline_close",
    "message_media_file_release",
    "message_search_cancel",
    "close_space_room_list",
    "cancel_identity_reset",
];

pub(super) fn dispatch(call: Call<'_>) -> BoxFuture<'_, CommandResult> {
    if RELEASES.contains(&call.name) && call.issued.has_no_account_left() {
        return Box::pin(std::future::ready(support::unit()));
    }
    route(call).unwrap_or_else(|call| not_ported(call.name))
}

fn route(call: Call<'_>) -> Routed<'_> {
    session::dispatch(call)
        .or_else(rooms::dispatch)
        .or_else(messages::dispatch)
        .or_else(timeline::dispatch)
        .or_else(encryption::dispatch)
        .or_else(media::dispatch)
        .or_else(account::dispatch)
        .or_else(search::dispatch)
        .or_else(push::dispatch)
        .or_else(calls::dispatch)
}

fn not_ported<'a>(name: &str) -> BoxFuture<'a, CommandResult> {
    let error = HubError::new(
        ErrorCode::NotPorted,
        format!("Command {name} is not ported"),
    );
    Box::pin(std::future::ready(Err(error)))
}

#[cfg(test)]
mod surface_tests;

#[cfg(test)]
mod tests {
    use super::{Call, ENDED_BY_THEIR_PAGE, dispatch, route};
    use crate::ffi::accounts::manager;
    use meteor_dto::ErrorCode;
    use meteor_net::RetryWatch;

    /// What a hot restart ends has to be what a page can cancel.
    #[test]
    fn what_ends_with_its_isolate_is_a_command() {
        for name in ENDED_BY_THEIR_PAGE {
            let call = Call {
                name,
                args: "{}",
                payload: Vec::new(),
                manager: manager(),
                issued: manager().issue(None),
                retries: RetryWatch::default(),
            };
            assert!(route(call).is_ok(), "{name}");
        }
    }

    #[tokio::test]
    async fn a_command_no_domain_answers_to_fails_with_a_typed_code() {
        let call = Call {
            name: "no_such_command",
            args: "{}",
            payload: Vec::new(),
            manager: manager(),
            issued: manager().issue(None),
            retries: RetryWatch::default(),
        };
        let code = dispatch(call).await.err().map(|error| error.code);
        assert_eq!(code, Some(ErrorCode::NotPorted));
    }
}
