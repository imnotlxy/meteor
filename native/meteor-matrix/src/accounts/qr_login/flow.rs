//! What signing in and letting in have in common: a channel, the progress
//! the app shows, what the user enters on the way, and how an attempt that
//! failed takes leave of the other device.

use crate::error::OpError;
use matrix_sdk_crypto::matrix_sdk_qrcode::qrcode::QrCode;
use meteor_dto::{ErrorCode, QrLoginFailure, QrLoginProgress, QrLoginStep, VerificationQrCodeData};
use meteor_net::{NetError, OAuthError, auth::rendezvous::RendezvousError};
use tokio::sync::mpsc;

use super::{
    channel::{ChannelError, SecureChannel},
    messages::{FailureReason, Message},
};

/// What the user does while an attempt runs.
#[derive(Debug)]
pub enum Input {
    CheckCode(String),
    /// Whether the app could open the page for approving the new device.
    VerificationOpened(bool),
}

pub(super) type Report = Box<dyn Fn(&QrLoginProgress) + Send + Sync>;

/// Why an attempt ended without a login.
#[derive(Debug)]
pub(super) enum FlowEnd {
    Cancelled,
    Channel(ChannelError),
    /// The other device gave up and said why.
    OtherDevice(FailureReason),
    /// The other device said the user refused, or the server told so itself.
    Declined {
        tell: bool,
    },
    AuthorizationExpired,
    WrongKindOfCode,
    /// The homeserver can't do this at all.
    Unsupported,
    /// The other device wants a way of signing in this one doesn't offer.
    UnsupportedProtocol,
    DeviceAlreadyExists,
    DeviceNotFound,
    CannotOpenVerification,
    NotVerified,
    Failed(OpError),
}

/// The picture of `code`, for the app to draw.
fn modules_of(code: &[u8]) -> Result<VerificationQrCodeData, FlowEnd> {
    let picture = QrCode::new(code).map_err(|error| {
        let message = format!("Failed to encode the QR code: {error}");
        FlowEnd::Failed(OpError::new(ErrorCode::Unknown, message))
    })?;
    let modules = picture
        .to_colors()
        .into_iter()
        .map(|color| color.select('1', '0'))
        .collect();
    Ok(VerificationQrCodeData {
        size: picture.width(),
        modules,
    })
}

impl From<ChannelError> for FlowEnd {
    fn from(error: ChannelError) -> Self {
        Self::Channel(error)
    }
}

impl From<OpError> for FlowEnd {
    fn from(error: OpError) -> Self {
        Self::Failed(error)
    }
}

/// A failure of discovery, which `meteor-net` reports in these words.
impl From<meteor_dto::HubError> for FlowEnd {
    fn from(error: meteor_dto::HubError) -> Self {
        Self::Failed(error.into())
    }
}

impl FlowEnd {
    pub(super) fn of_net(error: NetError, context: &str) -> Self {
        match error {
            NetError::OAuth(OAuthError::NotSupported) => Self::Unsupported,
            NetError::OAuth(OAuthError::Cancelled) => Self::Declined { tell: true },
            NetError::OAuth(OAuthError::DeviceCodeExpired) => Self::AuthorizationExpired,
            error => Self::Failed(error.to_hub_login(context).into()),
        }
    }

    /// What the other device is told. One that ended the attempt itself, or
    /// can't be trusted to be there, is told nothing.
    fn farewell(&self) -> Option<Message> {
        let reason = match self {
            Self::Cancelled => FailureReason::UserCancelled,
            Self::Channel(ChannelError::UnexpectedMessage) => {
                FailureReason::UnexpectedMessageReceived
            }
            Self::Declined { tell: true } => return Some(Message::Declined),
            Self::AuthorizationExpired => FailureReason::AuthorizationExpired,
            Self::UnsupportedProtocol => FailureReason::UnsupportedProtocol,
            Self::DeviceAlreadyExists => FailureReason::DeviceAlreadyExists,
            Self::DeviceNotFound => FailureReason::DeviceNotFound,
            Self::CannotOpenVerification => FailureReason::UnableToOpenVerificationUri,
            Self::Channel(_)
            | Self::OtherDevice(_)
            | Self::Declined { tell: false }
            | Self::WrongKindOfCode
            | Self::Unsupported
            | Self::NotVerified
            | Self::Failed(_) => return None,
        };
        Some(Message::Failure(reason))
    }

