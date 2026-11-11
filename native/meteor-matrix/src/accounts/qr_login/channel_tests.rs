//! Two devices opening a channel through a server that keeps rendezvous
//! sessions, and what becomes of it when someone else has a hand in it.

use super::{ChannelError, Intent, Scanned, SecureChannel};
use crate::accounts::qr_login::messages::{FailureReason, Message};
use matrix_sdk_crypto::{
    types::qr_login::{Msc4108IntentData, QrCodeData},
    vodozemac::Curve25519PublicKey,
};
use meteor_net::{
    Net,
    auth::rendezvous::{
        RendezvousError,
        RendezvousKind::{self, Etag, Sequenced},
        poll_every_in_tests,
    },
    testing::{FakeRendezvous, Route, headed_server},
};
use serde_json::json;
use std::time::Duration;
use url::Url;

async fn homeserver_with(sessions: &FakeRendezvous) -> Net {
    poll_every_in_tests(Duration::from_millis(5));
    let sessions = sessions.clone();
    let (url, _) = headed_server(move |asked| {
        sessions.answer(asked).unwrap_or_else(|| {
            Route::ok(json!({
                "versions": ["v1.15"],
                "unstable_features": { "org.matrix.msc4108": true },
            }))
        })
    })
    .await;
    let url = Url::parse(&url).unwrap_or_else(|error| panic!("{error}"));
    Net::anonymous(url).unwrap_or_else(|error| panic!("{error}"))
}

async fn hosted(net: &Net, kind: RendezvousKind) -> (SecureChannel, Vec<u8>) {
    match SecureChannel::host(net, kind, Intent::Login).await {
        Ok(hosted) => hosted,
        Err(error) => panic!("{error}"),
    }
}

fn scanned(code: &[u8]) -> Scanned {
    match Scanned::read(code) {
        Ok(scanned) => scanned,
        Err(error) => panic!("{error}"),
    }
}

/// Both ends, after the scanning device joined and before the user brought
/// its check code over.
async fn met(net: &Net, kind: RendezvousKind) -> (SecureChannel, SecureChannel, String) {
    let (mut host, code) = hosted(net, kind).await;
    let joining = tokio::spawn(async move { SecureChannel::join(&scanned(&code)).await });
    if let Err(error) = host.accept().await {
        panic!("{error}");
    }
    match joining.await {
        Ok(Ok((guest, check_code))) => (host, guest, check_code),
        Ok(Err(error)) => panic!("{error}"),
        Err(error) => panic!("{error}"),
    }
}

async fn opened(net: &Net, kind: RendezvousKind) -> (SecureChannel, SecureChannel) {
    let (mut host, guest, check_code) = met(net, kind).await;
    if let Err(error) = host.confirm(&check_code) {
        panic!("{error}");
    }
    (host, guest)
}

async fn messages_go_both_ways(kind: RendezvousKind) {
    let sessions = FakeRendezvous::default();
    let net = homeserver_with(&sessions).await;
    let (mut host, mut guest) = opened(&net, kind).await;

    assert!(guest.send(&Message::Success).await.is_ok());
    assert!(matches!(host.receive().await, Ok(Message::Success)));
    assert!(host.send(&Message::ProtocolAccepted).await.is_ok());
    assert!(matches!(
        guest.receive().await,
        Ok(Message::ProtocolAccepted)
    ));
    let farewell = Message::Failure(FailureReason::UserCancelled);
    assert!(host.send(&farewell).await.is_ok());
    assert!(matches!(
        guest.receive().await,
        Ok(Message::Failure(FailureReason::UserCancelled))
    ));
    let on_the_server = sessions.payloads().concat();
    assert!(!on_the_server.contains("m.login"), "{on_the_server}");

    guest.close().await;
    assert_eq!(sessions.open(), 0);
}

#[tokio::test]
async fn messages_go_both_ways_through_a_2024_channel() {
    messages_go_both_ways(Etag).await;
}

