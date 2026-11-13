//! What members are called when nothing better is known of them.

use ruma::UserId;

/// What a member without a known name is called. Servers that ignore `$LAZY`
/// send no member event for whoever wrote the latest message of a listed
/// room, so the name often comes only after that message shows, and the
/// localpart is closer to it than the whole id. Room names and typing notices
/// say the same.
pub fn name_without_profile(user_id: &UserId) -> String {
    user_id.localpart().to_owned()
}
