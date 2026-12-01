//! What shows of a resolved push. Whether it shows and in which words is
//! decided where it was resolved (`meteor_matrix::notify`), for the helper
//! as for the app: here it only gets its place among the notifications.

use meteor_dbus::portal::MessageTarget;
use meteor_dto::{GatewayPushData, PushNotificationData, PushNotificationStatus};

/// A notification to show, and what opens when it is clicked.
#[derive(Debug, PartialEq, Eq)]
pub struct Shown {
    /// One per room of an account, so that the room's next notification
    /// takes the place of this one.
    pub id: String,
    pub title: String,
    pub body: String,
    /// The file of the room's picture, where the push came with one.
    pub picture: Option<String>,
    pub target: MessageTarget,
}

/// `None` for what shows nothing: an event the push rules or the user's
/// settings leave out, or one that is gone.
pub fn shown(push: &GatewayPushData, data: &PushNotificationData) -> Option<Shown> {
    match data.status {
        PushNotificationStatus::Event | PushNotificationStatus::Failed => {}
        PushNotificationStatus::NotFound
        | PushNotificationStatus::FilteredOut
        | PushNotificationStatus::Redacted => return None,
    }
    let account = push.account_id.clone().unwrap_or_default();
    Some(Shown {
        id: format!("room:{account}:{}", push.room_id),
        title: data.title.clone()?,
        body: data.body.clone()?,
        picture: data.room_avatar_path.clone(),
        target: MessageTarget {
            account,
            room: push.room_id.clone(),
            event: push.event_id.clone(),
        },
    })
}

#[cfg(test)]
#[path = "present_tests.rs"]
mod tests;
