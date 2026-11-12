//! An authorization server that hands out device codes (RFC 8628), and the
//! few homeserver endpoints a login made with one needs. A test decides when
//! and how the code is answered, in place of the person at the other device.

use super::server::{Asked, HeldAnswers, Route};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex, MutexGuard};

pub const USER_CODE: &str = "7TS6AY";
const DEVICE_CODE: &str = "device-code";
const ACCESS_TOKEN: &str = "device-grant-access";

#[derive(Clone)]
pub struct FakeDeviceGrant {
    state: Arc<Mutex<State>>,
    pending: HeldAnswers,
}

struct State {
    user_id: String,
    decision: Decision,
    offers_device_codes: bool,
    completes_uri: bool,
    registrations: Vec<Value>,
    /// The access token of a user's device, where the homeserver the test
    /// mounts this into tells its devices apart by theirs.
    token_of: Option<fn(&str, &str) -> String>,
    /// The device the code was asked for, from the scope.
    device_id: Option<String>,
    revoked: bool,
    expires_in: u64,
    asked_for_tokens: usize,
}

#[derive(Clone, Copy, PartialEq)]
enum Decision {
    Pending,
    Approved,
    Denied,
    Expired,
}

impl FakeDeviceGrant {
    /// A server whose codes sign in `user_id`.
    pub fn of(user_id: &str) -> Self {
        Self {
            state: Arc::new(Mutex::new(State {
                user_id: user_id.to_owned(),
                decision: Decision::Pending,
                offers_device_codes: true,
                completes_uri: false,
                registrations: Vec::new(),
                token_of: None,
                device_id: None,
                revoked: false,
                expires_in: 1200,
                asked_for_tokens: 0,
            })),
            pending: HeldAnswers::default(),
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Like an authorization server without this grant.
    pub fn without_device_codes(self) -> Self {
        self.state().offers_device_codes = false;
        self
    }

    /// Hands out the access token `token_of` makes of the user and the
    /// device, for a homeserver that knows its devices by such tokens.
    pub fn issuing(self, token_of: fn(&str, &str) -> String) -> Self {
        self.state().token_of = Some(token_of);
        self
    }

    /// Hands out codes that last `seconds`, and says nothing when one is
    /// older, like a server that can't be reached any more.
    pub fn with_codes_lasting(self, seconds: u64) -> Self {
        self.state().expires_in = seconds;
        self
    }

    /// How often a device asked whether its code was answered.
    pub fn asked_for_tokens(&self) -> usize {
        self.state().asked_for_tokens
    }

    /// Also names the page that has the code filled in.
    pub fn completing_uri(self) -> Self {
        self.state().completes_uri = true;
        self
    }

    fn decide(&self, decision: Decision) {
        self.state().decision = decision;
        self.pending.release();
    }

    pub fn approve(&self) {
        self.decide(Decision::Approved);
    }

    pub fn deny(&self) {
        self.decide(Decision::Denied);
    }

    pub fn expire(&self) {
        self.decide(Decision::Expired);
    }

    /// Returns once the device asks whether its code was answered.
    pub async fn until_asked(&self) {
        self.pending.until_arrived().await;
    }

    /// The device a code was asked for.
    pub fn device_id(&self) -> Option<String> {
        self.state().device_id.clone()
    }

    /// What clients registered as.
    pub fn registrations(&self) -> Vec<Value> {
        self.state().registrations.clone()
    }

    /// Whether the session the code led to was ended.
    pub fn revoked(&self) -> bool {
        self.state().revoked
    }

    /// The answer to `asked` if it is for one of this server's endpoints.
    pub fn answer(&self, asked: &Asked) -> Option<Route> {
        let (method, path) = asked.target();
        let base = format!("http://{}", asked.header("host").unwrap_or_default());
        let mut state = self.state();
        if path.ends_with("/auth_metadata") {
            return Some(Route::ok(state.metadata(&base)));
        }
        if let Some(device_id) = path.strip_prefix("/_matrix/client/v3/devices/") {
            let exists = state.decision == Decision::Approved
                && state.device_id.as_deref() == Some(device_id);
            return Some(match (method, exists) {
                (_, false) => Route::with_status(
                    "404 Not Found",
                    json!({ "errcode": "M_NOT_FOUND", "error": "no such device" }),
                ),
                ("GET", true) => Route::ok(json!({ "device_id": device_id })),
                (_, true) => Route::ok(json!({})),
            });
        }
        let route = match path {
            "/oauth2/registration" => {
                let registration = serde_json::from_slice(&asked.body).unwrap_or_default();
                state.registrations.push(registration);
                Route::ok(json!({ "client_id": "device-grant-client" }))
            }
            "/oauth2/device" => {
                state.device_id = form_value(&asked.body, "scope").and_then(|scope| {
                    scope.split(' ').find_map(|scope| {
                        scope
                            .rsplit_once(":device:")
                            .map(|(_, device_id)| device_id.to_owned())
                    })
                });
                let mut answer = json!({
                    "device_code": DEVICE_CODE,
                    "user_code": USER_CODE,
                    "verification_uri": format!("{base}/link"),
                    "expires_in": state.expires_in,
                    "interval": 0,
                });
                if state.completes_uri {
                    answer["verification_uri_complete"] =
                        json!(format!("{base}/link?code={USER_CODE}"));
                }
                Route::ok(answer)
            }
            "/oauth2/token" => {
                if form_value(&asked.body, "device_code").as_deref() != Some(DEVICE_CODE) {
                    return Some(refusal("invalid_grant"));
                }
                state.asked_for_tokens += 1;
                match state.decision {
                    Decision::Pending => refusal("authorization_pending").held_by(&self.pending),
                    Decision::Denied => refusal("access_denied"),
                    Decision::Expired => refusal("expired_token"),
                    Decision::Approved => Route::ok(json!({
                        "access_token": state.access_token(),
                        "refresh_token": "device-grant-refresh",
                        "token_type": "Bearer",
                        "expires_in": 300,
                    })),
                }
            }
            "/oauth2/revoke" => {
                state.revoked = true;
                Route::ok(json!({}))
            }
            "/_matrix/client/v3/account/whoami" => {
                if asked.access_token.as_deref() != Some(state.access_token().as_str()) {
                    return Some(Route::with_status(
                        "401 Unauthorized",
                        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "no such token" }),
                    ));
                }
                Route::ok(json!({ "user_id": state.user_id, "device_id": state.device_id }))
            }
            _ => return None,
        };
        Some(route)
    }
}

