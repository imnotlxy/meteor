//! The helper on Linux, the one system it is for: everything but the entry
//! point.

use crate::{
    notifications::{self, Outlet},
    present,
};
use meteor_dbus::unifiedpush::{self, Call};
use meteor_dto::GatewayPushData;
use meteor_matrix::notify::{self, NotificationScope, NotificationSettings, Resolving};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use tokio_util::sync::CancellationToken;
use zbus::Connection;

const APP_ID: &str = "cc.lxy.meteor";
/// `AppDataDirectory` puts the app's data here, in its support directory.
const DATA_DIRECTORY: &str = "meteor";
/// The `id` of UnifiedPush among the app's push providers
/// (`PushProviderKind` in `lib/services/push/push_provider.dart`).
const UNIFIED_PUSH: &str = "unifiedpush";

pub(crate) fn main() -> ExitCode {
    let Some(data_dir) = data_dir() else {
        eprintln!("meteor-unifiedpush: no data directory");
        return ExitCode::FAILURE;
    };
    let runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("meteor-unifiedpush: no runtime: {error}");
            return ExitCode::FAILURE;
        }
    };
    match runtime.block_on(run(&data_dir, Outlet::here())) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("meteor-unifiedpush: {error}");
            ExitCode::FAILURE
        }
    }
}

/// `--data-dir <path>`, or the app's own data directory as `path_provider`
/// finds it: under `$XDG_DATA_HOME` (inside the Flatpak, the app's), by the
/// app's ID or, as for installs from before that, its executable's name.
fn data_dir() -> Option<PathBuf> {
    let mut arguments = std::env::args().skip(1);
    while let Some(argument) = arguments.next() {
        if argument == "--data-dir" {
            return arguments.next().map(PathBuf::from);
        }
    }
    let data_home = std::env::var_os("XDG_DATA_HOME")
        .filter(|home| !home.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/share"))
        })?;
    let by_id = data_home.join(APP_ID);
    let legacy = data_home.join("meteor");
    let support = if !by_id.exists() && legacy.exists() {
        legacy
    } else {
        by_id
    };
    Some(support.join(DATA_DIRECTORY))
}

async fn run(data_dir: &Path, outlet: Outlet) -> zbus::Result<()> {
    let connection = Connection::session().await?;
    run_on(&connection, data_dir, outlet).await
}

/// What the distributor says of the registration is kept as each call comes
/// in, before it is answered (`meteor_dbus::unifiedpush`): the app takes it
/// from there when it next starts, a new endpoint becoming its pusher and an
/// ended registration removing the one there is. The pushes are shown once
/// the name is given back.
async fn run_on(connection: &Connection, data_dir: &Path, outlet: Outlet) -> zbus::Result<()> {
    let Some(calls) = unifiedpush::take_calls(connection, unifiedpush::SERVICE, data_dir).await?
    else {
        return Ok(());
    };
    for call in calls {
        if let Call::Message { content, .. } = call {
            show_push(connection, data_dir, outlet, &content).await;
        }
    }
    Ok(())
}

async fn show_push(connection: &Connection, data_dir: &Path, outlet: Outlet, content: &[u8]) {
    // Only a push the user still wants through UnifiedPush is looked at.
    if !NotificationSettings::load(data_dir).takes_pushes_of(UNIFIED_PUSH) {
        return;
    }
    let Some(push) = notify::parse_gateway_push(content) else {
        return;
    };
    let scope = NotificationScope {
        app_dir: data_dir.to_owned(),
        account_id: push.account_id.clone(),
    };
    let resolving = Resolving {
        waits_for_key: false,
        cancel: CancellationToken::new(),
    };
    let data = notify::fetch(scope, &push.room_id, &push.event_id, resolving, &|_| None).await;
    let Some(shown) = present::shown(&push, &data) else {
        return;
    };
    if told_before(data_dir, &push) {
        return;
    }
    if let Err(error) = notifications::show(connection, outlet, &shown).await {
        eprintln!("meteor-unifiedpush: the notification was not shown: {error}");
    }
}

/// A distributor or homeserver may deliver the same push again. One that
/// can't be marked is shown, as before marks there were.
fn told_before(data_dir: &Path, push: &GatewayPushData) -> bool {
    let scope = NotificationScope {
        app_dir: data_dir.to_owned(),
        account_id: push.account_id.clone(),
    };
    match notify::mark_told(&scope, &push.room_id, &push.event_id) {
        Ok(mark) => mark == Some(notify::Mark::Again),
        Err(error) => {
            eprintln!("meteor-unifiedpush: marking the push as told of failed: {error}");
            false
        }
    }
}

// These start a session bus of their own with `dbus-daemon`.
#[cfg(test)]
#[path = "main_tests.rs"]
mod tests;
