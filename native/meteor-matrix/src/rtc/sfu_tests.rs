use super::*;
use crate::rtc::livekit::{legacy_livekit_identity, livekit_identity, livekit_room_name};
use crate::rtc::testing::{Fixture, unrecognized};
use meteor_net::testing::Route;
use ruma::{serde::Base64, serde::base64::UrlSafe, server_name};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const UNSTABLE_TRANSPORTS: &str = "GET /_matrix/client/unstable/org.matrix.msc4143/rtc/transports";
const STABLE_TRANSPORTS: &str = "GET /_matrix/client/v1/rtc/transports";
const UNSTABLE_GET_TOKEN: &str =
    "POST /_matrix/client/unstable/io.element.msc4195/rtc/livekit/get_token";
const STABLE_GET_TOKEN: &str = "POST /_matrix/client/v1/rtc/livekit/get_token";
const UNSTABLE_DELEGATE: &str =
    "POST /_matrix/client/unstable/io.element.msc4195/rtc/livekit/delegate_delayed_leave";
const STABLE_DELEGATE: &str = "POST /_matrix/client/v1/rtc/livekit/delegate_delayed_leave";
const HOMESERVER_WELL_KNOWN: &str = "GET /.well-known/matrix/client";
const SERVER_NAME_WELL_KNOWN: &str = "GET /name/.well-known/matrix/client";
const OPENID: &str = "/openid/request_token";
const SFU_GET: &str = "POST /jwt/sfu/get";
const SERVICE_GET_TOKEN: &str = "POST /jwt/get_token";
const SFU: &str = "wss://sfu.example.com";
/// [`SFU`] as it is connected to.
const SFU_CONNECTED: &str = "wss://sfu.example.com/";
const ROOM: &str = "!room:localhost";
const SLOT: &str = "m.call#ROOM";
const MEMBER: &str = "member-1";

fn jwt(identity: &str, room: &str) -> String {
    let encode = |value: Value| Base64::<UrlSafe>::new(value.to_string().into_bytes()).encode();
    format!(
        "{}.{}.c2lnbmF0dXJl",
        encode(json!({ "alg": "HS256", "typ": "JWT" })),
        encode(json!({ "sub": identity, "video": { "room": room, "roomJoin": true } }))
    )
}

fn hashed_jwt() -> String {
    jwt(
        &livekit_identity("@alice:localhost", MEMBER),
        &livekit_room_name(ROOM, SLOT),
    )
}

/// What a server without the endpoint answers, as Synapse does for the
/// stable paths it proxies to the JWT service.
fn bare_404() -> Route {
    Route::page("404 Not Found", "")
}

fn livekit_of(fixture: &Fixture) -> LiveKit {
    let server_url = Url::parse(&format!("{}/name", fixture.server.url)).ok();
    LiveKit::with_server_url(fixture.device.net.clone(), server_url)
}

fn homeserver_transport() -> LiveKitTransport {
    match LiveKitTransport::from_json(object(json!({ "type": "livekit", "url": SFU }))) {
        Some(transport) => transport,
        None => panic!("not a LiveKit transport"),
    }
}

fn service_transport(fixture: &Fixture) -> LiveKitTransport {
    let json =
        json!({ "type": "livekit", "livekit_service_url": format!("{}/jwt", fixture.server.url) });
    match LiveKitTransport::from_json(object(json)) {
        Some(transport) => transport,
        None => panic!("not a LiveKit transport"),
    }
}

fn object(value: Value) -> JsonObject {
    match value {
        Value::Object(object) => object,
        other => panic!("not an object: {other}"),
    }
}

fn request(transport: &LiveKitTransport, role: SfuRole) -> TokenRequest<'_> {
    TokenRequest {
        transport,
        room_id: <&RoomId>::try_from(ROOM).unwrap_or_else(|error| panic!("{error}")),
        slot_id: SLOT,
        member_id: MEMBER,
        server_name: None,
        role,
    }
}

fn openid() -> Route {
    Route::ok(json!({
        "access_token": "openid-secret",
        "token_type": "Bearer",
        "matrix_server_name": "localhost",
        "expires_in": 3600,
    }))
}

