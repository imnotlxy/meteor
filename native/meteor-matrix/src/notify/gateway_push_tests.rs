use super::parse_gateway_push;
use meteor_dto::GatewayPushData;
use serde_json::json;

fn parsed(body: serde_json::Value) -> Option<GatewayPushData> {
    parse_gateway_push(body.to_string().as_bytes())
}

#[test]
fn reads_the_event_the_unread_count_and_the_account_of_the_pusher() {
    let push = parsed(json!({
        "notification": {
            "event_id": "$event",
            "room_id": "!room:localhost",
            "counts": {"unread": 4},
            "prio": "high",
            "devices": [{
                "app_id": "cc.lxy.meteor",
                "pushkey": "https://up.example/up/abc",
                "data": {"format": "event_id_only", "default_payload": {"meteor_account": "abc"}},
            }],
        },
    }));

    assert_eq!(
        push,
        Some(GatewayPushData {
            room_id: "!room:localhost".to_owned(),
            event_id: "$event".to_owned(),
            account_id: Some("abc".to_owned()),
            unread_count: Some(4),
        })
    );
}

#[test]
fn takes_a_push_without_the_account_of_its_pusher() {
    let push = parsed(json!({
        "notification": {
            "event_id": "$event",
            "room_id": "!room:localhost",
            "devices": [{"app_id": "cc.lxy.meteor", "pushkey": "key"}],
        },
    }));

    assert_eq!(
        push.as_ref().map(|push| push.event_id.as_str()),
        Some("$event")
    );
    assert_eq!(push.and_then(|push| push.account_id), None);
}

#[test]
fn ignores_a_push_that_only_updates_the_badge() {
    let push = parsed(json!({
        "notification": {
            "counts": {"unread": 0},
            "devices": [{"app_id": "cc.lxy.meteor", "pushkey": "key"}],
        },
    }));

    assert_eq!(push, None);
}

#[test]
fn ignores_what_is_no_notify_body() {
    for body in [
        b"".as_slice(),
        b"not json",
        b"\xff\xfe",
        br#""text""#,
        br#"{"room_id": "!room:localhost", "event_id": "$event"}"#,
        br#"{"notification": "text"}"#,
        br#"{"notification": {"room_id": "", "event_id": "$event"}}"#,
        br#"{"notification": {"room_id": 1, "event_id": "$event"}}"#,
    ] {
        assert_eq!(
            parse_gateway_push(body),
            None,
            "{}",
            String::from_utf8_lossy(body)
        );
    }
}
