use crate::{Dart, error::ErrorCode, verification::VerificationQrCodeData};
use serde::{Deserialize, Serialize};

/// Coarse state of the sliding sync service, shown in the room list header.
///
/// Steady-state sync is a long poll that is always in flight, so `Updating`
/// cannot mean "a request is pending". It means the room list has not caught
/// up since (re)starting or since the last failure, i.e. it may still be
/// stale. `Connecting` means the server is unreachable or sync is restarting.
#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(unknown = "Updating")]
pub enum SyncState {
    Connecting,
    Updating,
    Idle,
}

/// Sync state reported to Dart. While `Connecting`, `error_code` is why sync
/// fails (if known), `error_details` the full error chain, and
/// `retry_at_millis` the Unix time of the next attempt when one is scheduled;
/// it is absent while the server is polled continuously in offline mode.
/// `persistent` marks errors that automatic retries cannot fix (e.g. a server
/// without sliding sync), so the UI keeps them visible instead of treating
/// them as a passing connection problem.
#[derive(Serialize, Clone, PartialEq, Eq, Debug, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(constants(initial = "SyncStatus(state: SyncState.updating)"), equality)]
pub struct SyncStatusData {
    #[dart(lenient)]
    pub state: SyncState,
    /// Why sync fails, for the app to put into words.
    pub error_code: Option<ErrorCode>,
    /// The raw English error, for those who asked for more error messages.
    pub error_details: Option<String>,
    #[dart(name = "retryAt", reads_as = "DateTime")]
    pub retry_at_millis: Option<u64>,
    #[dart(default = "false", loose)]
    pub persistent: bool,
}

impl SyncStatusData {
    pub const fn without_error(state: SyncState) -> Self {
        Self {
            state,
            error_code: None,
            error_details: None,
            retry_at_millis: None,
            persistent: false,
        }
    }
}

/// Login flows supported by a homeserver, resolved from a server name or URL.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "LoginTypes")]
pub struct ProbeLoginTypesResponse {
    pub homeserver_url: String,
    pub supports_password: bool,
    pub supports_sso: bool,
    /// Whether SSO goes through OAuth 2.0 rather than `m.login.sso`.
    pub supports_oauth: bool,
    /// When true, OAuth 2.0 aware clients must only offer the SSO flow and
    /// suppress the password form even if the server also supports it.
    pub sso_oauth_aware_preferred: bool,
    pub sso_identity_providers: Vec<SsoIdentityProvider>,
    /// Whether a device can sign in here by scanning the QR code of one
    /// that already is (MSC4108), which takes a server that keeps the
    /// sessions the two devices meet in, ...
    #[dart(default = "false")]
    pub supports_qr_login: bool,
    /// ... and whether it can show a code itself, which takes one that lets
    /// a device that is not signed in open such a session.
    #[dart(default = "false")]
    pub qr_login_can_show: bool,
    /// Whether the OAuth 2.0 login can start at the server's registration,
    /// for a user who has no account there yet.
    pub supports_registration: bool,
    /// Set when the login would go without HTTPS, which the user decides on
    /// before signing in.
    #[dart(lenient)]
    pub insecure: Option<InsecureHomeserver>,
}

/// Why signing in to a homeserver would go without HTTPS.
#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum InsecureHomeserver {
    /// The homeserver is at a plain HTTP address off this machine.
    Plaintext,
    /// The server name was looked up over HTTPS, and its `.well-known` file
    /// names a homeserver without it.
    Downgraded,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SsoIdentityProvider {
    pub id: String,
    pub name: String,
    /// An `mxc://` URI, for `sso_provider_icon`.
    pub icon: Option<String>,
}

