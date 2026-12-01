//! The arguments of the push commands.

use serde::Deserialize;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DiscoverPushGatewayArgs {
    pub endpoint: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NotificationAvatarArgs {
    pub avatar_url: String,
}
