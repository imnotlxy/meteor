//! Signing in a new device with a QR code (MSC4108): one of two devices
//! shows a code and the other scans it, they open a secure channel through a
//! rendezvous session on the homeserver, the user approves the new device
//! with the authorization server, and the existing device hands over the
//! encryption secrets, so that the new one starts out verified.
//!
//! An [`AccountManager`] runs one attempt at a time, in either role. Each
//! reports with `qr_login_progress` events and ends by itself or when
//! cancelled.

mod channel;
mod code;
mod flow;
mod grant;
mod login;
mod messages;

use std::sync::{
    Mutex,
    atomic::{AtomicU64, Ordering},
};

use crate::error::Reported;
use crate::error::{OpError, OpResult};
use meteor_dto::{ErrorCode, QrLoginProgress};
use meteor_net::auth::{
    device_grant,
    rendezvous::{RendezvousKind, RendezvousSupport},
};
use serde::Serialize;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

use super::{
    Account, AccountManager, Issued,
    events::{AppEvent, LoginCompleted},
};
use flow::{Flow, FlowEnd, Report};
use grant::Granting;

pub use flow::Input;
pub use grant::GrantStart;
pub use login::LoginStart;

/// The clients in use speak the 2024 version, so that goes first for as long
/// as a homeserver offers it.
fn preferred_kind(support: RendezvousSupport) -> Option<RendezvousKind> {
    match (support.etag, support.sequenced) {
        (true, _) => Some(RendezvousKind::Etag),
        (false, true) => Some(RendezvousKind::Sequenced),
        (false, false) => None,
    }
}

/// What an account can do to let another device in.
#[derive(Serialize, Clone, Copy, Debug, Default, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct QrGrantSupport {
    /// Its homeserver keeps sessions, so a new device may have a code for
    /// it to scan.
    pub can_scan: bool,
    /// Its homeserver lets it open a session, so it can show a code itself.
    pub can_show: bool,
}

struct Running {
    attempt: u64,
    inputs: mpsc::UnboundedSender<Input>,
    cancelled: CancellationToken,
}

/// The attempt that runs, if any.
#[derive(Default)]
pub(super) struct QrLogins {
    last_attempt: AtomicU64,
    running: Mutex<Option<Running>>,
}

impl QrLogins {
    /// A new attempt takes the place of the one before.
    fn begin(&self) -> (u64, mpsc::UnboundedReceiver<Input>, CancellationToken) {
        let attempt = self.last_attempt.fetch_add(1, Ordering::Relaxed) + 1;
        let (inputs, received) = mpsc::unbounded_channel();
        let cancelled = CancellationToken::new();
        let running = Running {
            attempt,
            inputs,
            cancelled: cancelled.clone(),
        };
        if let Some(replaced) = self.lock().replace(running) {
            replaced.cancelled.cancel();
        }
        (attempt, received, cancelled)
    }