fn unstable_transports(list: Value) -> Route {
    Route::ok(json!({ "rtc_transports": list }))
}

fn stable_transports(list: Value) -> Route {
    Route::ok(json!({ "transports": list }))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn transports_come_from_the_unstable_path_first() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        line.starts_with(UNSTABLE_TRANSPORTS)
            .then(|| unstable_transports(json!([{ "type": "livekit", "url": SFU }])))
    });
    let livekit = livekit_of(&fixture);

    let found = livekit.discover().await?;
    assert_eq!(found, Some(homeserver_transport()));
    assert_eq!(fixture.lines(STABLE_TRANSPORTS).len(), 0);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn transports_come_from_the_stable_path_when_the_unstable_one_is_unknown() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        if line.starts_with(UNSTABLE_TRANSPORTS) {
            Some(unrecognized())
        } else if line.starts_with(STABLE_TRANSPORTS) {
            Some(stable_transports(
                json!([{ "type": "m.livekit", "url": SFU }]),
            ))
        } else {
            None
        }
    });
    let livekit = livekit_of(&fixture);

    for _ in 0..2 {
        let found = livekit.discover().await?;
        assert_eq!(
            found.map(|transport| transport.access),
            Some(LiveKitAccess::Homeserver {
                url: SFU.to_owned()
            })
        );
    }
    assert_eq!(
        fixture.lines(UNSTABLE_TRANSPORTS).len(),
        1,
        "the stable path is remembered"
    );
    assert_eq!(fixture.lines(STABLE_TRANSPORTS).len(), 2);
    assert_eq!(fixture.lines("/.well-known/").len(), 0);
    Ok(())
}

/// As on a Synapse without MatrixRTC, which lists no transports at the stable
/// path and has the JWT service in its `.well-known`.
#[tokio::test(crate = "crate::testing::scoped")]
async fn without_listed_transports_well_known_names_the_jwt_service() -> TestResult {
    let fixture = Fixture::new().await;
    let service = format!("{}/jwt", fixture.server.url);
    let well_known = json!({ "org.matrix.msc4143.rtc_foci": [{ "type": "livekit", "livekit_service_url": service }] });
    fixture.script(move |line, _| {
        if line.starts_with(UNSTABLE_TRANSPORTS) {
            Some(unrecognized())
        } else if line.starts_with(STABLE_TRANSPORTS) {
            Some(stable_transports(json!([])))
        } else if line.starts_with(SERVER_NAME_WELL_KNOWN) {
            Some(Route::ok(well_known.clone()))
        } else {
            None
        }
    });

    let found = livekit_of(&fixture).discover().await?;
    assert_eq!(
        found.map(|transport| transport.access),
        Some(LiveKitAccess::JwtService {
            service_url: format!("{}/jwt", fixture.server.url)
        })
    );
    assert_eq!(fixture.lines(HOMESERVER_WELL_KNOWN).len(), 0);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn well_known_of_the_homeserver_stands_in_for_the_one_of_the_server_name() -> TestResult {
    let fixture = Fixture::new().await;
    let service = format!("{}/jwt", fixture.server.url);
    let well_known =
        json!({ "m.rtc_foci": [{ "type": "livekit", "livekit_service_url": service }] });
    fixture.script(move |line, _| {
        if line.contains("/rtc/transports") {
            Some(bare_404())
        } else if line.starts_with(SERVER_NAME_WELL_KNOWN) {
            Some(Route::with_status(
                "404 Not Found",
                json!({ "errcode": "M_NOT_FOUND" }),
            ))
        } else if line.starts_with(HOMESERVER_WELL_KNOWN) {
            Some(Route::ok(well_known.clone()))
        } else {
            None
        }
    });

    let found = livekit_of(&fixture).discover().await?;
    assert!(matches!(
        found.map(|transport| transport.access),
        Some(LiveKitAccess::JwtService { .. })
    ));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_with_no_transport_anywhere_has_none() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        if line.contains("/rtc/transports") {
            Some(unrecognized())
        } else if line.contains("/.well-known/") {
            Some(Route::ok(
                json!({ "m.homeserver": { "base_url": "http://localhost" } }),
            ))
        } else {
            None
        }
    });

    assert_eq!(livekit_of(&fixture).discover().await?, None);
    Ok(())
}

