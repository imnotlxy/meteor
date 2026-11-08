use super::*;
use serde_json::json;

fn object(value: Value) -> JsonObject {
    match value {
        Value::Object(object) => object,
        other => panic!("not an object: {other}"),
    }
}

#[test]
fn a_transport_with_an_sfu_url_gets_its_tokens_from_the_homeserver() {
    let json = object(json!({ "type": "m.livekit", "url": "wss://sfu.example.com" }));
    let transport = LiveKitTransport::from_json(json.clone());
    assert_eq!(
        transport,
        Some(LiveKitTransport {
            access: LiveKitAccess::Homeserver {
                url: "wss://sfu.example.com".to_owned()
            },
            server_name: None,
            json,
        })
    );
}

#[test]
fn a_transport_with_a_service_url_gets_its_tokens_from_the_service() {
    for json in [
        json!({ "type": "livekit", "livekit_service_url": "https://jwt.example.com" }),
        json!({ "type": "livekit", "url": "wss://sfu.example.com", "livekit_service_url": "https://jwt.example.com" }),
    ] {
        let transport = LiveKitTransport::from_json(object(json));
        assert_eq!(
            transport.map(|transport| transport.access),
            Some(LiveKitAccess::JwtService {
                service_url: "https://jwt.example.com".to_owned()
            })
        );
    }
}

#[test]
fn a_remote_sfu_keeps_its_server_name() {
    let transport = LiveKitTransport::from_json(object(json!({
        "type": "m.livekit", "url": "wss://livekit.bob.com", "server_name": "bob.com",
    })));
    assert_eq!(
        transport
            .and_then(|transport| transport.server_name)
            .as_deref()
            .map(|name| name.as_str()),
        Some("bob.com")
    );
}

#[test]
fn other_transports_and_ones_without_a_way_in_are_not_livekit() {
    for json in [
        json!({ "type": "org.example.p2p", "url": "wss://sfu.example.com" }),
        json!({ "type": "livekit" }),
        json!({ "url": "wss://sfu.example.com" }),
    ] {
        assert_eq!(LiveKitTransport::from_json(object(json)), None);
    }
}

/// Synapse lists the same SFU under both types.
#[test]
fn the_type_of_the_reference_implementations_is_preferred() {
    let chosen = preferred(vec![
        json!("not even an object"),
        json!({ "type": "org.example.p2p" }),
        json!({ "type": "m.livekit", "url": "wss://stable.example.com" }),
        json!({ "type": "livekit", "url": "wss://reference.example.com" }),
    ]);
    assert_eq!(
        chosen.map(|transport| transport.access),
        Some(LiveKitAccess::Homeserver {
            url: "wss://reference.example.com".to_owned()
        })
    );
    let only_stable = preferred(vec![
        json!({ "type": "m.livekit", "url": "wss://stable.example.com" }),
    ]);
    assert_eq!(
        only_stable.map(|transport| transport.access),
        Some(LiveKitAccess::Homeserver {
            url: "wss://stable.example.com".to_owned()
        })
    );
}

#[test]
fn well_known_names_the_jwt_service_under_either_field() {
    for field in WELL_KNOWN_FIELDS {
        let well_known = object(json!({
            "m.homeserver": { "base_url": "https://matrix.example.com" },
            field: [{ "type": "livekit", "livekit_service_url": "https://jwt.example.com" }],
        }));
        assert_eq!(
            in_well_known(well_known).map(|transport| transport.access),
            Some(LiveKitAccess::JwtService {
                service_url: "https://jwt.example.com".to_owned()
            })
        );
    }
    assert_eq!(in_well_known(object(json!({ "m.homeserver": {} }))), None);
}