#[tokio::test]
async fn messages_go_both_ways_through_an_msc4388_channel() {
    messages_go_both_ways(Sequenced).await;
}

fn is_two_digits(check_code: &str) -> bool {
    check_code.len() == 2 && check_code.bytes().all(|digit| digit.is_ascii_digit())
}

async fn only_the_right_check_code_opens_the_channel(kind: RendezvousKind) {
    let net = homeserver_with(&FakeRendezvous::default()).await;
    let (mut host, _guest, check_code) = met(&net, kind).await;
    assert!(is_two_digits(&check_code), "{check_code}");
    let other_code = match check_code.as_str() {
        "42" => "43",
        _ => "42",
    };

    assert!(matches!(
        host.send(&Message::Success).await,
        Err(ChannelError::Insecure)
    ));
    let confirmed = host.confirm(other_code);

    assert!(matches!(confirmed, Err(ChannelError::WrongCheckCode)));
    assert!(!host.is_open());
    assert!(matches!(
        host.confirm(&check_code),
        Err(ChannelError::Insecure)
    ));
}

#[tokio::test]
async fn only_the_right_check_code_opens_a_2024_channel() {
    only_the_right_check_code_opens_the_channel(Etag).await;
}

#[tokio::test]
async fn only_the_right_check_code_opens_an_msc4388_channel() {
    only_the_right_check_code_opens_the_channel(Sequenced).await;
}

#[tokio::test]
async fn an_msc4388_check_code_is_never_spelled_with_a_leading_zero() {
    let net = homeserver_with(&FakeRendezvous::default()).await;
    for _ in 0..12 {
        let (_host, _guest, check_code) = met(&net, Sequenced).await;
        assert!(!check_code.starts_with('0'), "{check_code}");
    }
}

async fn a_session_someone_wrote_to_first_is_not_joined(kind: RendezvousKind) {
    let sessions = FakeRendezvous::default();
    let net = homeserver_with(&sessions).await;
    let (_host, code) = hosted(&net, kind).await;
    sessions.intrude("someone was here first");

    let joined = SecureChannel::join(&scanned(&code)).await;

    assert!(matches!(joined, Err(ChannelError::Insecure)));
    assert_eq!(sessions.payloads(), ["someone was here first"]);
}

#[tokio::test]
async fn a_2024_session_someone_wrote_to_first_is_not_joined() {
    a_session_someone_wrote_to_first_is_not_joined(Etag).await;
}

#[tokio::test]
async fn an_msc4388_session_someone_wrote_to_first_is_not_joined() {
    a_session_someone_wrote_to_first_is_not_joined(Sequenced).await;
}

async fn a_host_takes_no_one_without_its_key(kind: RendezvousKind) {
    let sessions = FakeRendezvous::default();
    let net = homeserver_with(&sessions).await;
    let (mut host, _) = hosted(&net, kind).await;
    sessions.intrude("bm90IGEgaGFuZHNoYWtl");

    assert!(matches!(host.accept().await, Err(ChannelError::Insecure)));
    assert!(!host.is_open());
}

#[tokio::test]
async fn a_2024_host_takes_no_one_without_its_key() {
    a_host_takes_no_one_without_its_key(Etag).await;
}

#[tokio::test]
async fn an_msc4388_host_takes_no_one_without_its_key() {
    a_host_takes_no_one_without_its_key(Sequenced).await;
}

async fn what_someone_else_wrote_is_not_read_as_a_message(kind: RendezvousKind) {
    let sessions = FakeRendezvous::default();
    let net = homeserver_with(&sessions).await;
    let (mut host, _guest) = opened(&net, kind).await;
    sessions.intrude(&Message::Success.encode(kind));

    assert!(matches!(host.receive().await, Err(ChannelError::Insecure)));
}

#[tokio::test]
async fn what_someone_else_wrote_into_a_2024_session_is_not_read_as_a_message() {
    what_someone_else_wrote_is_not_read_as_a_message(Etag).await;
}

