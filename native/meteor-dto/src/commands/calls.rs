//! The arguments of the calls commands.

use crate::{CallIntentData, CallLogPositionData, Dart};
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct JoinCallArgs {
    pub room_id: String,
    pub intent: CallIntentData,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CallLogArgs {
    pub before: Option<CallLogPositionData>,
    #[dart(default = "50")]
    pub limit: u32,
    #[serde(default)]
    #[dart(default = "false")]
    pub missed_only: bool,
    pub query: Option<String>,
}