    fn shown_as(&self) -> (QrLoginFailure, Option<OpError>) {
        let failure = match self {
            Self::Cancelled => QrLoginFailure::Cancelled,
            Self::Channel(error) => match error {
                ChannelError::Rendezvous(RendezvousError::Expired) => QrLoginFailure::Expired,
                ChannelError::Rendezvous(RendezvousError::Ended) => {
                    QrLoginFailure::OtherDeviceCancelled
                }
                ChannelError::Rendezvous(RendezvousError::Net(error)) => {
                    let error = error
                        .to_hub_login("The devices could not reach each other")
                        .into();
                    return (QrLoginFailure::Error, Some(error));
                }
                ChannelError::Rendezvous(
                    RendezvousError::ConcurrentWrite | RendezvousError::Unreadable(_),
                )
                | ChannelError::Insecure
                | ChannelError::InsecureAddress
                | ChannelError::UnexpectedMessage => QrLoginFailure::Insecure,
                ChannelError::WrongCheckCode => QrLoginFailure::WrongCheckCode,
                ChannelError::NotALoginCode => QrLoginFailure::NotALoginCode,
                ChannelError::CodeTooLong => QrLoginFailure::Unsupported,
            },
            Self::OtherDevice(reason) => match reason {
                FailureReason::UserCancelled => QrLoginFailure::OtherDeviceCancelled,
                FailureReason::AuthorizationExpired => QrLoginFailure::Expired,
                FailureReason::DeviceAlreadyExists => QrLoginFailure::DeviceAlreadyExists,
                FailureReason::DeviceNotFound => QrLoginFailure::DeviceNotFound,
                FailureReason::UnsupportedProtocol => QrLoginFailure::Unsupported,
                FailureReason::UnableToOpenVerificationUri => {
                    QrLoginFailure::CannotOpenVerification
                }
                FailureReason::UnexpectedMessageReceived | FailureReason::Unknown => {
                    QrLoginFailure::OtherDeviceFailed
                }
            },
            Self::Declined { .. } => QrLoginFailure::Declined,
            Self::AuthorizationExpired => QrLoginFailure::Expired,
            Self::WrongKindOfCode => QrLoginFailure::WrongKindOfCode,
            Self::Unsupported | Self::UnsupportedProtocol => QrLoginFailure::Unsupported,
            Self::DeviceAlreadyExists => QrLoginFailure::DeviceAlreadyExists,
            Self::DeviceNotFound => QrLoginFailure::DeviceNotFound,
            Self::CannotOpenVerification => QrLoginFailure::CannotOpenVerification,
            Self::NotVerified => QrLoginFailure::NotVerified,
            Self::Failed(error) => return (QrLoginFailure::Error, Some(error.clone())),
        };
        (failure, None)
    }
}

pub(super) struct Flow {
    channel: Option<SecureChannel>,
    progress: QrLoginProgress,
    report: Report,
    inputs: mpsc::UnboundedReceiver<Input>,
}

impl Flow {
    pub(super) fn new(
        attempt: u64,
        report: Report,
        inputs: mpsc::UnboundedReceiver<Input>,
    ) -> Self {
        let flow = Self {
            channel: None,
            progress: QrLoginProgress::starting(attempt),
            report,
            inputs,
        };
        (flow.report)(&flow.progress);
        flow
    }

    pub(super) fn reached(&mut self, step: QrLoginStep) {
        self.reached_with(step, |_| ());
    }

    pub(super) fn reached_with(
        &mut self,
        step: QrLoginStep,
        fill: impl FnOnce(&mut QrLoginProgress),
    ) {
        self.progress.step = step;
        fill(&mut self.progress);
        (self.report)(&self.progress);
    }

    pub(super) fn step(&self) -> QrLoginStep {
        self.progress.step
    }

    /// This device scanned, and shows the check code for the other one.
    pub(super) fn joined(&mut self, channel: SecureChannel, check_code: String) {
        self.channel = Some(channel);
        self.reached_with(QrLoginStep::ShowingCheckCode, |progress| {
            progress.check_code = Some(check_code);
        });
    }

