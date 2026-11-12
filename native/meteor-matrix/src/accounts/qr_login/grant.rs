//! The existing device's part: it opens a channel to the new device, sends
//! its user to the authorization server to approve that device, and hands
//! over the encryption secrets once the device is there.

use matrix_sdk_crypto::types::SecretsBundle;
use meteor_dto::QrLoginStep;
use meteor_net::{
    Net, NetError,
    auth::{
        device_grant,
        rendezvous::{RendezvousKind, RendezvousSupport},
    },
};
use reqwest::StatusCode;
use ruma::{OwnedDeviceId, api::client::device::get_device};
use url::Url;

use super::{
    channel::{ChannelError, Intent, SecureChannel},
    code::Scanned,
    flow::{Flow, FlowEnd},
    messages::{DeviceGrantRequest, Message},
    preferred_kind,
};

/// How the existing device meets the new one.
pub enum GrantStart {
    /// It scanned the code the new device shows.
    Scanned(Vec<u8>),
    /// It shows a code itself.
    Showing,
}

/// What the existing device brings along.
pub struct Granting {
    pub net: Net,
    /// What makes the new device a verified one. A device that has none
    /// can't let another one in.
    pub secrets: Option<SecretsBundle>,
}

pub(super) async fn let_in(
    flow: &mut Flow,
    granting: Granting,
    start: GrantStart,
) -> Result<(), FlowEnd> {
    let Granting { net, secrets } = granting;
    let secrets = secrets.ok_or(FlowEnd::NotVerified)?;
    let grants = device_grant::is_supported(&net)
        .await
        .map_err(|error| FlowEnd::of_net(error, "Checking for QR code login failed"))?;
    if !grants {
        return Err(FlowEnd::Unsupported);
    }
    let homeserver = net.homeserver().to_string();
    let names_homeserver = match start {
        GrantStart::Scanned(code) => {
            let scanned = Scanned::read(&code).map_err(ChannelError::from)?;
            if !scanned.is_from_new_device() {
                return Err(FlowEnd::WrongKindOfCode);
            }
            let (channel, check_code) = SecureChannel::join(&scanned).await?;
            flow.joined(channel, check_code);
            true
        }
        GrantStart::Showing => {
            let support = RendezvousSupport::of(&net)
                .await
                .map_err(|error| FlowEnd::of_net(error, "Checking for QR code login failed"))?;
            let kind = preferred_kind(support).ok_or(FlowEnd::Unsupported)?;
            let intent = Intent::Reciprocate {
                server_name: homeserver.clone(),
            };
            let (channel, code) = SecureChannel::host(&net, kind, intent).await?;
            flow.show_and_confirm(channel, code).await?;
            // The 2024 code already told the new device where to sign in.
            kind == RendezvousKind::Sequenced
        }
    };
    if names_homeserver {
        flow.send(Message::Protocols {
            homeserver,
            offers_device_grant: true,
        })
        .await?;
    }
    let request = match flow.receive().await? {
        Message::Protocol(request) => request,
        Message::UnknownProtocol => return Err(FlowEnd::UnsupportedProtocol),
        _ => return Err(unexpected()),
    };
    let device_id = OwnedDeviceId::from(request.device_id.as_str());
    if device_exists(&net, &device_id).await? {
        return Err(FlowEnd::DeviceAlreadyExists);
    }
    let verification_uri = approval_page(&request).ok_or(FlowEnd::CannotOpenVerification)?;
    flow.reached_with(QrLoginStep::OpeningVerification, |progress| {
        progress.verification_uri = Some(verification_uri);
    });
    if !flow.verification_opened().await? {
        return Err(FlowEnd::CannotOpenVerification);
    }
    flow.send(Message::ProtocolAccepted).await?;
    flow.reached(QrLoginStep::WaitingForApproval);
    match flow.receive().await? {
        Message::Success => {}
        _ => return Err(unexpected()),
    }
    // The secrets only go to a device the homeserver knows as one of this
    // user's: whoever sits at the other end could claim anything.
    if !device_exists(&net, &device_id).await? {
        return Err(FlowEnd::DeviceNotFound);
    }
    flow.reached(QrLoginStep::Finishing);
    flow.send(Message::Secrets(Box::new(secrets))).await
}

/// The page to open is whatever the other device says, so at least it has
/// to be one nobody on the way can replace.
fn approval_page(request: &DeviceGrantRequest) -> Option<String> {
    let page = request
        .verification_uri_complete
        .as_ref()
        .unwrap_or(&request.verification_uri);
    let address = Url::parse(page).ok()?;
    Net::is_secure_address(&address).then(|| page.clone())
}

async fn device_exists(net: &Net, device_id: &OwnedDeviceId) -> Result<bool, FlowEnd> {
    let asked = net
        .send(get_device::v3::Request::new(device_id.clone()))
        .await;
    match asked {
        Ok(_) => Ok(true),
        Err(error) if error.status() == Some(StatusCode::NOT_FOUND) => Ok(false),
        Err(error) => Err(not_checked(error)),
    }
}

fn not_checked(error: NetError) -> FlowEnd {
    FlowEnd::of_net(error, "Looking for the new device failed")
}

fn unexpected() -> FlowEnd {
    FlowEnd::Channel(ChannelError::UnexpectedMessage)
}
