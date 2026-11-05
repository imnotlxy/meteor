//! Password sessions signed in before logins stopped asking for refresh
//! tokens, which keep their refresh token and an access token that expires.
//!
//! Temporary: delete this module, and its calls, before the first release
//! (tracked in #314). Nobody outside development builds has such a session.
//!
//! The SDK refreshes these sessions without a cross-process lock, so two
//! clients could spend the same refresh token and sign the session out. Only
//! the main app's client refreshes them, then: any other client goes without
//! until the main app has stored new tokens, and pushes meanwhile fall back to
//! the generic notification.
//!
//! That includes the client Android's push isolate builds. It runs in the main
//! app's process, but it is a client of its own that the main client's
//! in-process refresh lock knows nothing about.

use matrix_sdk::{AuthSession, Client};

pub(super) fn only_the_main_app_refreshes(session: &AuthSession) -> bool {
    matches!(session, AuthSession::Matrix(session) if session.tokens.refresh_token.is_some())
}

pub(super) fn only_the_main_app_refreshes_client(client: &Client) -> bool {
    client
        .session()
        .is_some_and(|session| only_the_main_app_refreshes(&session))
}
