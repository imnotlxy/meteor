//! The client's HTTP side: requests, their retries and token refresh, every
//! way of signing in, and the session file.
//!
//! [`Net`] sends any `ruma` request. It owns the session's tokens, so a
//! rejected token is dealt with in here, across processes too: see
//! [`refresh`]. Logins go through [`AuthFlow`] and [`BrowserLogins`], and end
//! in a [`LoggedIn`] that the caller stores and turns into a [`Net`]. Every
//! failure is a typed [`NetError`], and every decision about one reads that
//! type, never its text.

pub mod auth;
mod discovery;
mod error;
#[cfg(not(target_os = "ios"))]
mod file_lock;
#[cfg(any(target_os = "android", test))]
pub mod platform_tls;
mod private_files;
mod push_gateway;
pub mod refresh;
mod replaced_files;
mod retry;
mod session;
mod tasks;
#[cfg(any(test, feature = "testing"))]
pub mod testing;
mod transport;
pub mod uiaa;

pub use auth::{
    AuthFlow, BrowserLoginHost, BrowserLogins, Installing, LoggedIn, OAuthIntent,
    device_display_name, sso_provider_icon,
};
pub use discovery::{ServerDiscovery, probe_login_types};
pub use error::{
    EndpointFailure, NetError, OAuthError, OAuthTokenError, RefreshError, RefreshRejection,
    SessionValidity, Throttled, TransportError, TransportErrorKind, describe_error,
};
#[cfg(not(target_os = "ios"))]
pub use file_lock::FileRefreshLock;
pub use private_files::{create_private_file, create_private_folder, make_private};
pub use push_gateway::discover_push_gateway;
pub use refresh::{
    HeldRefreshLock, RefreshLease, RefreshLock, SessionEvent, land_refreshes_before_quitting,
    observe_refreshes_in_air,
};
pub use replaced_files::{while_not_replaced, while_not_replaced_making_lock};
pub use retry::{EarlyEnd, Retry, RetryState, RetryWait, RetryWatch, SendOptions};
pub use session::{
    FlightEnd, FlightStart, REFRESH_FLIGHT_LOCK_FILE, REFRESH_LOCK_FILE, RefreshFlight,
    SESSION_FILE, SESSION_LOCK_FILE, SessionMeta, SessionStore, SessionTokens, StoredAuthSession,
    StoredSession, TokenAdoption, TokenExpiry, UserSession,
};
pub use tasks::AccountTasks;
pub use transport::{AuthInput, Net, PathInput, SLIDING_SYNC_UNSUPPORTED};
