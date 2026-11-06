//! The commands of the session domain: storage, the device's settings and
//! the moves between accounts.

use super::support::{UnitResultExt, parse, unit};
use super::{Call, CommandResult, Routed};
use crate::ffi::runtime::CommandOutput;
use serde::Deserialize;
use std::path::PathBuf;

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "configure_storage" => Ok(Box::pin(configure_storage(call))),
        "list_accounts" => Ok(Box::pin(async move {
            CommandOutput::json(&call.manager.list_accounts().await)
        })),
        "chat_background_dir" => Ok(Box::pin(async move {
            CommandOutput::json(&call.account()?.chat_background_dir()?)
        })),
        "switch_account" => Ok(Box::pin(async move {
            let a: AccountArgs = parse(call.args)?;
            let manager = call.manager;
            manager
                .switch_account(&call.issued, &a.account_id)
                .await
                .unit()
        })),
        "remove_account" => Ok(Box::pin(async move {
            let a: AccountArgs = parse(call.args)?;
            let manager = call.manager;
            manager
                .remove_account(&call.issued, &a.account_id)
                .await
                .unit()
        })),
        "set_hide_unknown_events" => Ok(Box::pin(async move {
            let a: HideUnknownEventsArgs = parse(call.args)?;
            call.manager.settings().set_hide_unknown_events(a.hide);
            unit()
        })),
        "set_send_read_receipts" => Ok(Box::pin(async move {
            let a: SendReadReceiptsArgs = parse(call.args)?;
            call.manager.settings().set_send_read_receipts(a.send);
            unit()
        })),
        _ => Err(call),
    }
}

async fn configure_storage(call: Call<'_>) -> CommandResult {
    let a: StorageArgs = parse(call.args)?;
    // Before anything is restored, so the first timelines and previews
    // already follow them.
    let settings = call.manager.settings();
    settings.set_hide_unknown_events(a.hide_unknown_events);
    settings.set_send_read_receipts(a.send_read_receipts);
    call.manager.configure(PathBuf::from(a.data_dir)).await;
    unit()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StorageArgs {
    data_dir: String,
    #[serde(default)]
    hide_unknown_events: bool,
    #[serde(default = "default_true")]
    send_read_receipts: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HideUnknownEventsArgs {
    hide: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendReadReceiptsArgs {
    send: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountArgs {
    account_id: String,
}

#[cfg(test)]
#[path = "session_tests.rs"]
mod tests;