/// Where a browser login goes.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct BrowserLoginUrl {
    /// Names the attempt to abort or complete, and which `login_completed`
    /// event is its outcome.
    pub attempt: u64,
    pub auth_url: String,
    /// Where the system's authentication session comes back to, if that is
    /// how this login returns: what it comes back with goes to
    /// `oauth_redirect`. Without it the login returns to a loopback port by
    /// itself.
    pub redirect_uri: Option<String>,
    /// The `state` the redirect of this attempt carries in its query, by
    /// which whoever watches for [`Self::redirect_uri`] tells it from any
    /// other. Given along with that.
    pub redirect_state: Option<String>,
}

/// What the browser shows once it came back, in the language of the app.
#[derive(Clone, Debug, Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct BrowserLoginPage {
    pub finishing_title: String,
    pub success_title: String,
    pub success_message: String,
    pub failure_title: String,
    pub failure_message: String,
}

/// How far signing in a new device with a QR code got, on either of the two
/// devices. What a step needs on screen comes with it and stays for the
/// steps after, as the new device shows its check code and the code of the
/// authorization server together.
#[derive(Serialize, Clone, PartialEq, Eq, Debug, Dart)]
#[serde(rename_all = "camelCase")]
pub struct QrLoginProgress {
    pub attempt: u64,
    pub step: QrLoginStep,
    /// What the QR code to show holds, ...
    #[dart(skip)]
    pub qr: Option<Vec<u8>>,
    /// ... and its picture.
    pub qr_code: Option<VerificationQrCodeData>,
    /// The two digits to enter on the device that shows the QR code.
    pub check_code: Option<String>,
    /// What the authorization server shows on the existing device for the
    /// user to compare.
    pub user_code: Option<String>,
    /// Where the existing device lets the user approve the new one.
    pub verification_uri: Option<String>,
    #[dart(lenient)]
    pub failure: Option<QrLoginFailure>,
    /// Why, when the failure is `error`.
    pub error_code: Option<ErrorCode>,
    #[dart(skip)]
    pub error: Option<String>,
}

impl QrLoginProgress {
    pub const fn starting(attempt: u64) -> Self {
        Self {
            attempt,
            step: QrLoginStep::Connecting,
            qr: None,
            qr_code: None,
            check_code: None,
            user_code: None,
            verification_uri: None,
            failure: None,
            error_code: None,
            error: None,
        }
    }
}

#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum QrLoginStep {
    Connecting,
    /// Waiting for the other device to scan `qr`.
    ShowingQr,
    /// The other device scanned, and shows the check code to enter here.
    EnteringCheckCode,
    /// This device scanned, and its `check_code` goes into the other one.
    ShowingCheckCode,
    /// The devices agree on how to sign in.
    Confirming,
    /// The app has to open `verification_uri` and say whether it could.
    OpeningVerification,
    /// The user approves the new device with the authorization server.
    WaitingForApproval,
    /// The new device is signed in and takes over the encryption secrets.
    Finishing,
    Done,
    Failed,
}

#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum QrLoginFailure {
    /// The user of this device called it off.
    Cancelled,
    OtherDeviceCancelled,
    /// The user refused the new device at the authorization server.
    Declined,
    Expired,
    /// Someone else wrote into the channel, or it could not be proven safe.
    Insecure,
    WrongCheckCode,
    /// The code scanned is not for signing in, ...
    NotALoginCode,
    /// ... or it is one of a device in the same role as this one.
    WrongKindOfCode,
    /// The homeserver or the other device lacks what this needs.
    Unsupported,
    DeviceAlreadyExists,
    DeviceNotFound,
    CannotOpenVerification,
    /// This device has no encryption secrets to hand on.
    NotVerified,
    OtherDeviceFailed,
    Error,
}

/// What an account can do to let another device in.
#[derive(Serialize, Clone, Copy, Debug, Default, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(
    name = "QrLoginSupport",
    constants(none = "QrLoginSupport(canScan: false, canShow: false)")
)]
pub struct QrGrantSupport {
    /// Its homeserver keeps sessions, so a new device may have a code for
    /// it to scan.
    pub can_scan: bool,
    /// Its homeserver lets it open a session, so it can show a code itself.
    pub can_show: bool,
}
