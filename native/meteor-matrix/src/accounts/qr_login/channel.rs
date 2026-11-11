//! The secure channel two devices open through a rendezvous session: the one
//! that shows the QR code hosts it, the one that scans it joins, and a check
//! code the user carries from the scanning device to the showing one proves
//! that nobody sits between them.
//!
//! A 2024 session is secured with ECIES and an MSC4388 session with HPKE,
//! both from `vodozemac`.

use matrix_sdk_crypto::types::qr_login::{
    Msc4108IntentData, QrCodeData, QrCodeIntent, QrCodeIntentData,
};
use matrix_sdk_crypto::vodozemac::{
    Curve25519PublicKey,
    ecies::{self, Ecies, EstablishedEcies},
    hpke::{self, EstablishedHpkeChannel, HpkeRecipientChannel, HpkeSenderChannel},
};
use meteor_net::{
    Net,
    auth::rendezvous::{Rendezvous, RendezvousError, RendezvousKind},
};
use url::Url;

use super::messages::Message;

const INITIATE: &[u8] = b"MATRIX_QR_CODE_LOGIN_INITIATE";
const OK: &[u8] = b"MATRIX_QR_CODE_LOGIN_OK";
const MSC4388_PREFIX: &[u8] = b"IO_ELEMENT_MSC4388";

#[derive(Debug, thiserror::Error)]
pub(super) enum ChannelError {
    #[error(transparent)]
    Rendezvous(#[from] RendezvousError),
    /// The other side said something the handshake doesn't allow, or what it
    /// sent can't be opened. Whoever it is, it isn't the device the user holds.
    #[error("the channel is not secure")]
    Insecure,
    #[error("the check code is not the one of this channel")]
    WrongCheckCode,
    #[error("the QR code is not one for signing in")]
    NotALoginCode,
    /// The code leads to an address that isn't safe to talk to.
    #[error("the QR code leads to an insecure address")]
    InsecureAddress,
    /// The other side sent a message that has no place at this point.
    #[error("the other device sent a message out of turn")]
    UnexpectedMessage,
}

/// Which device shows the code: the new one to sign in, or the existing one
/// to take a new one in.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Intent {
    Login,
    Reciprocate { server_name: String },
}

/// A QR code that was scanned.
pub(super) struct Scanned {
    code: QrCodeData,
    /// The homeserver's address as the MSC4388 code spells it, which both
    /// devices authenticate byte for byte.
    base_url: Option<String>,
}

impl Scanned {
    pub(super) fn read(bytes: &[u8]) -> Result<Self, ChannelError> {
        let code = QrCodeData::from_bytes(bytes).map_err(|_| ChannelError::NotALoginCode)?;
        let base_url = match code.intent_data() {
            QrCodeIntentData::Msc4388 { .. } => {
                Some(spelled_base_url(bytes).ok_or(ChannelError::NotALoginCode)?)
            }
            QrCodeIntentData::Msc4108 { .. } => None,
        };
        Ok(Self { code, base_url })
    }

    pub(super) fn is_from_new_device(&self) -> bool {
        self.code.intent() == QrCodeIntent::Login
    }

    /// The server a 2024 code of an existing device names.
    pub(super) fn server_name(&self) -> Option<&str> {
        match self.code.intent_data() {
            QrCodeIntentData::Msc4108 {
                data: Msc4108IntentData::Reciprocate { server_name },
                ..
            } => Some(server_name),
            _ => None,
        }
    }
}

fn spelled_base_url(code: &[u8]) -> Option<String> {
    const KEY_AT: usize = MSC4388_PREFIX.len() + 2;
    let fields = code.get(KEY_AT + Curve25519PublicKey::LENGTH..)?;
    let (_, fields) = length_prefixed(fields)?;
    let (base_url, _) = length_prefixed(fields)?;
    String::from_utf8(base_url.to_vec()).ok()
}

fn length_prefixed(bytes: &[u8]) -> Option<(&[u8], &[u8])> {
    let (length, rest) = bytes.split_first_chunk::<2>()?;
    rest.split_at_checked(u16::from_be_bytes(*length).into())
}

