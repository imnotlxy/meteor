//! What Meteor asks of the server: the sliding sync settings of both
//! connections, field for field those of the builds on matrix-sdk-ui, which
//! `tests/sdk_parity.rs` compares, except for naming the user instead of `$ME`
//! and asking for sticky events.

use ruma::{UserId, api::client::sync::sync_events::v5, events::StateEventType};
use std::time::Duration;

/// The SDK's own name, like the list's: a position is only good for the
/// connection it came from, and the rooms connection goes on from the one the
/// last SDK-based build left, see `meteor_matrix::import`.
pub const ROOMS_CONNECTION: &str = "room-list";
pub const ALL_ROOMS_LIST: &str = "all_rooms";
/// The SDK never went on from a position of this one, so nothing ties its name.
pub const E2EE_CONNECTION: &str = "meteor-e2ee";
/// The to-device messages a process that resolves a push takes in. Apart from
/// [`E2EE_CONNECTION`], whose position belongs to the main app.
pub const PUSH_KEYS_CONNECTION: &str = "meteor-nse";
/// The one look at a room of a process that resolves a push.
pub const PUSH_ROOM_CONNECTION: &str = "meteor-push-room";
/// Watches the room of a call ringing in a process that resolved its push.
pub const RING_WATCH_CONNECTION: &str = "meteor-ring-watch";
/// The room list of a process that offers the rooms to share into, which has
/// a store of its own for it. Apart from [`ROOMS_CONNECTION`], whose position
/// belongs to the main app.
pub const SHARE_ROOMS_CONNECTION: &str = "meteor-share-rooms";
/// Listens for to-device messages beside whoever takes them in.
pub const PUSH_KEY_NEWS_CONNECTION: &str = "meteor-push-key-news";

/// How long the server may hold a request open when nothing happens.
pub const POLL_TIMEOUT: Duration = Duration::from_secs(30);
/// How long a request may take on top of the time the server may hold it.
pub const NETWORK_TIMEOUT: Duration = Duration::from_secs(30);

/// Rooms that keep their subscription after being opened, so switching
/// between a few conversations leaves no timeline gaps.
pub const MAX_OPENED_ROOMS: usize = 5;

pub(crate) const LIST_TIMELINE_LIMIT: u32 = 1;
pub(crate) const SUBSCRIPTION_TIMELINE_LIMIT: u32 = 20;
/// Pushes are about what just happened. An older event is fetched by its ID.
pub(crate) const PUSH_ROOM_TIMELINE_LIMIT: u32 = 16;

/// How many rooms the first request of a run asks for, so that the top of the
/// room list arrives quickly.
pub(crate) const PRIMING_END: u32 = 19;
/// How many rooms the list grows by with each request.
pub(crate) const GROWTH: u32 = 100;
/// A list window this old is likely to come back heavy, so it starts over
/// from the small window of a new run.
pub(crate) const WINDOW_LIFESPAN: Duration = Duration::from_secs(1800);

/// The call slots of MSC4143, which open a room for calls.
const RTC_SLOT: &str = "org.matrix.msc4143.rtc.slot";
const STABLE_RTC_SLOT: &str = "m.rtc.slot";

/// The member event of the user is asked for by name: `$ME` is gone from
/// MSC4186 and servers may take it literally, which leaves the user without
/// their own membership and so without unread counts and mentions.
pub(crate) fn list_required_state(user_id: &UserId) -> Vec<(StateEventType, String)> {
    let any = || String::new();
    let all = || "*".to_owned();
    vec![
        (StateEventType::RoomName, any()),
        (StateEventType::RoomEncryption, any()),
        (StateEventType::RoomMember, "$LAZY".to_owned()),
        (StateEventType::RoomMember, user_id.to_string()),
        (StateEventType::RoomTopic, any()),
        (StateEventType::RoomAvatar, any()),
        (StateEventType::RoomCanonicalAlias, any()),
        (StateEventType::RoomPowerLevels, any()),
        (StateEventType::CallMember, all()),
        (StateEventType::from(RTC_SLOT), all()),
        (StateEventType::from(STABLE_RTC_SLOT), all()),
        (StateEventType::RoomJoinRules, any()),
        (StateEventType::RoomTombstone, any()),
        (StateEventType::RoomCreate, any()),
        (StateEventType::RoomHistoryVisibility, any()),
        (StateEventType::MemberHints, any()),
        (StateEventType::SpaceParent, all()),
        (StateEventType::SpaceChild, all()),
        (StateEventType::BeaconInfo, all()),
        (StateEventType::RoomRetention, any()),
    ]
}

pub(crate) fn subscription_required_state(user_id: &UserId) -> Vec<(StateEventType, String)> {
    let mut required_state = list_required_state(user_id);
    required_state.push((StateEventType::RoomPinnedEvents, String::new()));
    required_state
}

pub(crate) fn rooms_extensions() -> v5::request::Extensions {
    let mut extensions = v5::request::Extensions::default();
    extensions.account_data.enabled = Some(true);
    extensions.receipts.enabled = Some(true);
    extensions.receipts.rooms = Some(vec![v5::request::ExtensionRoomConfig::AllSubscribed]);
    extensions.typing.enabled = Some(true);
    extensions.profiles.enabled = Some(true);
    // Sticky events older than a room's timeline only come this way, and
    // calls are made of them.
    extensions.sticky_events.enabled = Some(true);
    extensions
}

/// Direct chats are what a list of rooms to choose from needs of these.
pub(crate) fn room_choice_extensions() -> v5::request::Extensions {
    let mut extensions = v5::request::Extensions::default();
    extensions.account_data.enabled = Some(true);
    extensions
}

/// Push rules and direct chats are what a look at one room needs of these,
/// and the sticky events tell whether a call's notification still rings.
pub(crate) fn push_room_extensions() -> v5::request::Extensions {
    let mut extensions = v5::request::Extensions::default();
    extensions.account_data.enabled = Some(true);
    extensions.sticky_events.enabled = Some(true);
    extensions
}

/// Without the `e2ee` extension: device lists and key counts stay with the
/// main app, whose next round brings them all the same.
pub(crate) fn push_keys_extensions(to_device_since: Option<String>) -> v5::request::Extensions {
    let mut extensions = v5::request::Extensions::default();
    extensions.to_device.enabled = Some(true);
    extensions.to_device.since = to_device_since;
    extensions
}

pub(crate) fn e2ee_extensions(to_device_since: Option<String>) -> v5::request::Extensions {
    let mut extensions = v5::request::Extensions::default();
    extensions.to_device.enabled = Some(true);
    extensions.to_device.since = to_device_since;
    extensions.e2ee.enabled = Some(true);
    extensions
}