    fn ended(&self, attempt: u64) {
        let mut running = self.lock();
        if running
            .as_ref()
            .is_some_and(|running| running.attempt == attempt)
        {
            *running = None;
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Option<Running>> {
        self.running
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

impl AccountManager {
    /// Starts signing in as a new device and returns the attempt, whose
    /// `qr_login_progress` events tell the rest. The login it ends with
    /// becomes an account of its own in front, like one from the browser.
    pub fn qr_sign_in(&self, issued: &Issued, start: LoginStart) -> OpResult<u64> {
        self.ensure_foreground_unchanged(issued)?;
        self.configured_app_dir()?;
        let manager = self.this.upgrade().ok_or_else(gone)?;
        let started_in = issued.generation();
        let (attempt, inputs, cancelled) = self.qr_logins.begin();
        let mut flow = Flow::new(attempt, self.qr_reporter(), inputs);
        tokio::spawn(async move {
            let signed_in = tokio::select! {
                biased;
                () = cancelled.cancelled() => Err(FlowEnd::Cancelled),
                signed_in = login::sign_in(&mut flow, start) => signed_in,
            };
            // Past cancelling: a login that is being stored goes through.
            let taken_up = match signed_in {
                Ok(signed_in) => {
                    let login = signed_in.login.login().clone();
                    let taken_up = manager
                        .take_up_qr_login(login, signed_in.secrets, started_in)
                        .await;
                    match taken_up {
                        Ok(()) => {
                            signed_in.login.taken_up();
                            Ok(())
                        }
                        Err(error) => {
                            signed_in.login.give_up().await;
                            Err(FlowEnd::from(error))
                        }
                    }
                }
                Err(end) => Err(end),
            };
            manager.qr_logins.ended(attempt);
            let signed_in = taken_up.is_ok();
            flow.finish(taken_up, false).await;
            if signed_in {
                // What takes the app from its login page to the account.
                let completed = LoginCompleted::new(Ok(()), None);
                manager.emit_app(AppEvent::LoginCompleted(completed));
            }
        });
        Ok(attempt)
    }

    /// Starts letting a new device into `account` and returns the attempt.
    pub fn qr_let_in(&self, account: &Account, start: GrantStart) -> OpResult<u64> {
        let session = account
            .session()
            .ok_or_else(|| OpError::new(ErrorCode::SessionEnded, "The account is not running"))?;
        let manager = self.this.upgrade().ok_or_else(gone)?;
        let (attempt, inputs, cancelled) = self.qr_logins.begin();
        let mut flow = Flow::new(attempt, self.qr_reporter(), inputs);
        tokio::spawn(async move {
            let let_in = async {
                let granting = Granting {
                    net: session.net.clone(),
                    secrets: session.crypto.login_secrets().await,
                };
                grant::let_in(&mut flow, granting, start).await
            };
            let let_in = tokio::select! {
                biased;
                () = cancelled.cancelled() => Err(FlowEnd::Cancelled),
                let_in = let_in => let_in,
            };
            manager.qr_logins.ended(attempt);
            // The secrets are this device's last word, which the new one
            // has yet to read.
            flow.finish(let_in, true).await;
        });
        Ok(attempt)
    }

    /// What the user did for `attempt`. One that is over takes nothing.
    pub fn qr_login_input(&self, attempt: u64, input: Input) {
        if let Some(running) = self.qr_logins.lock().as_ref()
            && running.attempt == attempt
        {
            let _ = running.inputs.send(input);
        }
    }

    pub fn cancel_qr_login(&self, attempt: u64) {
        if let Some(running) = self.qr_logins.lock().as_ref()
            && running.attempt == attempt
        {
            running.cancelled.cancel();
        }
    }

    fn qr_reporter(&self) -> Report {
        let sink = self.sink.clone();
        Box::new(move |progress: &QrLoginProgress| {
            sink.emit_app(AppEvent::QrLoginProgress(progress.clone()));
        })
    }
}

impl Account {
    /// Which ways of letting a new device in are open to this account. The
    /// answer comes from what the homeserver says it can do.
    pub async fn qr_grant_support(&self) -> OpResult<QrGrantSupport> {
        let Some(session) = self.session() else {
            return Ok(QrGrantSupport::default());
        };
        let net = &session.net;
        let failed =
            |error: meteor_net::NetError| error.failed("Checking for QR code login failed");
        if !device_grant::is_supported(net).await.map_err(failed)?
            || session.crypto.login_secrets().await.is_none()
        {
            return Ok(QrGrantSupport::default());
        }
        let (can_scan, can_show) = match RendezvousSupport::of(net).await {
            Ok(sessions) => (sessions.kept, sessions.any()),
            // The server could not say, which rules nothing out: the entry
            // stays, and an attempt asks again before it shows a code.
            Err(_) => (true, true),
        };
        Ok(QrGrantSupport { can_scan, can_show })
    }
}

fn gone() -> OpError {
    OpError::new(ErrorCode::SessionEnded, "The app is shutting down")
}

#[cfg(test)]
mod account_tests;
#[cfg(test)]
mod tests;
