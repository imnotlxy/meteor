//! The arguments of the share commands.

use crate::Dart;
use serde::Deserialize;
use std::path::PathBuf;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ShareScopeArgs {
    pub data_dir: PathBuf,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ShareAccountArgs {
    pub data_dir: PathBuf,
    #[dart(name = "account")]
    pub account_id: String,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ShareAvatarArgs {
    pub data_dir: PathBuf,
    #[dart(name = "account")]
    pub account_id: String,
    pub url: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ShareThumbnailArgs {
    pub path: PathBuf,
    pub mime_type: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ShareFileArgs {
    pub path: PathBuf,
    pub file_name: String,
    pub mime_type: String,
    #[dart(skip_if_null)]
    pub width: Option<u32>,
    #[dart(skip_if_null)]
    pub height: Option<u32>,
    #[dart(skip_if_null)]
    pub duration_millis: Option<u64>,
    #[serde(default)]
    pub is_animated: bool,
    #[dart(skip_if_null)]
    pub thumbnail: Option<ShareThumbnailArgs>,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ShareSendArgs {
    pub data_dir: PathBuf,
    pub share_id: String,
    #[dart(name = "account")]
    pub account_id: String,
    pub room_id: String,
    #[dart(skip_if_null)]
    pub text: Option<String>,
    #[serde(default)]
    pub files: Vec<ShareFileArgs>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ShareCancelArgs {
    pub share_id: String,
}
