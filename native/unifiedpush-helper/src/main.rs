//! `meteor-unifiedpush`: what the session bus starts for a UnifiedPush
//! distributor's call while Meteor does not run, like the notification
//! service extension of iOS and macOS. It takes the calls sent to the app's
//! connector name (see `meteor_dbus::unifiedpush`), shows each push as `meteor_matrix::notify`
//! says it shows, which is what it says to the app as well, keeps what
//! the distributor says of the registration for the app, and ends.
//!
//! It decrypts as any process beside the app does (`meteor_matrix::notify`):
//! without the account's lease, with a crypto store reader, leaving the keys
//! a push lacks to the app (`notify/wanted_keys.rs`). It does not wait for a
//! key, which only the lease could take in: such a push shows as an
//! encrypted message.

// Only Linux has a session bus and distributors on it. Elsewhere the
// workspace still builds the helper, which does nothing there.
#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
mod notifications;
#[cfg(target_os = "linux")]
mod present;

#[cfg(target_os = "linux")]
fn main() -> std::process::ExitCode {
    linux::main()
}

#[cfg(not(target_os = "linux"))]
fn main() -> std::process::ExitCode {
    eprintln!("meteor-unifiedpush: only for Linux");
    std::process::ExitCode::FAILURE
}
