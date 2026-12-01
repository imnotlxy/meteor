use crate::Dart;
use serde::{Deserialize, Serialize};

/// The power level each room action needs, shown on the room's roles and
/// permissions page.
#[derive(Debug, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomPowerLevelSettingsData {
    pub thresholds: Vec<PowerLevelThresholdData>,
    /// `None` for a creator of a room whose version ranks creators above
    /// every power level.
    pub own_level: Option<i64>,
    /// Whether the user may change the room's power levels at all.
    #[dart(default = "false")]
    pub can_change: bool,
    #[dart(default = "0")]
    pub users_default: i64,
}

/// The level [action] needs, and whether the user may change it.
#[derive(Debug, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct PowerLevelThresholdData {
    pub action: PowerLevelActionData,
    pub level: i64,
    /// Whether the user's level is high enough to change this threshold: the
    /// homeserver refuses changes to a threshold above the sender's level,
    /// whether from it or to it.
    #[dart(default = "false")]
    pub can_change: bool,
}

/// A room action whose required power level the roles and permissions page
/// shows and edits. [changeOtherSettings] is every other kind of room state.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Dart)]
#[serde(rename_all = "camelCase")]
pub enum PowerLevelActionData {
    SendMessages,
    Invite,
    Kick,
    Ban,
    RedactOthers,
    NotifyRoom,
    PinMessages,
    ChangeName,
    ChangeTopic,
    ChangeAvatar,
    ChangeJoinRule,
    ChangeHistoryVisibility,
    EnableEncryption,
    ChangePowerLevels,
    /// Every other kind of room state, `state_default`.
    ChangeOtherSettings,
}
