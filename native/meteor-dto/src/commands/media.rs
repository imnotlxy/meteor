//! The arguments of the media commands.

use crate::Dart;
use serde::Deserialize;

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MessageImageArgs {
    pub room_id: String,
    pub image_source: String,
    pub image_thumbnail_source: Option<String>,
    pub width: u32,
    pub height: u32,
    #[serde(default)]
    #[dart(default = "false")]
    pub original: bool,
    #[serde(default)]
    #[dart(default = "false")]
    pub animated: bool,
    #[serde(default)]
    #[dart(default = "false")]
    pub refetch: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LinkPreviewArgs {
    pub room_id: String,
    pub url: String,
    /// Whether the user lets messages in encrypted rooms have previews.
    pub in_encrypted_rooms: bool,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MxcImageArgs {
    pub url: String,
    pub width: u32,
    pub height: u32,
    #[serde(default)]
    #[dart(default = "false")]
    pub original: bool,
    #[serde(default)]
    #[dart(default = "false")]
    pub refetch: bool,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MediaFileArgs {
    pub room_id: String,
    pub media_source: String,
    #[dart(skip_if_null)]
    pub file_name: Option<String>,
    #[dart(skip_if_null)]
    pub mime_type: Option<String>,
    #[dart(skip_if_null)]
    pub declared_size: Option<u64>,
    #[dart(skip_if_null)]
    pub max_bytes: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LeaseArgs {
    pub lease: u64,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FileDownloadArgs {
    pub room_id: String,
    pub file_source: String,
    pub destination_path: String,
    pub file_name: String,
    #[dart(skip_if_null)]
    pub declared_size: Option<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomMediaHistoryArgs {
    pub room_id: String,
    pub from: Option<String>,
    pub limit: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TransferArgs {
    pub transfer_id: String,
}

/// The bytes to save are the command payload.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SaveFileArgs {
    pub destination_path: String,
}
