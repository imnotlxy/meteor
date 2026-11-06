//! Password sessions signed in before logins stopped asking for refresh
//! tokens, which keep their refresh token and an access token that expires.
//!
//! Temporary: delete this module, and its calls, before the first release
//! (tracked in #314). Nobody outside development builds has such a session.
//!
//! Only the main app refreshes these sessions. Any other client goes without
//! until the main app has stored new tokens, and pushes meanwhile fall back to
//! the generic notification.

use crate::session::StoredAuthSession;

pub(crate) fn only_the_main_app_refreshes(session: &StoredAuthSession) -> bool {
    matches!(session, StoredAuthSession::Matrix(session) if session.tokens.refresh_token.is_some())
}