    /// This device shows `code`, and the user brings the check code of the
    /// one that scanned it.
    pub(super) async fn show_and_confirm(
        &mut self,
        channel: SecureChannel,
        code: Vec<u8>,
    ) -> Result<(), FlowEnd> {
        self.channel = Some(channel);
        let modules = modules_of(&code)?;
        self.reached_with(QrLoginStep::ShowingQr, |progress| {
            progress.qr = Some(code);
            progress.qr_code = Some(modules);
        });
        self.channel()?.accept().await?;
        self.reached(QrLoginStep::EnteringCheckCode);
        let check_code = self.check_code().await?;
        self.channel()?.confirm(&check_code)?;
        self.reached(QrLoginStep::Confirming);
        Ok(())
    }

    pub(super) fn channel(&mut self) -> Result<&mut SecureChannel, FlowEnd> {
        self.channel
            .as_mut()
            .ok_or(FlowEnd::Channel(ChannelError::Insecure))
    }

    pub(super) async fn send(&mut self, message: Message) -> Result<(), FlowEnd> {
        Ok(self.channel()?.send(&message).await?)
    }

    /// The next message, unless it is the other device taking its leave.
    pub(super) async fn receive(&mut self) -> Result<Message, FlowEnd> {
        match self.channel()?.receive().await? {
            Message::Failure(reason) => Err(FlowEnd::OtherDevice(reason)),
            Message::Declined => Err(FlowEnd::Declined { tell: false }),
            message => Ok(message),
        }
    }

    /// The check code the user enters, unless the attempt ends before: the
    /// other device may give up, and the session lasts only so long.
    async fn check_code(&mut self) -> Result<String, FlowEnd> {
        let Some(channel) = self.channel.as_mut() else {
            return Err(FlowEnd::Channel(ChannelError::Insecure));
        };
        loop {
            tokio::select! {
                biased;
                input = self.inputs.recv() => match input {
                    Some(Input::CheckCode(code)) => return Ok(code),
                    Some(Input::VerificationOpened(_)) => {}
                    None => return Err(FlowEnd::Cancelled),
                },
                early = channel.receive_early() => match early? {
                    // Taking leave is all that is believed of a device that
                    // is not confirmed: whoever can write into the session
                    // can end it anyway.
                    Message::Failure(reason) => return Err(FlowEnd::OtherDevice(*reason)),
                    Message::Declined => return Err(FlowEnd::Declined { tell: false }),
                    _ => {}
                },
            }
        }
    }

    pub(super) async fn verification_opened(&mut self) -> Result<bool, FlowEnd> {
        loop {
            match self.inputs.recv().await {
                Some(Input::VerificationOpened(opened)) => return Ok(opened),
                Some(Input::CheckCode(_)) => {}
                None => return Err(FlowEnd::Cancelled),
            }
        }
    }

    /// The attempt is over. A session that is of no more use to the other
    /// device ends on the server; one that holds this device's last word
    /// stays for the other one to read, and runs out by itself.
    pub(super) async fn finish<T>(
        mut self,
        ended: Result<T, FlowEnd>,
        last_word_sent: bool,
    ) -> Option<T> {
        let end = match ended {
            Ok(result) => {
                self.reached(QrLoginStep::Done);
                if let Some(channel) = self.channel.take()
                    && !last_word_sent
                {
                    channel.close().await;
                }
                return Some(result);
            }
            Err(end) => end,
        };
        let (failure, error) = end.shown_as();
        self.reached_with(QrLoginStep::Failed, |progress| {
            progress.failure = Some(failure);
            progress.error_code = error.as_ref().map(|error| error.code);
            progress.error = error.map(|error| error.message);
        });
        let mut channel = self.channel.take()?;
        // The other device's time is up as well; ending the session under it
        // would have it tell its user that this one gave up.
        if matches!(
            end,
            FlowEnd::Channel(ChannelError::Rendezvous(RendezvousError::Expired))
        ) {
            return None;
        }
        match end.farewell() {
            Some(farewell) if channel.is_open() => {
                if channel.send(&farewell).await.is_err() {
                    channel.close().await;
                }
            }
            _ => channel.close().await,
        }
        None
    }
}
