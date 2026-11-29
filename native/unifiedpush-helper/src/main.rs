//! `meteor-unifiedpush`: what the session bus starts for a UnifiedPush
//! distributor's call while Meteor does not run, like the notification
//! service extension of iOS and macOS. It takes the calls sent to the app's
//! connector name (see [`bus`]), shows each push as the app would, keeps what
//! the distributor says of the registration for the app, and ends.
//!
//! It decrypts as any process beside the app does (`meteor_matrix::notify`):
//! without the account's lease, with a crypto store reader, leaving the keys
//! a push lacks to the app (`notify/wanted_keys.rs`). It does not wait for a
//! key, which only the lease could take in: such a push shows as an
//! encrypted message.

mod bus;
mod notifications;
mod present;
mod registration;
mod settings;
mod wording;

// These start a session bus of their own with `dbus-daemon`, which only the
// Linux the helper is for has.
#[cfg(all(test, target_os = "linux"))]
mod testing;
#[cfg(all(test, target_os = "linux"))]
#[path = "main_tests.rs"]
mod tests;

use bus::Call;
use meteor_dto::GatewayPushData;
use meteor_matrix::notify::{self, NotificationScope, Resolving};
use notifications::Outlet;
use registration::Registration;
use settings::Settings;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use tokio_util::sync::CancellationToken;
use wording::Wording;
use zbus::Connection;

const APP_ID: &str = "cc.lxy.meteor";
/// `AppDataDirectory` puts the app's data here, in its support directory.
const DATA_DIRECTORY: &str = "meteor";

fn main() -> ExitCode {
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

async fn run_on(connection: &Connection, data_dir: &Path, outlet: Outlet) -> zbus::Result<()> {
    let registration = Registration::load(data_dir);
    let Some(calls) = bus::take_calls(connection, |token| registration.knows(token)).await? else {
        return Ok(());
    };
    let mut registration = registration;
    for call in calls {
        match call {
            Call::NewEndpoint { endpoint, .. } => {
                registration = registration.with_endpoint(endpoint);
                save(&registration, data_dir);
            }
            Call::Unregistered { .. } => {
                registration = registration.ended();
                save(&registration, data_dir);
            }
            Call::Message { token, content } => {
                // A push after the registration ended in this same batch is
                // one the app no longer wants.
                if registration.knows(&token) {
                    show_push(connection, data_dir, outlet, &content).await;
                }
            }
        }
    }
    Ok(())
}

/// The app takes it from here when it next starts: a new endpoint becomes its
/// pusher, an ended registration removes the one there is.
fn save(registration: &Registration, data_dir: &Path) {
    if let Err(error) = registration.save(data_dir) {
        eprintln!("meteor-unifiedpush: the registration was not kept: {error}");
    }
}

async fn show_push(connection: &Connection, data_dir: &Path, outlet: Outlet, content: &[u8]) {
    let settings = Settings::load(data_dir);
    if !settings.takes_pushes() {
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
    let wording = Wording::for_language(
        settings.language.as_deref(),
        Wording::system_locale().as_deref(),
    );
    let Some(shown) = present::shown(&push, &data, &settings, &wording) else {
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