enum HostKey {
    Ecies(Ecies),
    Hpke(HpkeRecipientChannel, String),
}

enum Cipher {
    Ecies(Box<EstablishedEcies>),
    Hpke {
        channel: Box<EstablishedHpkeChannel>,
        base_url: String,
    },
}

enum Stage {
    /// The code is shown and nobody scanned it yet.
    Hosting(HostKey),
    /// The other device joined. Until the user brought its check code, this
    /// one must not say anything more.
    Unconfirmed(Cipher),
    Open(Cipher),
    /// The handshake failed half way.
    Broken,
}

pub(super) struct SecureChannel {
    rendezvous: Rendezvous,
    stage: Stage,
}

impl SecureChannel {
    /// Opens a session on the homeserver of `net`, and returns what goes into
    /// the QR code for it.
    pub(super) async fn host(
        net: &Net,
        kind: RendezvousKind,
        intent: Intent,
    ) -> Result<(Self, Vec<u8>), ChannelError> {
        let rendezvous = Rendezvous::create(net, kind).await?;
        let (key, code) = match (rendezvous.url(), rendezvous.id()) {
            (Some(url), _) => {
                let ecies = Ecies::new();
                let intent = match intent {
                    Intent::Login => Msc4108IntentData::Login,
                    Intent::Reciprocate { server_name } => {
                        Msc4108IntentData::Reciprocate { server_name }
                    }
                };
                let code = QrCodeData::new_msc4108(ecies.public_key(), url.clone(), intent);
                (HostKey::Ecies(ecies), code)
            }
            (None, Some(id)) => {
                let hpke = HpkeRecipientChannel::new();
                let intent = match intent {
                    Intent::Login => QrCodeIntent::Login,
                    Intent::Reciprocate { .. } => QrCodeIntent::Reciprocate,
                };
                let base_url = net.homeserver().clone();
                let code =
                    QrCodeData::new_msc4388(hpke.public_key(), id.to_owned(), base_url, intent);
                // Both devices authenticate the address as the code spells
                // it, which is not how `Url` does.
                let spelled =
                    spelled_base_url(&code.to_bytes()).ok_or(ChannelError::NotALoginCode)?;
                (HostKey::Hpke(hpke, spelled), code)
            }
            (None, None) => return Err(ChannelError::Insecure),
        };
        let channel = Self {
            rendezvous,
            stage: Stage::Hosting(key),
        };
        Ok((channel, code.to_bytes()))
    }

    /// Waits for the device that scanned the code and answers it.
    pub(super) async fn accept(&mut self) -> Result<(), ChannelError> {
        let Stage::Hosting(key) = std::mem::replace(&mut self.stage, Stage::Broken) else {
            return Err(ChannelError::Insecure);
        };
        let initiated_at = self.rendezvous.position().to_owned();
        let initiate = self.rendezvous.receive().await?;
        let (cipher, answer) = match key {
            HostKey::Ecies(ecies) => {
                let initiate =
                    ecies::InitialMessage::decode(&initiate).map_err(|_| ChannelError::Insecure)?;
                let mut opened = ecies
                    .establish_inbound_channel(&initiate)
                    .map_err(|_| ChannelError::Insecure)?;
                if opened.message != INITIATE {
                    return Err(ChannelError::Insecure);
                }
                let answer = opened.ecies.encrypt(OK).encode();
                (Cipher::Ecies(Box::new(opened.ecies)), answer)
            }
            HostKey::Hpke(hpke, base_url) => {
                let initiate =
                    hpke::InitialMessage::decode(&initiate).map_err(|_| ChannelError::Insecure)?;
                let aad = self.aad(&base_url, &initiated_at);
                let opened = hpke
                    .establish_channel(&initiate, &aad)
                    .map_err(|_| ChannelError::Insecure)?;
                if opened.message != INITIATE {
                    return Err(ChannelError::Insecure);
                }
                let aad = self.aad(&base_url, self.rendezvous.position());
                let answered = opened.channel.establish_bidirectional_channel(OK, &aad);
                let cipher = Cipher::Hpke {
                    channel: Box::new(answered.channel),
                    base_url,
                };
                (cipher, answered.message.encode())
            }
        };
        self.rendezvous.send(answer).await?;
        self.stage = Stage::Unconfirmed(cipher);
        Ok(())
    }