impl State {
    fn access_token(&self) -> String {
        match (self.token_of, &self.device_id) {
            (Some(token_of), Some(device_id)) => token_of(&self.user_id, device_id),
            _ => ACCESS_TOKEN.to_owned(),
        }
    }

    fn metadata(&self, base: &str) -> Value {
        let mut metadata = json!({
            "issuer": format!("{base}/"),
            "authorization_endpoint": format!("{base}/authorize"),
            "token_endpoint": format!("{base}/oauth2/token"),
            "revocation_endpoint": format!("{base}/oauth2/revoke"),
            "registration_endpoint": format!("{base}/oauth2/registration"),
            "response_types_supported": ["code"],
            "response_modes_supported": ["query", "fragment"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "code_challenge_methods_supported": ["S256"],
        });
        if self.offers_device_codes {
            metadata["device_authorization_endpoint"] = json!(format!("{base}/oauth2/device"));
            metadata["grant_types_supported"] = json!([
                "authorization_code",
                "refresh_token",
                "urn:ietf:params:oauth:grant-type:device_code",
            ]);
        }
        metadata
    }
}

fn refusal(error: &str) -> Route {
    Route::with_status("400 Bad Request", json!({ "error": error }))
}

fn form_value(body: &[u8], wanted: &str) -> Option<String> {
    url::form_urlencoded::parse(body)
        .find_map(|(name, value)| (name == wanted).then(|| value.into_owned()))
}