#[tokio::test]
async fn what_someone_else_wrote_into_an_msc4388_session_is_not_read_as_a_message() {
    what_someone_else_wrote_is_not_read_as_a_message(Sequenced).await;
}

#[tokio::test]
async fn an_msc4388_payload_only_opens_where_it_was_written() {
    let sessions = FakeRendezvous::default();
    let net = homeserver_with(&sessions).await;
    let (mut host, mut guest) = opened(&net, Sequenced).await;
    assert!(guest.send(&Message::Success).await.is_ok());
    let sealed = sessions.payloads().concat();
    assert!(matches!(host.receive().await, Ok(Message::Success)));
    assert!(host.send(&Message::ProtocolAccepted).await.is_ok());
    assert!(guest.receive().await.is_ok());

    sessions.intrude(&sealed);

    assert!(matches!(host.receive().await, Err(ChannelError::Insecure)));
}

#[tokio::test]
async fn a_session_that_ran_out_ends_the_channel_as_expired() {
    let sessions = FakeRendezvous::default();
    let net = homeserver_with(&sessions).await;
    let (mut host, _guest) = opened(&net, Etag).await;
    sessions.expire_all();

    assert!(matches!(
        host.receive().await,
        Err(ChannelError::Rendezvous(RendezvousError::Expired))
    ));
}

fn some_key() -> Curve25519PublicKey {
    Curve25519PublicKey::from_bytes([7; 32])
}

#[tokio::test]
async fn a_code_leading_to_an_address_anyone_could_answer_at_is_not_followed() {
    let Ok(address) = Url::parse("http://rendezvous.example.org/session") else {
        panic!("not an address");
    };
    let code = QrCodeData::new_msc4108(some_key(), address, Msc4108IntentData::Login).to_bytes();

    let joined = SecureChannel::join(&scanned(&code)).await;

    assert!(matches!(joined, Err(ChannelError::InsecureAddress)));
}

#[test]
fn a_code_for_something_else_is_no_login_code() {
    for code in [&b"https://example.org/"[..], b"MATRIX", b""] {
        assert!(matches!(
            Scanned::read(code),
            Err(ChannelError::NotALoginCode)
        ));
    }
}

#[tokio::test]
async fn the_code_tells_which_device_shows_it_and_where_it_is_signed_in() {
    let net = homeserver_with(&FakeRendezvous::default()).await;
    let (_new, code) = hosted(&net, Etag).await;
    assert!(scanned(&code).is_from_new_device());
    assert_eq!(scanned(&code).server_name(), None);

    let intent = Intent::Reciprocate {
        server_name: "https://matrix.example.org/".to_owned(),
    };
    for kind in [Etag, Sequenced] {
        let Ok((_existing, code)) = SecureChannel::host(&net, kind, intent.clone()).await else {
            panic!("no session");
        };
        let scanned = scanned(&code);
        assert!(!scanned.is_from_new_device());
        let named = (kind == Etag).then_some("https://matrix.example.org/");
        assert_eq!(scanned.server_name(), named);
    }
}

fn msc4388_code(base_url: &str) -> Vec<u8> {
    let mut code = b"IO_ELEMENT_MSC4388".to_vec();
    code.extend([0x03, 0x00]);
    code.extend(some_key().to_bytes());
    for field in ["session", base_url] {
        let length = u16::try_from(field.len()).unwrap_or_default();
        code.extend(length.to_be_bytes());
        code.extend(field.as_bytes());
    }
    code
}

#[test]
fn the_address_in_an_msc4388_code_is_kept_as_it_is_spelled() {
    // The other device authenticates the bytes it wrote, not what a URL
    // parser makes of them.
    for spelled in ["https://matrix.example.org", "https://MATRIX.example.org/"] {
        let scanned = scanned(&msc4388_code(spelled));
        assert_eq!(scanned.base_url.as_deref(), Some(spelled));
    }
}