/// Being offline is no answer that there is no transport.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failure_to_list_transports_is_no_absence_of_them() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        line.starts_with(UNSTABLE_TRANSPORTS).then(|| {
            Route::with_status(
                "500 Internal Server Error",
                json!({ "errcode": "M_UNKNOWN" }),
            )
        })
    });

    assert!(livekit_of(&fixture).discover().await.is_err());
    assert_eq!(fixture.lines(STABLE_TRANSPORTS).len(), 0);
    assert_eq!(fixture.lines("/.well-known/").len(), 0);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_homeserver_hands_out_the_token_for_its_sfu() -> TestResult {
    let fixture = Fixture::new().await;
    let token = hashed_jwt();
    fixture.script(move |line, _| {
        line.starts_with(UNSTABLE_GET_TOKEN)
            .then(|| Route::ok(json!({ "jwt": token.clone() })))
    });
    let transport = homeserver_transport();

    let token = livekit_of(&fixture)
        .token(request(&transport, SfuRole::Publisher))
        .await?;
    assert_eq!(token.url, SFU_CONNECTED);
    assert_eq!(token.jwt, hashed_jwt());
    assert_eq!(
        token.claims,
        LiveKitClaims {
            identity: livekit_identity("@alice:localhost", MEMBER),
            room: livekit_room_name(ROOM, SLOT),
        }
    );
    assert_eq!(
        fixture.server.requests.json_body(UNSTABLE_GET_TOKEN),
        Some(json!({ "url": SFU, "room_id": ROOM, "slot_id": SLOT, "member_id": MEMBER }))
    );
    assert_eq!(fixture.lines(STABLE_GET_TOKEN).len(), 0);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_stable_get_token_answers_where_the_unstable_one_is_unknown() -> TestResult {
    let fixture = Fixture::new().await;
    let token = hashed_jwt();
    fixture.script(move |line, _| {
        if line.starts_with(UNSTABLE_GET_TOKEN) {
            Some(bare_404())
        } else if line.starts_with(STABLE_GET_TOKEN) {
            Some(Route::ok(json!({ "jwt": token.clone() })))
        } else {
            None
        }
    });
    let livekit = livekit_of(&fixture);
    let transport = homeserver_transport();

    for _ in 0..2 {
        livekit
            .token(request(&transport, SfuRole::Subscriber))
            .await?;
    }
    assert_eq!(
        fixture.lines(UNSTABLE_GET_TOKEN).len(),
        1,
        "the stable path is remembered"
    );
    assert_eq!(fixture.lines(STABLE_GET_TOKEN).len(), 2);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_token_for_a_remote_sfu_names_its_server() -> TestResult {
    let fixture = Fixture::new().await;
    let token = hashed_jwt();
    fixture.script(move |line, _| {
        line.starts_with(UNSTABLE_GET_TOKEN)
            .then(|| Route::ok(json!({ "jwt": token.clone() })))
    });
    let transport = homeserver_transport();
    let mut remote = request(&transport, SfuRole::Subscriber);
    remote.server_name = Some(server_name!("bob.example.com"));

    livekit_of(&fixture).token(remote).await?;
    let body = fixture.server.requests.json_body(UNSTABLE_GET_TOKEN);
    assert_eq!(
        body.map(|body| body["server_name"].clone()),
        Some(json!("bob.example.com"))
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refusal_is_no_reason_to_try_the_stable_path() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        line.starts_with(UNSTABLE_GET_TOKEN).then(|| {
            Route::with_status(
                "403 Forbidden",
                json!({ "errcode": "M_FORBIDDEN", "error": "not joined" }),
            )
        })
    });
    let transport = homeserver_transport();

    let refused = livekit_of(&fixture)
        .token(request(&transport, SfuRole::Publisher))
        .await;
    assert!(matches!(
        refused,
        Err(LiveKitError::Net(error)) if error.api_kind() == Some(&ErrorKind::Forbidden)
    ));
    assert_eq!(fixture.lines(STABLE_GET_TOKEN).len(), 0);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_homeserver_without_get_token_has_no_tokens() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| line.contains("/get_token").then(unrecognized));
    let transport = homeserver_transport();

    let answer = livekit_of(&fixture)
        .token(request(&transport, SfuRole::Publisher))
        .await;
    assert!(matches!(answer, Err(LiveKitError::Unsupported)));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_token_that_is_no_jwt_is_told_apart() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        line.starts_with(UNSTABLE_GET_TOKEN)
            .then(|| Route::ok(json!({ "jwt": "opaque" })))
    });
    let transport = homeserver_transport();

    let answer = livekit_of(&fixture)
        .token(request(&transport, SfuRole::Publisher))
        .await;
    assert!(matches!(answer, Err(LiveKitError::UnreadableToken)));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_publisher_gets_its_token_from_the_jwt_service_for_an_openid_token() -> TestResult {
    let fixture = Fixture::new().await;
    let token = jwt(
        &legacy_livekit_identity("@alice:localhost", "ALICE"),
        &livekit_room_name(ROOM, SLOT),
    );
    fixture.script(move |line, _| {
        if line.contains(OPENID) {
            Some(openid())
        } else if line.starts_with(SFU_GET) {
            Some(Route::ok(json!({ "url": SFU, "jwt": token.clone() })))
        } else {
            None
        }
    });
    let transport = service_transport(&fixture);

    let token = livekit_of(&fixture)
        .token(request(&transport, SfuRole::Publisher))
        .await?;
    assert_eq!(token.url, SFU_CONNECTED);
    assert_eq!(token.claims.identity, "@alice:localhost:ALICE");
    assert_eq!(
        fixture.server.requests.json_body(SFU_GET),
        Some(json!({
            "room": ROOM,
            "openid_token": {
                "access_token": "openid-secret",
                "token_type": "Bearer",
                "matrix_server_name": "localhost",
                "expires_in": 3600,
            },
            "device_id": "ALICE",
        }))
    );
    Ok(())
}

