//! What the desktop integration of Linux hands to Dart: what the user did
//! with a notification, and what a UnifiedPush distributor said. D-Bus itself
//! is spoken in Rust (`meteor-dbus`), by the app and by the helper that
//! stands in for it while it does not run.

use crate::{Dart, PushNotificationData};
use serde::{Deserialize, Serialize};

/// What a click on a room's notification opens, as the notification taps of
/// every platform name it.
#[derive(Serialize, Deserialize, Debug, Clone, Default, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub struct DesktopNotificationTargetData {
    /// `None` where the notification was shown before its account was known.
    pub account_id: Option<String>,
    pub room_id: String,
    pub event_id: Option<String>,
    pub timestamp_millis: Option<i64>,
}

#[derive(Serialize, Debug, Clone, Copy, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub enum DesktopNotificationDeed {
    Opened,
    MarkedRead,
    Replied,
}

/// What the user did with a room's notification.
#[derive(Serialize, Debug, Clone, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub struct DesktopNotificationEventData {
    pub deed: DesktopNotificationDeed,
    pub target: DesktopNotificationTargetData,
    /// What the user wrote, for [`DesktopNotificationDeed::Replied`].
    pub text: Option<String>,
    /// Which conversation of the room the notification showed, for a reply
    /// to be added to that one only.
    pub conversation: Option<u64>,
}

#[derive(Serialize, Debug, Clone, Copy, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub enum DesktopCallPress {
    Open,
    Answer,
    Decline,
}

/// A press on the notification of a ringing call, which may be another
/// account's than the one in front.
#[derive(Serialize, Debug, Clone, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "DesktopCallPressed")]
pub struct DesktopCallPressData {
    pub account_id: Option<String>,
    pub room_id: String,
    pub call_id: String,
    pub press: DesktopCallPress,
    /// What the desktop handed along for bringing the app's window forward.
    pub activation_token: Option<String>,
}

/// What became of a message Rust was asked to show.
#[derive(Serialize, Clone, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(constants(nothing = "DesktopShown(shown: false)"))]
pub struct DesktopShownData {
    /// Whether a notification of it went to the desktop.
    pub shown: bool,
    /// How the event stood when it was looked at right before showing, where
    /// that was asked for.
    pub standing: Option<PushNotificationData>,
}

#[derive(Serialize, Debug, Clone, Copy, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub enum UnifiedPushNews {
    NewEndpoint,
    Unregistered,
    RegistrationFailed,
    DistributorBack,
}

/// What a UnifiedPush distributor told the app, or what became of a
/// registration.
#[derive(Serialize, Debug, Clone, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "UnifiedPushNewsEvent")]
pub struct UnifiedPushEventData {
    pub news: UnifiedPushNews,
    /// For [`UnifiedPushNews::NewEndpoint`].
    pub endpoint: Option<String>,
    /// For [`UnifiedPushNews::RegistrationFailed`]: the specification's
    /// reason where the distributor gave one, `UNREACHABLE` or `NAME_TAKEN`.
    pub reason: Option<String>,
}

#[derive(Serialize, Debug, Clone, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "DistributorOnBus")]
pub struct UnifiedPushDistributorData {
    /// Its name on the bus.
    pub id: String,
    /// What the user knows it by.
    pub name: String,
}

/// The distributors on the session bus. Not `available` where the bus can't
/// be reached.
#[derive(Serialize, Debug, Clone, Default, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "DistributorsOnBus")]
pub struct UnifiedPushDistributorsData {
    pub available: bool,
    pub distributors: Vec<UnifiedPushDistributorData>,
}

/// Whether the session bus could be reached for what was asked.
#[derive(Serialize, Debug, Clone, Copy, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub struct UnifiedPushReachData {
    pub available: bool,
}

/// The UnifiedPush registration as it is kept on the device.
#[derive(Serialize, Debug, Clone, Default, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub struct UnifiedPushRegistrationData {
    /// The distributor chosen last, unless the registration with it ended.
    pub distributor: Option<String>,
    pub endpoint: Option<String>,
    /// The registration ended without the user's doing.
    pub ended: bool,
}
