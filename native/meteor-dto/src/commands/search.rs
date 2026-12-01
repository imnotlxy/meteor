//! The arguments of the search commands.

use crate::Dart;
use crate::MessageSearchFilterData;
use serde::Deserialize;

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MessageSearchArgs {
    pub room_id: String,
    pub query: String,
    #[serde(default)]
    #[dart(default = "MessageSearchFilter.none")]
    pub filter: MessageSearchFilterData,
    pub anchor_message_id: Option<String>,
    pub limit: u32,
    pub search_backwards_limit: u32,
    /// Searches unencrypted rooms on the homeserver.
    #[serde(default)]
    #[dart(default = "false")]
    pub use_server_search: bool,
    /// Searches the local index of encrypted rooms.
    #[serde(default)]
    #[dart(default = "false")]
    pub use_local_index: bool,
    /// Continues a server or index search; set, it takes the place of the
    /// anchor.
    pub server_next_batch: Option<String>,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct GlobalMessageSearchArgs {
    pub query: String,
    #[serde(default)]
    #[dart(default = "MessageSearchFilter.none")]
    pub filter: MessageSearchFilterData,
    pub limit: u32,
    /// Searches unencrypted rooms on the homeserver.
    #[serde(default)]
    #[dart(default = "false")]
    pub use_server_search: bool,
    /// Of the page before, to get the next.
    pub cursor: Option<String>,
}
