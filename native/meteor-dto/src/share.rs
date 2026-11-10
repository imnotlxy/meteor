//! What a share extension shows and reports, in a process of its own beside
//! the app.

use crate::{AccountSummaryData, RoomSummaryData};
use serde::Serialize;

#[derive(Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct ShareAccountsData {
    pub accounts: Vec<AccountSummaryData>,
}

/// What a share has of an account's rooms before it asks the server.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ShareRoomsState {
    /// The list as it was last stored, by the app or by a share.
    Stored,
    /// Nothing is stored of the account's rooms yet: the list comes with
    /// refreshing it.
    NotFetched,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShareRoomsData {
    pub state: ShareRoomsState,
    pub rooms: Vec<RoomSummaryData>,
}

/// How far a share has got.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShareProgressData {
    pub share_id: String,
    /// The messages that are through.
    pub sent: u32,
    pub messages: u32,
    /// Of the file on its way.
    pub transferred_bytes: u64,
    pub total_bytes: Option<u64>,
}
