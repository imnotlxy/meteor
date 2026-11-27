//! What to show of a resolved push, by the rules of the app's own push
//! handler (`presentPush` in `lib/services/push/push_background.dart`).

use crate::{settings::Settings, wording::Wording};
use meteor_dto::{GatewayPushData, PushNotificationData, PushNotificationStatus};

/// A notification to show, and what opens when it is clicked.
#[derive(Debug, PartialEq, Eq)]
pub struct Shown {
    /// One per room of an account, so that the room's next notification
    /// takes the place of this one.
    pub id: String,
    pub title: String,
    pub body: String,
    pub target: Target,
}

/// The notification's room, as the app's notification taps name it.
#[derive(Debug, PartialEq, Eq)]
pub struct Target {
    /// Empty for a push that names no account.
    pub account: String,
    pub room: String,
    pub event: String,
}

/// A failure shows that there is a message, as the app's handler shows it;
/// an event the push rules or the user's settings leave out shows nothing,
/// and neither does one that is gone.
pub fn shown(
    push: &GatewayPushData,
    data: &PushNotificationData,
    settings: &Settings,
    wording: &Wording,
) -> Option<Shown> {
    match data.status {
        PushNotificationStatus::Event => {
            if settings.notify_mentions_only && !data.is_mention {
                return None;
            }
        }
        PushNotificationStatus::Failed => {}
        PushNotificationStatus::NotFound
        | PushNotificationStatus::FilteredOut
        | PushNotificationStatus::Redacted => return None,
    }
    let account = push.account_id.clone().unwrap_or_default();
    Some(Shown {
        id: format!("room:{account}:{}", push.room_id),
        title: wording.title(data),
        body: wording.body(data),
        target: Target {
            account,
            room: push.room_id.clone(),
            event: push.event_id.clone(),
        },
    })
}

#[cfg(test)]
#[path = "present_tests.rs"]
mod tests;