/// The token for the SFU the JWT service names at `url`.
async fn token_for_sfu_named(url: &'static str) -> Result<LiveKitToken, LiveKitError> {
    let fixture = Fixture::new().await;
    let token = jwt(
        &legacy_livekit_identity("@alice:localhost", "ALICE"),
        &livekit_room_name(ROOM, SLOT),
    );
    fixture.script(move |line, _| {
        if line.contains(OPENID) {
            Some(openid())
        } else if line.starts_with(SFU_GET) {
            Some(Route::ok(json!({ "url": url, "jwt": token.clone() })))
        } else {
            None
        }
    });
    let transport = service_transport(&fixture);
    livekit_of(&fixture)
        .token(request(&transport, SfuRole::Publisher))
        .await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_sfu_the_jwt_service_names_without_tls_is_no_way_in() -> TestResult {
    for insecure in [
        "ws://sfu.example.com",
        r"ws://127.0.0.1\@sfu.example.com",
        "ws://127.0.0.1\t@sfu.example.com",
    ] {
        let answer = token_for_sfu_named(insecure).await;
        assert!(
            matches!(answer, Err(LiveKitError::InsecureSfu)),
            "{insecure:?}: {answer:?}"
        );
    }
    Ok(())
}

/// What connects is handed the URL that was checked, not the text the
/// service sent, which another parser could read another host out of.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_sfu_is_connected_to_as_it_was_checked() -> TestResult {
    let token = token_for_sfu_named("WSS://SFU.Example.com:443/livekit").await?;
    assert_eq!(token.url, "wss://sfu.example.com/livekit");
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_subscriber_gets_its_token_from_the_jwt_service_by_member() -> TestResult {
    let fixture = Fixture::new().await;
    let token = hashed_jwt();
    fixture.script(move |line, _| {
        if line.contains(OPENID) {
            Some(openid())
        } else if line.starts_with(SERVICE_GET_TOKEN) {
            Some(Route::ok(json!({ "url": SFU, "jwt": token.clone() })))
        } else {
            None
        }
    });
    let transport = service_transport(&fixture);

    livekit_of(&fixture)
        .token(request(&transport, SfuRole::Subscriber))
        .await?;
    let body = fixture.server.requests.json_body(SERVICE_GET_TOKEN);
    assert_eq!(
        body.as_ref()
            .map(|body| (&body["room_id"], &body["slot_id"], &body["member"])),
        Some((
            &json!(ROOM),
            &json!(SLOT),
            &json!({ "id": MEMBER, "claimed_user_id": "@alice:localhost", "claimed_device_id": "ALICE" })
        ))
    );
    assert_eq!(fixture.lines(SFU_GET).len(), 0);
    Ok(())
}

fn leave<'a>(transport: &'a LiveKitTransport) -> DelayedLeave<'a> {
    DelayedLeave {
        transport,
        room_id: <&RoomId>::try_from(ROOM).unwrap_or_else(|error| panic!("{error}")),
        slot_id: SLOT,
        member_id: MEMBER,
        delay_id: "syd_leave",
        delay: Duration::from_secs(3600),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_homeserver_takes_the_delayed_leave() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        if line.starts_with(UNSTABLE_DELEGATE) {
            Some(bare_404())
        } else if line.starts_with(STABLE_DELEGATE) {
            Some(Route::ok(json!({})))
        } else {
            None
        }
    });
    let transport = homeserver_transport();
    let livekit = livekit_of(&fixture);

    for _ in 0..2 {
        livekit.delegate_delayed_leave(leave(&transport)).await?;
    }
    assert_eq!(
        fixture.server.requests.json_body(STABLE_DELEGATE),
        Some(json!({
            "url": SFU, "room_id": ROOM, "slot_id": SLOT, "member_id": MEMBER, "delay_id": "syd_leave",
        }))
    );
    assert_eq!(
        fixture.lines(UNSTABLE_DELEGATE).len(),
        1,
        "the stable path is remembered"
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_homeserver_without_delegation_leaves_the_restarts_to_the_client() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| line.contains("/delegate_delayed_leave").then(unrecognized));
    let transport = homeserver_transport();

    let answer = livekit_of(&fixture)
        .delegate_delayed_leave(leave(&transport))
        .await;
    assert!(matches!(answer, Err(LiveKitError::Unsupported)));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_jwt_service_takes_the_delayed_leave_with_a_token_request() -> TestResult {
    let fixture = Fixture::new().await;
    let token = jwt("@alice:localhost:ALICE", &livekit_room_name(ROOM, SLOT));
    fixture.script(move |line, _| {
        if line.contains(OPENID) {
            Some(openid())
        } else if line.starts_with(SFU_GET) {
            Some(Route::ok(json!({ "url": SFU, "jwt": token.clone() })))
        } else {
            None
        }
    });
    let transport = service_transport(&fixture);

    livekit_of(&fixture)
        .delegate_delayed_leave(leave(&transport))
        .await?;
    let body = fixture
        .server
        .requests
        .json_body(SFU_GET)
        .unwrap_or_default();
    assert_eq!(body["delay_id"], json!("syd_leave"));
    assert_eq!(body["delay_timeout"], json!(3_600_000));
    assert_eq!(body["delay_cs_api_url"], json!(fixture.server.url));
    assert_eq!(body["device_id"], json!("ALICE"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_jwt_service_from_before_delegation_calls_it_bad_json() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        if line.contains(OPENID) {
            Some(openid())
        } else if line.starts_with(SFU_GET) {
            Some(Route::with_status(
                "400 Bad Request",
                json!({ "errcode": "M_BAD_JSON", "error": "unknown field" }),
            ))
        } else {
            None
        }
    });
    let transport = service_transport(&fixture);

    let answer = livekit_of(&fixture)
        .delegate_delayed_leave(leave(&transport))
        .await;
    assert!(matches!(answer, Err(LiveKitError::Unsupported)));
    Ok(())
}

