//! The commands of the push domain, and what the C entry points for pushes
//! and notification buttons run on.

use super::super::{accounts::manager, runtime};
use super::support::parse;
use super::{Call, Routed};
use crate::ffi::runtime::CommandOutput;
use meteor_dto::AccountId;
use meteor_matrix::{
    accounts::{Account, layout::AccountDir},
    notify::{self, ActionOutcome, Mark, NotificationScope, Resolving, Silence},
    ops,
};
use serde::Deserialize;
use std::{future::Future, path::PathBuf, sync::Arc};
use tokio::runtime::Builder;
use tokio_util::sync::CancellationToken;

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "discover_push_gateway" => Ok(Box::pin(async move {
            let a: DiscoverPushGatewayArgs = parse(call.args)?;
            let found = meteor_net::discover_push_gateway(&a.endpoint).await?;
            CommandOutput::json(&found)
        })),
        "standing_notification" => Ok(Box::pin(async move {
            let a: EventArgs = parse(call.args)?;
            let account = call.account()?;
            let standing = ops::standing_notification(account, &a.room_id, &a.event_id).await?;
            CommandOutput::json(&standing)
        })),
        "notification_avatar" => Ok(Box::pin(async move {
            let a: NotificationAvatarArgs = parse(call.args)?;
            let path = ops::notification_avatar(call.account()?, &a.avatar_url).await?;
            CommandOutput::json(&path)
        })),
        _ => Err(call),
    }
}

#[derive(Deserialize)]
struct DiscoverPushGatewayArgs {
    endpoint: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EventArgs {
    room_id: String,
    event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct NotificationAvatarArgs {
    avatar_url: String,
}

/// Taking in to-device events goes deeper than the threads callers come on
/// allow: a Dart worker on Android overflowed its stack in a debug build, and
/// an app extension's secondary threads have less still.
const STACK_OF_A_PUSH: usize = 8 * 1024 * 1024;

/// Runs `task` where it can be, blocking this thread, which must not be one
/// of the runtime's. A process started for a push has no hub runtime, and
/// none needs to stay behind in it. `None` if no runtime could be had.
fn run_to_end<T: Send + 'static>(task: impl Future<Output = T> + Send + 'static) -> Option<T> {
    if let Some(handle) = runtime::handle() {
        let (sender, receiver) = std::sync::mpsc::channel();
        handle.spawn(async move {
            let _ = sender.send(task.await);
        });
        return receiver.recv().ok();
    }
    #[cfg(test)]
    let scope = meteor_net::testing::scope::current();
    let worker = std::thread::Builder::new()
        .name("meteor-push".to_owned())
        .stack_size(STACK_OF_A_PUSH)
        .spawn(move || {
            let mut single_use = Builder::new_current_thread();
            single_use.enable_all();
            #[cfg(test)]
            {
                meteor_net::testing::scope::enter(&scope);
                single_use.on_thread_start(move || meteor_net::testing::scope::enter(&scope));
            }
            let single_use = single_use.build().ok()?;
            let result = single_use.block_on(task);
            single_use.shutdown_background();
            Some(result)
        })
        .ok()?;
    worker.join().ok().flatten()
}

/// Only a process with a runtime has accounts running, and any other must not
/// bring up the manager just to hear that.
fn running_account(dir: &AccountDir) -> Option<Arc<Account>> {
    runtime::handle()?;
    manager().account(&AccountId::new(dir.id()?))
}

fn scope(data_dir: &str, account_id: Option<&str>) -> NotificationScope {
    NotificationScope {
        app_dir: PathBuf::from(data_dir),
        account_id: account_id.map(str::to_owned),
    }
}

/// The JSON of a `PushNotificationData`. `None` if the push could not even be
/// looked at, which callers treat like a push that could not be resolved.
pub(in crate::ffi) fn fetch_notification(
    data_dir: &str,
    account_id: Option<&str>,
    room_id: &str,
    event_id: &str,
    resolving: Resolving,
) -> Option<String> {
    let scope = scope(data_dir, account_id);
    let (room_id, event_id) = (room_id.to_owned(), event_id.to_owned());
    let data = run_to_end(async move {
        notify::fetch(scope, &room_id, &event_id, resolving, &running_account).await
    })?;
    serde_json::to_string(&data).ok()
}

/// Marks the event as told of by a notification: `Some(true)` if nothing had
/// before, `None` if that can't be told.
pub(in crate::ffi) fn mark_told(
    data_dir: &str,
    account_id: Option<&str>,
    room_id: &str,
    event_id: &str,
) -> Option<bool> {
    match notify::mark_told(&scope(data_dir, account_id), room_id, event_id) {
        Ok(mark) => mark.map(|mark| mark == Mark::First),
        Err(error) => {
            eprintln!("meteor: marking an event as told of failed: {error}");
            None
        }
    }
}

/// Runs a button of a message notification.
pub(in crate::ffi) fn notification_action(
    data_dir: &str,
    account_id: Option<&str>,
    room_id: &str,
    read_up_to: Option<&str>,
    reply: Option<&str>,
    cancel: CancellationToken,
) -> ActionOutcome {
    let scope = scope(data_dir, account_id);
    let room_id = room_id.to_owned();
    let read_up_to = read_up_to.map(str::to_owned);
    let reply = reply.map(str::to_owned);
    let given_up = match reply {
        Some(_) => ActionOutcome::ReplyNotSent,
        None => ActionOutcome::Done,
    };
    run_to_end(async move {
        notify::perform_action(
            scope,
            &room_id,
            read_up_to.as_deref(),
            reply,
            cancel,
            &running_account,
        )
        .await
    })
    .unwrap_or(given_up)
}

/// Why a call a push rang stopped ringing, `None` if that can't be told.
pub(in crate::ffi) fn watch_ring(
    data_dir: &str,
    account_id: Option<&str>,
    room_id: &str,
    event_id: &str,
    cancel: CancellationToken,
) -> Option<Silence> {
    let scope = scope(data_dir, account_id);
    let (room_id, event_id) = (room_id.to_owned(), event_id.to_owned());
    run_to_end(async move {
        notify::watch_ring(scope, &room_id, &event_id, cancel, &running_account).await
    })
    .flatten()
}

/// Runs the decline button of a call's notification.
pub(in crate::ffi) fn decline_call(
    data_dir: &str,
    account_id: Option<&str>,
    room_id: &str,
    event_id: &str,
    cancel: CancellationToken,
) -> ActionOutcome {
    let scope = scope(data_dir, account_id);
    let (room_id, event_id) = (room_id.to_owned(), event_id.to_owned());
    run_to_end(async move {
        notify::decline_call(scope, &room_id, &event_id, cancel, &running_account).await
    })
    .unwrap_or(ActionOutcome::Done)
}

#[cfg(test)]
mod tests {
    use super::run_to_end;

    #[inline(never)]
    fn uses_a_megabyte_of_stack() -> u8 {
        let block = [1_u8; 1024 * 1024];
        std::hint::black_box(&block)[block.len() - 1]
    }

    #[test]
    fn a_push_needs_no_room_on_the_stack_of_its_caller() {
        let caller = std::thread::Builder::new()
            .stack_size(256 * 1024)
            .spawn(|| run_to_end(async { uses_a_megabyte_of_stack() }));
        let Ok(caller) = caller else {
            panic!("no thread for the caller");
        };
        assert_eq!(caller.join().ok().flatten(), Some(1));
    }
}
