//! What the homeserver pushes: this device's pushers, and each room's
//! notification mode, which lives in the account's push rules so that pushes
//! and unread counts follow it and it carries over to the user's other
//! clients.

use super::{
    account_data::ask,
    support::{session_of, store_failure},
};
use crate::accounts::Account;
use crate::rooms::user_defined_mode;
use crate::runtime::Session;
use meteor_dto::{ErrorCode, HubError, RoomNotificationModeData};
use ruma::{
    OwnedDeviceId, OwnedRoomId, RoomId,
    api::client::{
        device::get_device,
        push::{
            Pusher, PusherIds, PusherInit, PusherKind, delete_pushrule,
            set_pusher::{self, v3::PusherAction},
            set_pushrule,
        },
    },
    push::{
        Action, EventMatchConditionData, HttpPusherData, NewConditionalPushRule, NewPushRule,
        NewSimplePushRule, PushCondition, PushFormat, RuleKind, Ruleset, SoundTweakValue, Tweak,
    },
};
use serde_json::json;

const APP_DISPLAY_NAME: &str = "Meteor";
/// Names the account's directory in the push, so that it can be traced back
/// to the account it is for. Sent inside [`DEFAULT_PAYLOAD_PUSHER_DATA`]: of
/// the pusher's data, that is all Sygnal copies into a push, at its top level,
/// while hedwig passes the whole data on as JSON in the push's `devices`. The
/// push entry points read both.
pub(crate) const ACCOUNT_PUSHER_DATA: &str = "meteor_account";
pub(crate) const DEFAULT_PAYLOAD_PUSHER_DATA: &str = "default_payload";
const MODE_FAILURE: &str = "Failed to update the room notification mode";

pub struct NewPusher {
    pub pushkey: String,
    pub app_id: String,
    pub gateway_url: String,
    pub data_message: Option<String>,
    pub device_display_name: Option<String>,
    pub lang: String,
}

pub async fn set_pusher(account: &Account, pusher: NewPusher) -> Result<(), HubError> {
    let session = session_of(account)?;
    let device_display_name = match pusher.device_display_name {
        Some(name) if !name.trim().is_empty() => name,
        _ => own_device_display_name(&session)
            .await
            .unwrap_or_else(|| APP_DISPLAY_NAME.to_owned()),
    };

    let mut data = HttpPusherData::new(pusher.gateway_url);
    data.format = Some(PushFormat::EventIdOnly);
    if let Some(data_message) = pusher.data_message {
        data.data
            .insert("data_message".to_owned(), json!(data_message));
    }
    data.data.insert(
        DEFAULT_PAYLOAD_PUSHER_DATA.to_owned(),
        json!({ ACCOUNT_PUSHER_DATA: account.id().to_string() }),
    );

    let registered: Pusher = PusherInit {
        ids: PusherIds::new(pusher.pushkey, pusher.app_id),
        kind: PusherKind::Http(data),
        app_display_name: APP_DISPLAY_NAME.to_owned(),
        device_display_name,
        profile_tag: None,
        lang: pusher.lang,
    }
    .into();

    // `append`: every account signed in on this device registers the same
    // push key, and without it a homeserver drops the pushers of the other
    // accounts it hosts.
    let mut request = set_pusher::v3::Request::post(registered);
    if let PusherAction::Post(post) = &mut request.action {
        post.append = true;
    }
    ask(account, &session, request, "Failed to register pusher")
        .await
        .map(|_| ())
}

pub async fn delete_pusher(
    account: &Account,
    pushkey: String,
    app_id: String,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let request = set_pusher::v3::Request::delete(PusherIds::new(pushkey, app_id));
    ask(account, &session, request, "Failed to delete pusher")
        .await
        .map(|_| ())
}

async fn own_device_display_name(session: &Session) -> Option<String> {
    let device_id: OwnedDeviceId = session.net.meta()?.device_id.clone();
    let request = get_device::v3::Request::new(device_id);
    let device = session.net.send(request).await.ok()?.device;
    device.display_name.filter(|name| !name.trim().is_empty())
}

/// Writes the room's push rule and only then changes what the room shows, so
/// the UI never shows a mode the server did not accept.
pub async fn set_room_notification_mode(
    account: &Account,
    room_id: &str,
    mode: RoomNotificationModeData,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let ruleset = session.rooms.ruleset().await.map_err(store_failure)?;
    if user_defined_mode(&ruleset, &room_id) == Some(mode) {
        return Ok(());
    }

    let change = ModeChange::of(&ruleset, &room_id, mode);
    let request = set_pushrule::v3::Request::new(change.new_rule.clone());
    ask(account, &session, request, MODE_FAILURE).await?;
    for (kind, rule_id) in &change.replaced {
        let request = delete_pushrule::v3::Request::new(kind.clone(), rule_id.clone());
        ask(account, &session, request, MODE_FAILURE).await?;
    }
    session
        .rooms
        .accept_ruleset(room_id, move |ruleset| change.applied_to(ruleset))
        .await
        .map_err(store_failure)
}

