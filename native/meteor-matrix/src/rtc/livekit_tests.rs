use super::*;
use ruma::serde::base64::UrlSafe;

/// The test vectors of MSC4195's appendix.
#[test]
fn derivations_match_the_test_vectors_of_the_msc() {
    assert_eq!(
        livekit_room_name("!roomid:example.com", "slot1234"),
        "O8437W3+jmzMVjoIP3tNwbm+XxHQk2iKpOA7aqw3qSc"
    );
    assert_eq!(
        livekit_identity("@alice:example.com", "memberABC"),
        "M3VnsLXrkbxIDINXO64u8PZzFyD9ZYFiQULR2dshWYs"
    );
}

#[test]
fn the_order_of_the_parts_matters() {
    assert_ne!(
        livekit_room_name("slot1234", "!roomid:example.com"),
        livekit_room_name("!roomid:example.com", "slot1234")
    );
}

/// Canonical JSON escapes quotes, so no member ID makes the hash of another
/// pair of parts.
#[test]
fn parts_cannot_run_into_each_other() {
    assert_ne!(
        livekit_identity("@a:x", r#"b","c"#),
        livekit_identity(r#"@a:x","b"#, "c")
    );
}

#[test]
fn the_legacy_identity_is_user_and_device() {
    assert_eq!(
        legacy_livekit_identity("@alice:example.com", "ALICEDEVICE"),
        "@alice:example.com:ALICEDEVICE"
    );
}

fn jwt(payload: &serde_json::Value) -> String {
    let encode =
        |value: &serde_json::Value| Base64::<UrlSafe>::new(value.to_string().into_bytes()).encode();
    format!(
        "{}.{}.c2lnbmF0dXJl",
        encode(&serde_json::json!({ "alg": "HS256", "typ": "JWT" })),
        encode(payload)
    )
}

#[test]
fn claims_are_read_from_the_payload() {
    let token = jwt(&serde_json::json!({
        "exp": 1726764439,
        "iss": "API2bYPYMoVqjcE",
        "nbf": 1726760839,
        "sub": "M3VnsLXrkbxIDINXO64u8PZzFyD9ZYFiQULR2dshWYs",
        "video": {
            "room": "O8437W3+jmzMVjoIP3tNwbm+XxHQk2iKpOA7aqw3qSc",
            "roomCreate": false,
            "roomJoin": true,
            "canPublish": true,
            "canSubscribe": true,
        },
    }));
    assert_eq!(
        LiveKitClaims::of(&token),
        Some(LiveKitClaims {
            identity: livekit_identity("@alice:example.com", "memberABC"),
            room: livekit_room_name("!roomid:example.com", "slot1234"),
        })
    );
}

#[test]
fn what_is_no_livekit_jwt_has_no_claims() {
    assert_eq!(LiveKitClaims::of("not a jwt"), None);
    assert_eq!(
        LiveKitClaims::of(&format!(
            "{}.extra",
            jwt(&serde_json::json!({ "sub": "x", "video": { "room": "r" } }))
        )),
        None
    );
    assert_eq!(
        LiveKitClaims::of(&jwt(&serde_json::json!({ "sub": "x" }))),
        None
    );
}

/// A token lk-jwt-service 0.9.0 gave through Synapse's `get_token` in the
/// environment of `tool/rtc`, for the member `a1b2c3` of
/// `@p53414946:localhost:28760` in the slot `m.call#ROOM`.
const ISSUED: &str = "eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.eyJleHAiOjE3OTQxMjM3NTQsImlzcyI6Im1ldGVvciIsIm5iZiI6MTc5NDEyMDE1NCwic3ViIjoiTnVxYUp4ZWY5bUIrRjlOY3lBa2N0N0xTS3UwSDZRcDRhQkNacFZnZW9yRSIsIm5hbWUiOiIiLCJ2aWRlbyI6eyJyb29tQ3JlYXRlIjpmYWxzZSwicm9vbUxpc3QiOmZhbHNlLCJyb29tUmVjb3JkIjpmYWxzZSwicm9vbUFkbWluIjpmYWxzZSwicm9vbUpvaW4iOnRydWUsInJvb20iOiJOdXg5N3I4WW5XaC9ldWMxZmlZQVg4a2xPWDhUeFRJdzc1dTdUUmw3VkRrIiwiZGVzdGluYXRpb25Sb29tIjoiIiwiY2FuUHVibGlzaCI6dHJ1ZSwiY2FuU3Vic2NyaWJlIjp0cnVlLCJjYW5QdWJsaXNoRGF0YSI6dHJ1ZSwiY2FuUHVibGlzaFNvdXJjZXMiOltdLCJjYW5VcGRhdGVPd25NZXRhZGF0YSI6dHJ1ZSwiaW5ncmVzc0FkbWluIjpmYWxzZSwiaGlkZGVuIjpmYWxzZSwicmVjb3JkZXIiOmZhbHNlfSwic2lwIjp7ImFkbWluIjpmYWxzZSwiY2FsbCI6ZmFsc2V9LCJzaGEyNTYiOiIiLCJtZXRhZGF0YSI6IiIsImF0dHJpYnV0ZXMiOnt9LCJyb29tQ29uZmlnIjpudWxsfQ.-MS0wRioWeTgF5isH8rMvsJr8xdOLBLGU5CNwKDvx1Q";

#[test]
fn an_issued_token_is_for_the_derived_identity_and_room() {
    assert_eq!(
        LiveKitClaims::of(ISSUED),
        Some(LiveKitClaims {
            identity: livekit_identity("@p53414946:localhost:28760", "a1b2c3"),
            room: livekit_room_name(
                "!KkB9eTv_Lm1f_X5jQNO81FOQ5tO-qY1zTU_Df2-rihk",
                "m.call#ROOM"
            ),
        })
    );
}
