//! The new device's part: it opens a channel to a device that is signed in,
//! asks the authorization server for a device code, has the other device's
//! user approve it, and is handed the encryption secrets at the end.

use matrix_sdk_crypto::types::SecretsBundle;
use meteor_dto::QrLoginStep;
use meteor_net::{
    AuthFlow,
    auth::{UnfinishedLogin, device_grant::DeviceGrant, rendezvous::RendezvousSupport},
};

use super::{
    channel::{ChannelError, Intent, SecureChannel},
    code::Scanned,
    flow::{Flow, FlowEnd},
    messages::{DeviceGrantRequest, Message},
    preferred_kind,
};

/// How the new device meets the other one.
pub enum LoginStart {
    /// It scanned the code the existing device shows.
    Scanned(Vec<u8>),
    /// It shows a code itself, of a session on this homeserver.
    Showing { server_name_or_url: String },
}

/// A login the server granted, with the secrets that make it a verified one
/// if the existing device got to send them.
pub struct QrSignedIn {
    pub login: UnfinishedLogin,
    pub secrets: Option<Box<SecretsBundle>>,
}

pub(super) async fn sign_in(flow: &mut Flow, start: LoginStart) -> Result<QrSignedIn, FlowEnd> {
    let homeserver = match start {
        LoginStart::Scanned(code) => {
            let scanned = Scanned::read(&code).map_err(ChannelError::from)?;
            if scanned.is_from_new_device() {
                return Err(FlowEnd::WrongKindOfCode);
            }
            let (channel, check_code) = SecureChannel::join(&scanned).await?;
            flow.joined(channel, check_code);
            match scanned.server_name() {
                Some(named) => AuthFlow::discover(named).await?,
                None => named_homeserver(flow).await?,
            }
        }
        LoginStart::Showing { server_name_or_url } => {
            let hosting = AuthFlow::discover(&server_name_or_url).await?;
            let support = RendezvousSupport::of(hosting.net())
                .await
                .map_err(|error| FlowEnd::of_net(error, "Checking for QR code login failed"))?;
            let kind = preferred_kind(support).ok_or(FlowEnd::Unsupported)?;
            let (channel, code) = SecureChannel::host(hosting.net(), kind, Intent::Login).await?;
            flow.show_and_confirm(channel, code).await?;
            named_homeserver(flow).await?
        }
    };
    homeserver.ensure_sliding_sync_supported().await?;
    let net = homeserver.net();
    let grant = DeviceGrant::request(net).await.map_err(|error| {
        match FlowEnd::of_net(error, "Asking for a device code failed") {
            FlowEnd::Unsupported => FlowEnd::UnsupportedProtocol,
            end => end,
        }
    })?;
    let user_code = grant.user_code().to_owned();
    let step = flow.step();
    flow.reached_with(step, |progress| progress.user_code = Some(user_code));
    let request = Message::Protocol(DeviceGrantRequest {
        device_id: grant.device_id().to_string(),
        verification_uri: grant.verification_uri().to_owned(),
        verification_uri_complete: grant.verification_uri_complete().map(str::to_owned),
    });
    // The code gets older while the user carries the check code over to the
    // other device, which answers only after that.
    let accepted = tokio::time::timeout_at(grant.expires(), async {
        flow.send(request).await?;
        flow.receive().await
    })
    .await
    .map_err(|_| FlowEnd::AuthorizationExpired)?;
    match accepted? {
        Message::ProtocolAccepted => {}
        _ => return Err(unexpected()),
    }
    flow.reached(QrLoginStep::WaitingForApproval);
    // The existing device says nothing more before this one has its tokens,
    // unless it gives up: the user may leave it, or its session may run out,
    // long before the device code does.
    let login = tokio::select! {
        biased;
        granted = grant.wait(net) => granted,
        said = flow.receive() => return Err(said.err().unwrap_or_else(unexpected)),
    }
    .map_err(|error| FlowEnd::of_net(error, "The login was not granted"))?;
    flow.reached(QrLoginStep::Finishing);
    // From here on the device is signed in. Without the secrets it is a
    // login like one with a password, which the user verifies afterwards.
    let secrets = match secrets(flow).await {
        Ok(secrets) => Some(secrets),
        Err(end) => {
            eprintln!("meteor: the QR code login got no secrets: {end:?}");
            None
        }
    };
    Ok(QrSignedIn { login, secrets })
}

/// The homeserver the existing device says it is signed in to.
async fn named_homeserver(flow: &mut Flow) -> Result<AuthFlow, FlowEnd> {
    match flow.receive().await? {
        Message::Protocols {
            homeserver,
            offers_device_grant: true,
        } => Ok(AuthFlow::discover(&homeserver).await?),
        Message::Protocols { .. } => Err(FlowEnd::UnsupportedProtocol),
        _ => Err(unexpected()),
    }
}

async fn secrets(flow: &mut Flow) -> Result<Box<SecretsBundle>, FlowEnd> {
    flow.send(Message::Success).await?;
    match flow.receive().await? {
        Message::Secrets(secrets) => Ok(secrets),
        _ => Err(unexpected()),
    }
}

fn unexpected() -> FlowEnd {
    FlowEnd::Channel(ChannelError::UnexpectedMessage)
}