async fn joined_room(session: &Session, room_id: &str) -> Result<OwnedRoomId, HubError> {
    let room_id = RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let membership = session
        .rooms
        .membership(room_id.clone())
        .await
        .map_err(store_failure)?
        .ok_or_else(|| HubError::not_found(format!("Room {room_id} is not known")))?;
    if membership != ruma::events::room::member::MembershipState::Join {
        return Err(HubError::new(
            ErrorCode::Forbidden,
            format!("Not joined to room {room_id}"),
        ));
    }
    Ok(room_id)
}

/// The rule that says `mode` for a room, and the rules of the room it takes
/// the place of. The new rule goes first: a failure in between then leaves
/// the room with a rule of the user's rather than none.
#[derive(Clone, Debug)]
struct ModeChange {
    new_rule: NewPushRule,
    replaced: Vec<(RuleKind, String)>,
}

impl ModeChange {
    fn of(ruleset: &Ruleset, room_id: &RoomId, mode: RoomNotificationModeData) -> Self {
        let new_rule = rule_for(room_id, mode);
        let new_kind = new_rule.kind();
        let replaced = custom_rules_of(ruleset, room_id)
            .into_iter()
            .filter(|(kind, rule_id)| *kind != new_kind || rule_id != room_id.as_str())
            .collect();
        Self { new_rule, replaced }
    }

    fn applied_to(self, mut ruleset: Ruleset) -> Ruleset {
        for (kind, rule_id) in self.replaced {
            // Sync may have got there first, which leaves nothing to remove.
            let _ = ruleset.remove(kind, rule_id);
        }
        match self.new_rule {
            // `Ruleset::insert` puts a new override behind the master rule
            // and panics where the server listed none.
            NewPushRule::Override(rule) if ruleset.override_.is_empty() => {
                ruleset.override_.insert(rule.into());
            }
            // A rule that is there already gets replaced, which can't fail
            // for the rules of a room: they are not server-default ones.
            rule => {
                let _ = ruleset.insert(rule, None, None);
            }
        }
        ruleset
    }
}

fn rule_for(room_id: &RoomId, mode: RoomNotificationModeData) -> NewPushRule {
    match mode {
        RoomNotificationModeData::AllMessages => NewPushRule::Room(NewSimplePushRule::new(
            room_id.to_owned(),
            vec![
                Action::Notify,
                Action::SetTweak(Tweak::Sound(SoundTweakValue::Default)),
            ],
        )),
        RoomNotificationModeData::MentionsOnly => {
            NewPushRule::Room(NewSimplePushRule::new(room_id.to_owned(), Vec::new()))
        }
        RoomNotificationModeData::Mute => NewPushRule::Override(NewConditionalPushRule::new(
            room_id.to_string(),
            vec![room_condition(room_id)],
            Vec::new(),
        )),
    }
}

fn room_condition(room_id: &RoomId) -> PushCondition {
    PushCondition::EventMatch(EventMatchConditionData::new(
        "room_id".to_owned(),
        room_id.to_string(),
    ))
}

/// Every rule of the user's that speaks of the room alone.
fn custom_rules_of(ruleset: &Ruleset, room_id: &RoomId) -> Vec<(RuleKind, String)> {
    let is_of_room = |conditions: &[PushCondition]| {
        conditions.iter().any(|condition| {
            matches!(condition, PushCondition::EventMatch(data)
                if data.key == "room_id" && data.pattern == room_id.as_str())
        })
    };
    let conditional = |kind: RuleKind, rule_id: &str, conditions: &[PushCondition]| {
        (rule_id == room_id.as_str() || is_of_room(conditions)).then(|| (kind, rule_id.to_owned()))
    };
    let overrides = ruleset
        .override_
        .iter()
        .filter_map(|rule| conditional(RuleKind::Override, &rule.rule_id, &rule.conditions));
    let underrides = ruleset
        .underride
        .iter()
        .filter_map(|rule| conditional(RuleKind::Underride, &rule.rule_id, &rule.conditions));
    let rooms = ruleset
        .room
        .iter()
        .filter(|rule| rule.rule_id == *room_id)
        .map(|rule| (RuleKind::Room, rule.rule_id.to_string()));
    overrides.chain(rooms).chain(underrides).collect()
}

#[cfg(test)]
#[path = "account_push_tests.rs"]
mod tests;