/// A JWT service gets the user's OpenID token, which nobody on the way may
/// read, so a plain HTTP one elsewhere than this machine gets none.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_jwt_service_over_plain_http_gets_no_openid_token() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| line.contains(OPENID).then(openid));
    let json = json!({ "type": "livekit", "livekit_service_url": "http://jwt.invalid" });
    let Some(transport) = LiveKitTransport::from_json(object(json)) else {
        panic!("not a LiveKit transport");
    };
    let livekit = livekit_of(&fixture);

    let token = livekit.token(request(&transport, SfuRole::Publisher)).await;
    assert!(
        matches!(token, Err(LiveKitError::InsecureService)),
        "{token:?}"
    );
    let delegated = livekit.delegate_delayed_leave(leave(&transport)).await;
    assert!(
        matches!(delegated, Err(LiveKitError::InsecureService)),
        "{delegated:?}"
    );
    assert!(fixture.lines(OPENID).is_empty());
    Ok(())
}

/// `.well-known` names the JWT service, so it is not taken from wherever a
/// redirect points: the same server under another name is another host.
#[tokio::test(crate = "crate::testing::scoped")]
async fn well_known_is_not_taken_from_another_host() -> TestResult {
    let fixture = Fixture::new().await;
    let elsewhere = fixture.server.url.replacen("127.0.0.1", "localhost", 1);
    let foci = json!({ "m.rtc_foci": [{ "type": "livekit", "livekit_service_url": format!("{elsewhere}/jwt") }] });
    fixture.script(move |line, _| {
        if line.contains("/rtc/transports") {
            Some(unrecognized())
        } else if line.starts_with(SERVER_NAME_WELL_KNOWN) {
            Some(Route::redirect_to(&format!(
                "{elsewhere}/moved/.well-known/matrix/client"
            )))
        } else if line.starts_with("GET /moved/") {
            Some(Route::ok(foci.clone()))
        } else if line.starts_with(HOMESERVER_WELL_KNOWN) {
            Some(Route::with_status(
                "404 Not Found",
                json!({ "errcode": "M_NOT_FOUND" }),
            ))
        } else {
            None
        }
    });

    assert_eq!(livekit_of(&fixture).discover().await?, None);
    assert!(fixture.lines("/moved/").is_empty());
    Ok(())
}

