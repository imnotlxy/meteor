use crate::Dart;
use serde::{Deserialize, Serialize};

/// Where an MSC2545 image pack lives, which decides who can edit it.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ImagePackSource {
    /// The account's personal pack (`im.ponies.user_emotes` account data).
    User,
    /// An `im.ponies.room_emotes` state event of the room being viewed.
    Room,
    /// A room pack the user enabled everywhere via `im.ponies.emote_rooms`.
    Global,
}

/// A named set of custom stickers and emoticons (MSC2545).
#[derive(Clone, Debug, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct ImagePackData {
    pub id: String,
    pub source: ImagePackSource,
    pub display_name: String,
    pub avatar_url: Option<String>,
    pub room_id: Option<String>,
    pub state_key: Option<String>,
    /// Whether this room pack is listed in `im.ponies.emote_rooms`.
    #[dart(default = "false")]
    pub is_enabled_globally: bool,
    #[dart(default = "const []")]
    pub images: Vec<ImagePackImageData>,
}

/// A custom sticker or emoticon from an MSC2545 image pack.
#[derive(Clone, Debug, Deserialize, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct ImagePackImageData {
    pub shortcode: String,
    pub url: String,
    pub body: Option<String>,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub mime_type: Option<String>,
    pub size: Option<u64>,
    #[dart(default = "true")]
    pub is_sticker: bool,
    #[dart(default = "true")]
    pub is_emoticon: bool,
}
