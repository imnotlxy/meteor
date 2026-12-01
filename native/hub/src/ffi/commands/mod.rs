//! Command dispatcher behind `meteor_account_command`.
//!
//! Each command is identified by a snake_case name, takes a camelCase JSON
//! argument object (plus an optional raw byte payload for uploads) and resolves
//! to a [`CommandOutput`] or a [`HubError`]. What a command runs on was fixed
//! where it was issued, see [`Call::account`].
//!
//! [`table`] lists every command once: its name, which is also the name of
//! its handler in the file of its domain, the type of its arguments, the type
//! it answers with and what else holds for it. The dispatcher and what Dart
//! calls both come from that list.

mod account;
mod calls;
mod desktop;
mod encryption;
mod media;
mod messages;
mod push;
mod rooms;
mod search;
mod session;
mod share;
mod support;
mod table;
mod timeline;

pub(super) use push::{
    decline_call, fetch_notification, mark_told, notification_action, watch_ring,
};
pub(super) use table::COMMANDS;

use super::runtime::CommandOutput;
use futures_util::future::BoxFuture;
use meteor_dto::{ErrorCode, HubError, HubResult};
use meteor_matrix::accounts::{Account, AccountManager, Issued};
use meteor_matrix::ops::Turn;
use meteor_matrix::runtime::Session;
use meteor_net::RetryWatch;
use std::sync::Arc;

type CommandResult = Result<CommandOutput, HubError>;

/// One issued command, on its way to its handler.
pub(super) struct Call<'a> {
    pub(super) name: &'a str,
    pub(super) args: &'a str,
    pub(super) payload: Vec<u8>,
    pub(super) manager: &'a AccountManager,
    pub(super) issued: Issued,
    /// How the caller follows the command's requests.
    pub(super) retries: RetryWatch,
    /// The command's place among those whose effects must land in the order
    /// they were issued, taken as it was issued: a change of the
    /// notification defaults among the account's others, or what Dart asks
    /// of the desktop among everything that changes what it shows.
    pub(super) issue_turn: Option<Turn>,
}

/// A row of the table: a command, what holds for it and how it runs.
pub(super) struct Spec {
    pub(super) name: &'static str,
    /// It lets go of something the account holds. Everything an account
    /// holds went with it, so once it has ended the command is done, and a
    /// page closing after a switch has nothing to fail at.
    pub(super) releases: bool,
    /// It goes on for as long as the server fails, until the page it belongs
    /// to gives up on it. Everything else survives a hot restart.
    pub(super) ends_with_its_page: bool,
    /// Its writes must land in the order the user issued them, which the
    /// order their futures first run in need not be.
    pub(super) writes_push_rules: bool,
    /// It changes what the Linux desktop shows, which takes effect in the
    /// order everything that does was issued (`ffi::desktop`).
    pub(super) in_desktop_order: bool,
    /// It reads the byte payload, which any other command refuses.
    pub(super) takes_payload: bool,
    /// Reads the arguments and starts the handler.
    ///
    /// Each command runs as its own boxed future, made in a function of its
    /// own. In one `async` match, the locals of every command would share a
    /// single poll frame, which then sits under the deepest call of each
    /// command on the hub thread's stack.
    run: for<'a> fn(Call<'a>) -> BoxFuture<'a, CommandResult>,
    /// Reads the arguments as [`Self::run`] does, and leaves it at that.
    #[cfg(test)]
    reads: fn(&str) -> Result<(), HubError>,
}

fn spec(name: &str) -> Option<&'static Spec> {
    COMMANDS.iter().find(|spec| spec.name == name)
}

/// Takes the command's turn among those it has to keep the order of while
/// it is being issued: the account's writes of its push rules, or what
/// changes what the desktop shows.
pub(super) fn issue_turn(name: &str, issued: &Issued) -> Option<Turn> {
    let spec = spec(name)?;
    if spec.in_desktop_order {
        return Some(desktop::issue_turn());
    }
    if !spec.writes_push_rules {
        return None;
    }
    let account = issued.account().ok()?;
    Some(meteor_matrix::ops::notification_defaults_turn(account))
}

/// A place after everything asked of the desktop so far, for what Rust
/// changes of it on its own.
#[cfg(target_os = "linux")]
pub(in crate::ffi) use desktop::issue_turn as desktop_issue_turn;

pub(super) fn ends_with_its_isolate(command: &str) -> bool {
    spec(command).is_some_and(|spec| spec.ends_with_its_page)
}