/// The `.well-known` of the server name often only names the homeserver,
/// whose own file has the transports.
#[tokio::test(crate = "crate::testing::scoped")]
async fn well_known_of_the_server_name_without_transports_leads_on_to_the_homeserver() -> TestResult
{
    let fixture = Fixture::new().await;
    let service = format!("{}/jwt", fixture.server.url);
    let homeserver = json!({ "m.homeserver": { "base_url": fixture.server.url } });
    let foci = json!({ "org.matrix.msc4143.rtc_foci": [{ "type": "livekit", "livekit_service_url": service }] });
    fixture.script(move |line, _| {
        if line.contains("/rtc/transports") {
            Some(unrecognized())
        } else if line.starts_with(SERVER_NAME_WELL_KNOWN) {
            Some(Route::ok(homeserver.clone()))
        } else if line.starts_with(HOMESERVER_WELL_KNOWN) {
            Some(Route::ok(foci.clone()))
        } else {
            None
        }
    });

    let found = livekit_of(&fixture).discover().await?;
    assert_eq!(
        found.map(|transport| transport.access),
        Some(LiveKitAccess::JwtService {
            service_url: format!("{}/jwt", fixture.server.url)
        })
    );
    Ok(())
}

/// A server that drops the path it answered at, as when it is rolled back,
/// is asked at the others again rather than taken to have none.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_remembered_path_the_server_no_longer_knows_is_found_again() -> TestResult {
    let fixture = Fixture::new().await;
    let stable_only = |line: &str, _: &Value| {
        if line.starts_with(UNSTABLE_TRANSPORTS) {
            Some(unrecognized())
        } else if line.starts_with(STABLE_TRANSPORTS) {
            Some(stable_transports(
                json!([{ "type": "livekit", "url": SFU }]),
            ))
        } else {
            None
        }
    };
    fixture.script(stable_only);
    let livekit = livekit_of(&fixture);
    assert_eq!(livekit.discover().await?, Some(homeserver_transport()));

    fixture.script(|line, _| {
        if line.starts_with(UNSTABLE_TRANSPORTS) {
            Some(unstable_transports(
                json!([{ "type": "livekit", "url": SFU }]),
            ))
        } else if line.starts_with(STABLE_TRANSPORTS) {
            Some(bare_404())
        } else {
            None
        }
    });
    for _ in 0..2 {
        assert_eq!(livekit.discover().await?, Some(homeserver_transport()));
    }
    assert_eq!(fixture.lines(STABLE_TRANSPORTS).len(), 2);
    assert_eq!(
        fixture.lines(UNSTABLE_TRANSPORTS).len(),
        3,
        "the unstable path is remembered again"
    );
    assert!(fixture.lines("/.well-known/").is_empty());
    Ok(())
}

