use super::SpaceRoomMembershipData;
use serde::Serialize;

/// The pending requests to join ("knocks") of a room, for the members whose
/// power level allows answering them.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct KnockRequestsData {
    pub room_id: String,
    /// Newest first.
    pub requests: Vec<KnockRequestData>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct KnockRequestData {
    /// The knock membership event, which identifies the request: knocking
    /// again after a decline is a new request.
    pub event_id: String,
    pub user_id: String,
    pub display_name: Option<String>,
    pub avatar_url: Option<String>,
    pub reason: Option<String>,
    pub timestamp_millis: Option<u64>,
    /// Marked as seen in this account's store, e.g. by dismissing the banner.
    pub is_seen: bool,
    /// Accepting invites the user, which needs the invite level.
    pub can_accept: bool,
    /// Declining kicks the knocking user, which needs the kick level and a
    /// higher level than theirs.
    pub can_decline: bool,
    pub can_ban: bool,
}

/// The user's own membership of a room changed through sync, e.g. a knock
/// was answered with an invite or declined.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OwnMembershipData {
    pub room_id: String,
    pub membership: SpaceRoomMembershipData,
}