impl Call<'_> {
    /// The account the command was issued for, which is never another one by
    /// the time it runs: this fails once that account has ended.
    fn account(&self) -> Result<&Arc<Account>, HubError> {
        Ok(self.issued.account()?)
    }

    /// The running session of [`Self::account`]. Bound to the account the
    /// command was issued for: a write sent just before the account changed
    /// must not land in the next one.
    fn session(&self) -> HubResult<Arc<Session>> {
        session_of(self.account()?)
    }

    /// The turn taken when the command was issued, or one taken now for a
    /// command that came another way.
    fn push_rule_turn(&mut self) -> Result<Turn, HubError> {
        match self.issue_turn.take() {
            Some(turn) => Ok(turn),
            None => Ok(meteor_matrix::ops::notification_defaults_turn(
                self.account()?,
            )),
        }
    }
}

fn session_of(account: &Account) -> HubResult<Arc<Session>> {
    account
        .session()
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

/// Lists the commands: per domain, which is the module their handlers are
/// in, `name(Args) -> Answer;` with either part left out for a command that
/// takes or answers nothing. The attributes before a command say what else
/// holds for it:
///
/// - `#[releases]`, `#[ends_with_its_page]`, `#[writes_push_rules]`,
///   `#[in_desktop_order]` and `#[payload]` set the fields of its [`Spec`].
/// - Its doc comment and `#[dart(...)]`, `#[app]`, `#[share]` and
///   `#[headless]` are for what Dart calls it through, which
///   `native/meteor-dart-gen` writes from this list.
macro_rules! commands {
    ($(
        $domain:ident {
            $(
                $(#[$($meta:tt)*])*
                $name:ident($($args:ty)?) $(-> $answer:ty)?;
            )*
        }
    )*) => {
        /// Every command, in the order of the table.
        pub(in crate::ffi) const COMMANDS: &[$crate::ffi::commands::Spec] = &[$($(
            $crate::ffi::commands::Spec {
                name: stringify!($name),
                releases: commands!(@has releases $([$($meta)*])*),
                ends_with_its_page: commands!(@has ends_with_its_page $([$($meta)*])*),
                writes_push_rules: commands!(@has writes_push_rules $([$($meta)*])*),
                in_desktop_order: commands!(@has in_desktop_order $([$($meta)*])*),
                takes_payload: commands!(@has payload $([$($meta)*])*),
                run: $name,
                #[cfg(test)]
                reads: |args| commands!(@reads args [$($args)?]),
            },
        )*)*];

        $($(
            fn $name(
                call: $crate::ffi::commands::Call<'_>,
            ) -> futures_util::future::BoxFuture<'_, $crate::ffi::commands::CommandResult> {
                Box::pin(async move {
                    commands!(@run $domain $name call [$($args)?] [$($answer)?])
                })
            }
        )*)*
    };

    (@run $domain:ident $name:ident $call:ident [] $answer:tt) => {{
        let $crate::ffi::commands::support::NoArgs {} =
            $crate::ffi::commands::support::parse($call.args)?;
        commands!(@answer $crate::ffi::commands::$domain::$name($call).await, $answer)
    }};
    (@run $domain:ident $name:ident $call:ident [$args:ty] $answer:tt) => {{
        let args: $args = $crate::ffi::commands::support::parse($call.args)?;
        commands!(@answer $crate::ffi::commands::$domain::$name($call, args).await, $answer)
    }};

    (@reads $args:ident []) => {
        $crate::ffi::commands::support::parse::<$crate::ffi::commands::support::NoArgs>($args)
            .map(|_| ())
    };
    (@reads $args:ident [$of:ty]) => {
        $crate::ffi::commands::support::parse::<$of>($args).map(|_| ())
    };

    (@answer $result:expr, []) => {{
        let done: meteor_dto::HubResult<()> = $result;
        done.map(|()| $crate::ffi::runtime::CommandOutput::default())
    }};
    (@answer $result:expr, [$answer:ty]) => {{
        let answer: meteor_dto::HubResult<$answer> = $result;
        $crate::ffi::commands::support::Answer::into_output(answer?)
    }};

    (@has $flag:ident) => { false };
    (@has releases [releases] $($rest:tt)*) => { true };
    (@has ends_with_its_page [ends_with_its_page] $($rest:tt)*) => { true };
    (@has writes_push_rules [writes_push_rules] $($rest:tt)*) => { true };
    (@has in_desktop_order [in_desktop_order] $($rest:tt)*) => { true };
    (@has payload [payload] $($rest:tt)*) => { true };
    (@has $flag:ident [$($other:tt)*] $($rest:tt)*) => { commands!(@has $flag $($rest)*) };
}
use commands;

pub(super) fn dispatch(call: Call<'_>) -> BoxFuture<'_, CommandResult> {
    let Some(spec) = spec(call.name) else {
        return not_ported(call.name);
    };
    if spec.releases && call.issued.has_no_account_left() {
        return Box::pin(std::future::ready(Ok(CommandOutput::default())));
    }
    if !spec.takes_payload && !call.payload.is_empty() {
        let error = HubError::invalid(format!("Command {} takes no payload", call.name));
        return Box::pin(std::future::ready(Err(error)));
    }
    (spec.run)(call)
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
mod tests;