/// Neither `.well-known` file is there: the server offers no transport.
#[tokio::test(crate = "crate::testing::scoped")]
async fn well_known_files_that_are_not_there_name_no_transport() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        if line.contains("/rtc/transports") || line.contains("/.well-known/") {
            Some(bare_404())
        } else {
            None
        }
    });

    assert_eq!(livekit_of(&fixture).discover().await?, None);
    assert_eq!(fixture.lines(SERVER_NAME_WELL_KNOWN).len(), 1);
    assert_eq!(fixture.lines(HOMESERVER_WELL_KNOWN).len(), 1);
    Ok(())
}

/// The server name's `.well-known` may name the transport even where the
/// homeserver's has none, so failing to read it leaves it unknown.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_well_known_of_the_server_name_that_failed_is_no_absence_of_a_transport() -> TestResult {
    for failure in [
        Route::page("502 Bad Gateway", "<html>bad gateway</html>"),
        Route::with_status(
            "500 Internal Server Error",
            json!({ "errcode": "M_UNKNOWN" }),
        ),
        Route::page("200 OK", "<html>not json</html>"),
    ] {
        let fixture = Fixture::new().await;
        fixture.script(move |line, _| {
            if line.contains("/rtc/transports") || line.starts_with(HOMESERVER_WELL_KNOWN) {
                Some(bare_404())
            } else if line.starts_with(SERVER_NAME_WELL_KNOWN) {
                Some(failure.clone())
            } else {
                None
            }
        });

        let found = livekit_of(&fixture).discover().await;
        assert!(found.is_err(), "{found:?}");
    }
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_well_known_of_the_server_name_out_of_reach_is_no_absence_of_a_transport() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        if line.contains("/rtc/transports") || line.starts_with(HOMESERVER_WELL_KNOWN) {
            Some(bare_404())
        } else {
            None
        }
    });
    // Bound without listening, so that connecting is refused and no server another test starts takes the
    // port until this test ends.
    let closed = tokio::net::TcpSocket::new_v4()?;
    closed.bind("127.0.0.1:0".parse()?)?;
    let server_url = Url::parse(&format!("http://{}/name", closed.local_addr()?))?;
    let livekit = LiveKit::with_server_url(fixture.device.net.clone(), Some(server_url));

    let found = livekit.discover().await;
    assert!(matches!(found, Err(NetError::Transport(_))), "{found:?}");
    drop(closed);
    Ok(())
}

/// The homeserver's `.well-known` failing is no answer either.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_well_known_of_the_homeserver_that_failed_is_no_absence_of_a_transport() -> TestResult {
    let fixture = Fixture::new().await;
    fixture.script(|line, _| {
        if line.contains("/rtc/transports") || line.starts_with(SERVER_NAME_WELL_KNOWN) {
            Some(bare_404())
        } else if line.starts_with(HOMESERVER_WELL_KNOWN) {
            Some(Route::page("503 Service Unavailable", ""))
        } else {
            None
        }
    });

    assert!(livekit_of(&fixture).discover().await.is_err());
    Ok(())
}
