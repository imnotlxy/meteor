//! Reads who `meteor_session.json` belongs to, and whether it can start at
//! all, without opening anything of the account. The file itself is
//! `meteor-net`'s; this only looks at it from outside for the account switcher.

use super::layout::{AccountCard, AccountDir};
use serde::Deserialize;
use std::io;

#[derive(Debug, PartialEq, Eq)]
pub(super) struct StoredIdentity {
    pub(super) user_id: String,
    pub(super) homeserver_url: String,
}

#[derive(Deserialize)]
struct SessionFile {
    homeserver_url: String,
    session: StoredAuth,
}

#[derive(Deserialize)]
enum StoredAuth {
    Matrix(StoredUser),
    OAuth { user_session: StoredUser },
}

/// `access_token` is only here so that a session without one reads as the
/// damaged file it is.
#[derive(Deserialize)]
struct StoredUser {
    user_id: String,
    #[serde(rename = "access_token")]
    _access_token: String,
}

/// The outer error is the file not being readable, which may pass; the inner
/// one its contents, invalid encoding included, which can never be parsed.
fn parse(dir: &AccountDir) -> io::Result<Result<SessionFile, serde_json::Error>> {
    let contents = std::fs::read(dir.session_file())?;
    Ok(serde_json::from_slice(&contents))
}

impl StoredIdentity {
    pub(super) fn read(dir: &AccountDir) -> Option<Self> {
        let stored = parse(dir).ok()?.ok()?;
        let (StoredAuth::Matrix(user) | StoredAuth::OAuth { user_session: user }) = stored.session;
        Some(Self {
            user_id: user.user_id,
            homeserver_url: stored.homeserver_url,
        })
    }
}

/// Whether only a new login brings `dir` back, also before any restore tried:
/// an account that does not run may have lost its session since it last did.
pub(super) fn waits_for_sign_in(dir: &AccountDir, card: &AccountCard) -> bool {
    card.needs_sign_in || dir.lost_its_session() || matches!(parse(dir), Ok(Err(_)))
}

#[cfg(test)]
mod tests {
    use super::{StoredIdentity, waits_for_sign_in};
    use crate::accounts::layout::{AccountCard, AccountDir};
    use crate::testing::scratch_dir;
    use serde_json::json;

    fn account_with_session(app: &std::path::Path, contents: &str) -> AccountDir {
        let account = AccountDir::at(app.join("accounts").join("a"));
        let written = std::fs::create_dir_all(account.path())
            .and_then(|()| std::fs::write(account.session_file(), contents));
        assert!(written.is_ok(), "{written:?}");
        account
    }

    fn identity() -> Option<StoredIdentity> {
        Some(StoredIdentity {
            user_id: "@a:example.org".to_owned(),
            homeserver_url: "https://example.org/".to_owned(),
        })
    }

    #[test]
    fn a_password_session_tells_who_it_belongs_to() {
        let app = scratch_dir("stored-matrix");
        let stored = json!({
            "homeserver_url": "https://example.org/",
            "session": {"Matrix": {
                "user_id": "@a:example.org",
                "device_id": "DEVICE",
                "access_token": "token",
            }},
        });
        let account = account_with_session(&app, &stored.to_string());
        assert_eq!(StoredIdentity::read(&account), identity());
        assert!(!waits_for_sign_in(&account, &AccountCard::default()));
    }

    #[test]
    fn an_oauth_session_tells_who_it_belongs_to() {
        let app = scratch_dir("stored-oauth");
        let stored = json!({
            "homeserver_url": "https://example.org/",
            "session": {"OAuth": {
                "client_id": "client",
                "user_session": {
                    "user_id": "@a:example.org",
                    "device_id": "DEVICE",
                    "access_token": "token",
                    "refresh_token": "refresh",
                },
            }},
            "replaced_tokens": {"access_token": "old"},
        });
        let account = account_with_session(&app, &stored.to_string());
        assert_eq!(StoredIdentity::read(&account), identity());
    }

    #[test]
    fn a_session_that_can_never_be_read_waits_for_a_sign_in() {
        let app = scratch_dir("stored-damaged");
        let account = account_with_session(&app, "{\"homeserver_url\":");
        assert_eq!(StoredIdentity::read(&account), None);
        assert!(waits_for_sign_in(&account, &AccountCard::default()));
    }

    #[test]
    fn a_session_without_tokens_waits_for_a_sign_in() {
        let app = scratch_dir("stored-no-token");
        let stored = json!({
            "homeserver_url": "https://example.org/",
            "session": {"Matrix": {"user_id": "@a:example.org"}},
        });
        let account = account_with_session(&app, &stored.to_string());
        assert!(waits_for_sign_in(&account, &AccountCard::default()));
    }
}
