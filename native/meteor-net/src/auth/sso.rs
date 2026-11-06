//! The older `m.login.sso` redirect, for servers without OAuth 2.0.

use super::{AuthFlow, SessionEnding, UnfinishedLogin, device_display_name};
use crate::{error::NetError, retry::SendOptions};
use meteor_dto::{ErrorCode, HubError, HubResult};
use ruma::api::client::session::{
    login::{
        self,
        v3::{LoginInfo, Token},
    },
    sso_login, sso_login_with_provider,
};
use url::Url;

impl AuthFlow {
    /// Where the browser logs in, to come back to `return_url`.
    pub(crate) async fn sso_url(
        &self,
        return_url: &Url,
        idp_id: Option<&str>,
    ) -> Result<String, NetError> {
        let return_url = return_url.to_string();
        match idp_id {
            Some(idp_id) => {
                let request =
                    sso_login_with_provider::v3::Request::new(idp_id.to_owned(), return_url);
                self.net.url_of(request).await
            }
            None => {
                self.net
                    .url_of(sso_login::v3::Request::new(return_url))
                    .await
            }
        }
    }

    /// Exchanges the token in the redirect the browser came back with. Like a
    /// password login, this one must not end up with a refresh token.
    pub(crate) async fn finish_sso(&self, redirect: &Url) -> HubResult<UnfinishedLogin> {
        let token = redirect
            .query_pairs()
            .find_map(|(name, value)| (name == "loginToken").then(|| value.into_owned()))
            .ok_or_else(invalid_redirect)?;
        let mut request = login::v3::Request::new(LoginInfo::Token(Token::new(token)));
        request.initial_device_display_name = Some(device_display_name());
        let response = self
            .net
            .send_as(request, SendOptions::default(), None)
            .await
            .map_err(|error| refused_sso_login(&error))?;
        let login = self.accept_without_refresh_token(response).await?;
        let access_token = login.session.tokens().access_token.clone();
        let ending = SessionEnding::matrix(self.net.clone(), access_token);
        Ok(UnfinishedLogin { login, ending })
    }
}

pub(super) fn invalid_redirect() -> HubError {
    HubError::invalid("Invalid redirect from browser")
}

/// No password went into this login, so a refusal is no matter of a wrong one.
fn refused_sso_login(error: &NetError) -> HubError {
    let code = match error.login_code() {
        ErrorCode::IncorrectPassword => ErrorCode::Forbidden,
        code => code,
    };
    error.hub_with_code("SSO login failed", code)
}