    /// Takes the check code the user read off the device that scanned.
    pub(super) fn confirm(&mut self, check_code: &str) -> Result<(), ChannelError> {
        let Stage::Unconfirmed(cipher) = std::mem::replace(&mut self.stage, Stage::Broken) else {
            return Err(ChannelError::Insecure);
        };
        if check_code.trim() != cipher.check_code() {
            return Err(ChannelError::WrongCheckCode);
        }
        self.stage = Stage::Open(cipher);
        Ok(())
    }

    /// Joins the session of a scanned code, and returns the check code the
    /// user has to carry over to the device that shows it.
    pub(super) async fn join(scanned: &Scanned) -> Result<(Self, String), ChannelError> {
        let their_key = scanned.code.public_key();
        match scanned.code.intent_data() {
            QrCodeIntentData::Msc4108 { rendezvous_url, .. } => {
                let net = anonymous_at(rendezvous_url)?;
                let (mut rendezvous, held) =
                    Rendezvous::join_etag(&net, rendezvous_url.clone()).await?;
                if !held.is_empty() {
                    return Err(ChannelError::Insecure);
                }
                let opened = Ecies::new()
                    .establish_outbound_channel(their_key, INITIATE)
                    .map_err(|_| ChannelError::Insecure)?;
                let mut ecies = opened.ecies;
                rendezvous.send(opened.message.encode()).await?;
                let answer = rendezvous.receive().await?;
                let answer = ecies::Message::decode(&answer).map_err(|_| ChannelError::Insecure)?;
                let answer = ecies.decrypt(&answer).map_err(|_| ChannelError::Insecure)?;
                if answer != OK {
                    return Err(ChannelError::Insecure);
                }
                let cipher = Cipher::Ecies(Box::new(ecies));
                let check_code = cipher.check_code();
                let channel = Self {
                    rendezvous,
                    stage: Stage::Open(cipher),
                };
                Ok((channel, check_code))
            }
            QrCodeIntentData::Msc4388 {
                rendezvous_id,
                base_url,
            } => {
                let spelled = scanned
                    .base_url
                    .clone()
                    .ok_or(ChannelError::NotALoginCode)?;
                let net = anonymous_at(base_url)?;
                let (rendezvous, held) = Rendezvous::join_sequenced(&net, rendezvous_id).await?;
                if !held.is_empty() {
                    return Err(ChannelError::Insecure);
                }
                let mut channel = Self {
                    rendezvous,
                    stage: Stage::Broken,
                };
                let aad = channel.aad(&spelled, channel.rendezvous.position());
                let opened = HpkeSenderChannel::new()
                    .establish_channel(their_key, INITIATE, &aad)
                    .map_err(|_| ChannelError::Insecure)?;
                channel.rendezvous.send(opened.message.encode()).await?;
                let aad = channel.aad(&spelled, channel.rendezvous.position());
                let answer = channel.rendezvous.receive().await?;
                let answer =
                    hpke::InitialResponse::decode(&answer).map_err(|_| ChannelError::Insecure)?;
                let answered = opened
                    .channel
                    .establish_bidirectional_channel(&answer, &aad)
                    .map_err(|_| ChannelError::Insecure)?;
                if answered.message != OK {
                    return Err(ChannelError::Insecure);
                }
                let cipher = Cipher::Hpke {
                    channel: Box::new(answered.channel),
                    base_url: spelled,
                };
                let check_code = cipher.check_code();
                channel.stage = Stage::Open(cipher);
                Ok((channel, check_code))
            }
        }
    }

