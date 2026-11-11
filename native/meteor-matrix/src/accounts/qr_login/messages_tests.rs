//! The messages in both shapes, as the specifications spell them.

use super::{DeviceGrantRequest, FailureReason, Message};
use meteor_net::auth::rendezvous::RendezvousKind::{self, Etag, Sequenced};
use serde_json::{Value, json};

fn written(message: &Message, wire: RendezvousKind) -> Value {
    serde_json::from_str(&message.encode(wire)).unwrap_or_else(|error| panic!("{error}"))
}

fn read(message: &Value, wire: RendezvousKind) -> Message {
    match Message::decode(&message.to_string(), wire) {
        Ok(message) => message,
        Err(unreadable) => panic!("{message}: {unreadable:?}"),
    }
}

fn request() -> Message {
    Message::Protocol(DeviceGrantRequest {
        device_id: "NEWDEVICE".to_owned(),
        verification_uri: "https://id.example.org/link".to_owned(),
        verification_uri_complete: Some("https://id.example.org/link?code=7TS6AY".to_owned()),
    })
}

fn bundle() -> Value {
    json!({
        "cross_signing": {
            "master_key": "master",
            "self_signing_key": "self-signing",
            "user_signing_key": "user-signing",
        },
        "backup": {
            "algorithm": "m.megolm_backup.v1.curve25519-aes-sha2",
            "key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            "backup_version": "7",
        },
    })
}

fn secrets() -> Message {
    match serde_json::from_value(bundle()) {
        Ok(bundle) => Message::Secrets(Box::new(bundle)),
        Err(error) => panic!("{error}"),
    }
}

#[test]
fn the_2024_messages_are_spelled_as_the_clients_in_use_spell_them() {
    let protocols = Message::Protocols {
        homeserver: "https://matrix.example.org/".to_owned(),
        offers_device_grant: true,
    };
    assert_eq!(
        written(&protocols, Etag),
        json!({
            "type": "m.login.protocols",
            "protocols": ["device_authorization_grant"],
            "homeserver": "https://matrix.example.org/",
        })
    );
    assert_eq!(
        written(&request(), Etag),
        json!({
            "type": "m.login.protocol",
            "protocol": "device_authorization_grant",
            "device_id": "NEWDEVICE",
            "device_authorization_grant": {
                "verification_uri": "https://id.example.org/link",
                "verification_uri_complete": "https://id.example.org/link?code=7TS6AY",
            },
        })
    );
    let mut secrets_message = bundle();
    secrets_message["type"] = json!("m.login.secrets");
    assert_eq!(written(&secrets(), Etag), secrets_message);
}

#[test]
fn the_msc4388_messages_are_flat_and_name_secrets_like_secret_storage() {
    let protocols = Message::Protocols {
        homeserver: "https://matrix.example.org/".to_owned(),
        offers_device_grant: true,
    };
    assert_eq!(
        written(&protocols, Sequenced),
        json!({
            "type": "m.login.protocols",
            "protocols": ["device_authorization_grant"],
            "base_url": "https://matrix.example.org/",
        })
    );
    assert_eq!(
        written(&request(), Sequenced),
        json!({
            "type": "m.login.protocol",
            "protocol": "device_authorization_grant",
            "device_id": "NEWDEVICE",
            "verification_uri": "https://id.example.org/link",
            "verification_uri_complete": "https://id.example.org/link?code=7TS6AY",
        })
    );
    assert_eq!(
        written(&secrets(), Sequenced),
        json!({
            "type": "m.login.secrets",
            "secrets": {
                "m.cross_signing.master": "master",
                "m.cross_signing.self_signing": "self-signing",
                "m.cross_signing.user_signing": "user-signing",
                "m.megolm_backup.v1": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            },
            "backup": {
                "algorithm": "m.megolm_backup.v1.curve25519-aes-sha2",
                "version": "7",
            },
        })
    );
}

fn everything_said() -> Vec<Message> {
    vec![
        Message::Protocols {
            homeserver: "https://matrix.example.org/".to_owned(),
            offers_device_grant: true,
        },
        Message::Protocols {
            homeserver: "https://matrix.example.org/".to_owned(),
            offers_device_grant: false,
        },
        request(),
        Message::Protocol(DeviceGrantRequest {
            device_id: "NEWDEVICE".to_owned(),
            verification_uri: "https://id.example.org/link".to_owned(),
            verification_uri_complete: None,
        }),
        Message::UnknownProtocol,
        Message::ProtocolAccepted,
        Message::Success,
        Message::Declined,
        Message::Failure(FailureReason::DeviceNotFound),
        secrets(),
    ]
}

#[test]
fn what_one_device_writes_the_other_reads_back() {
    for wire in [Etag, Sequenced] {
        for message in everything_said() {
            let sent = written(&message, wire);
            let arrived = read(&sent, wire);
            assert_eq!(written(&arrived, wire), sent, "{wire:?}");
        }
    }
}

#[test]
fn secrets_without_a_backup_have_none_on_arrival() {
    let mut without_backup = bundle();
    without_backup["backup"] = Value::Null;
    let Ok(bundle) = serde_json::from_value(without_backup) else {
        panic!("not a bundle");
    };
    for wire in [Etag, Sequenced] {
        let sent = written(&Message::Secrets(Box::new(Clone::clone(&bundle))), wire);
        let Message::Secrets(arrived) = read(&sent, wire) else {
            panic!("not secrets");
        };
        assert!(arrived.backup.is_none(), "{wire:?}");
        assert_eq!(arrived.cross_signing.master_key, "master");
    }
}

#[test]
fn a_reason_from_a_later_version_is_still_a_failure() {
    let failure = json!({ "type": "m.login.failure", "reason": "homeserver_swapped" });
    for wire in [Etag, Sequenced] {
        assert!(matches!(
            read(&failure, wire),
            Message::Failure(FailureReason::Unknown)
        ));
    }
    let known = json!({ "type": "m.login.failure", "reason": "user_cancelled" });
    assert!(matches!(
        read(&known, Etag),
        Message::Failure(FailureReason::UserCancelled)
    ));
}

#[test]
fn a_protocol_this_device_does_not_know_is_told_apart_from_nonsense() {
    let unknown = json!({ "type": "m.login.protocol", "protocol": "telepathy" });
    assert!(matches!(read(&unknown, Etag), Message::UnknownProtocol));

    for nonsense in [
        json!({ "type": "m.login.surprise" }),
        json!({ "protocols": [] }),
        json!({ "type": "m.login.protocol", "protocol": "device_authorization_grant" }),
        json!({ "type": "m.login.secrets", "secrets": {} }),
    ] {
        assert!(
            Message::decode(&nonsense.to_string(), Sequenced).is_err(),
            "{nonsense}"
        );
    }
    assert!(Message::decode("not json", Etag).is_err());
}

#[test]
fn a_homeserver_named_the_2024_way_is_not_one_named_the_msc4388_way() {
    let named_2024 = json!({
        "type": "m.login.protocols",
        "protocols": ["device_authorization_grant"],
        "homeserver": "https://matrix.example.org/",
    });
    assert!(Message::decode(&named_2024.to_string(), Sequenced).is_err());
}