    /// Whether messages can go through it. A channel that is not open can
    /// only be closed.
    pub(super) fn is_open(&self) -> bool {
        matches!(self.stage, Stage::Open(_))
    }

    pub(super) async fn send(&mut self, message: &Message) -> Result<(), ChannelError> {
        let wire = self.rendezvous.kind();
        let position = self.rendezvous.position().to_owned();
        let aad_parts = self.aad_parts();
        let Stage::Open(cipher) = &mut self.stage else {
            return Err(ChannelError::Insecure);
        };
        let plaintext = message.encode(wire);
        let sealed = match cipher {
            Cipher::Ecies(ecies) => ecies.encrypt(plaintext.as_bytes()).encode(),
            Cipher::Hpke { channel, base_url } => {
                let aad = aad_of(base_url, &aad_parts, &position);
                channel.seal(plaintext.as_bytes(), &aad).encode()
            }
        };
        self.rendezvous.send(sealed).await?;
        Ok(())
    }

    pub(super) async fn receive(&mut self) -> Result<Message, ChannelError> {
        let wire = self.rendezvous.kind();
        let position = self.rendezvous.position().to_owned();
        let aad_parts = self.aad_parts();
        let sealed = self.rendezvous.receive().await?;
        let Stage::Open(cipher) = &mut self.stage else {
            return Err(ChannelError::Insecure);
        };
        let plaintext = match cipher {
            Cipher::Ecies(ecies) => ecies::Message::decode(&sealed)
                .ok()
                .and_then(|sealed| ecies.decrypt(&sealed).ok()),
            Cipher::Hpke { channel, base_url } => {
                let aad = aad_of(base_url, &aad_parts, &position);
                hpke::Message::decode(&sealed)
                    .ok()
                    .and_then(|sealed| channel.open(&sealed, &aad).ok())
            }
        };
        let plaintext = plaintext.ok_or(ChannelError::Insecure)?;
        let plaintext = String::from_utf8(plaintext).map_err(|_| ChannelError::Insecure)?;
        Message::decode(&plaintext, wire).map_err(|_| ChannelError::UnexpectedMessage)
    }

    /// Ends the session on the server, so that nothing can be done with it
    /// any more.
    pub(super) async fn close(self) {
        self.rendezvous.close().await;
    }

    fn aad_parts(&self) -> String {
        self.rendezvous.id().unwrap_or_default().to_owned()
    }

    fn aad(&self, base_url: &str, position: &str) -> Vec<u8> {
        aad_of(base_url, &self.aad_parts(), position)
    }
}

impl Cipher {
    fn check_code(&self) -> String {
        match self {
            Self::Ecies(ecies) => {
                let digits = ecies
                    .check_code()
                    .to_digit(ecies::DigitMode::AllowLeadingZero);
                format!("{digits:02}")
            }
            Self::Hpke { channel, .. } => channel
                .check_code()
                .to_digit(hpke::DigitMode::NoLeadingZero)
                .to_string(),
        }
    }
}

/// What an MSC4388 payload is bound to: the session it is in, and the payload
/// it replaces.
fn aad_of(base_url: &str, rendezvous_id: &str, sequence_token: &str) -> Vec<u8> {
    let mut aad = Vec::new();
    for part in [base_url, rendezvous_id, sequence_token] {
        // The protocol holds all three under 256 bytes; a longer one makes
        // an AAD the other device doesn't have, and the channel fails.
        aad.push(u8::try_from(part.len()).unwrap_or(u8::MAX));
        aad.extend_from_slice(part.as_bytes());
    }
    aad
}

/// Nothing of the account goes to a server a QR code names, which need not
/// be the account's.
fn anonymous_at(address: &Url) -> Result<Net, ChannelError> {
    if !Net::is_secure_address(address) {
        return Err(ChannelError::InsecureAddress);
    }
    Net::anonymous(address.clone()).map_err(|error| RendezvousError::Net(error).into())
}

#[cfg(test)]
#[path = "channel_tests.rs"]
mod tests;
