//! Push rule evaluation for one room, and the room's notification mode.

use super::{RoomsModel, account::AccountView, row::active_members, state};
use futures_util::FutureExt;
use meteor_dto::RoomNotificationModeData;
use meteor_store::{ReadTx, ReplayableTx, RoomRow as StoredRoom, StoreError, StoredEvent};
use ruma::{
    OwnedRoomId, RoomId, UInt, UserId,
    events::{AnySyncTimelineEvent, GlobalAccountDataEventType},
    push::{
        Action, PredefinedUnderrideRuleId, PushCondition, PushConditionRoomCtx, RuleKind, Ruleset,
    },
    serde::Raw,
};
use serde_json::json;

impl RoomsModel {
    pub(crate) async fn ruleset(&self) -> Result<Ruleset, StoreError> {
        let user_id = self.user_id.clone();
        self.store
            .read(move |tx| Ok(AccountView::read(tx, &user_id)?.ruleset.clone()))
            .await
    }

    /// Takes in a change of the push rules that the server accepted, so that
    /// `room_id` shows it without waiting for sync to bring it back.
    pub(crate) async fn accept_ruleset(
        &self,
        room_id: OwnedRoomId,
        change: impl FnOnce(Ruleset) -> Ruleset + Send + 'static,
    ) -> Result<(), StoreError> {
        let user_id = self.user_id.clone();
        self.write_and_publish(room_id, move |tx| put_ruleset(tx, &user_id, change))
            .await
    }

    /// Takes in a change of the account's default rules that the server
    /// accepted, which every room shows.
    pub(crate) async fn accept_account_ruleset(
        &self,
        change: impl FnOnce(Ruleset) -> Ruleset + Send + 'static,
    ) -> Result<(), StoreError> {
        let user_id = self.user_id.clone();
        self.write_and_publish_all(move |tx| put_ruleset(tx, &user_id, change))
            .await
    }
}

fn put_ruleset(
    tx: &mut ReplayableTx<'_>,
    user_id: &UserId,
    change: impl FnOnce(Ruleset) -> Ruleset,
) -> Result<(), StoreError> {
    let ruleset = change(AccountView::read(tx, user_id)?.ruleset.clone());
    let event_type = GlobalAccountDataEventType::PushRules;
    let event = json!({
        "type": event_type.to_string(),
        "content": { "global": ruleset },
    });
    // What `to_string` wrote always parses.
    match Raw::from_json_string(event.to_string()) {
        Ok(raw) => tx.put_account_data(&event_type, &raw),
        Err(_) => Ok(()),
    }
}

/// What the push rules say about an event of the room.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Verdict {
    pub(crate) notifies: bool,
    pub(crate) highlights: bool,
    pub(crate) sounds: bool,
}

/// Evaluates events against the rules as the room stands now, so that a
/// change of the rules or of the user's name in the room reaches events
/// stored earlier.
pub(crate) struct RoomPush<'a> {
    ruleset: &'a Ruleset,
    context: PushConditionRoomCtx,
}

impl Verdict {
    fn of(actions: &[Action]) -> Self {
        Self {
            notifies: actions.iter().any(Action::should_notify),
            highlights: actions.iter().any(Action::is_highlight),
            sounds: actions.iter().any(|action| action.sound().is_some()),
        }
    }

    /// What the rules said of an event before a redaction took its words,
    /// which is all that can be said of it from then on.
    pub(crate) fn kept_of(event: &StoredEvent) -> Option<Self> {
        let actions = event.push_actions.as_deref()?;
        let actions: Vec<Action> = serde_json::from_slice(actions).ok()?;
        Some(Self::of(&actions))
    }
}

impl<'a> RoomPush<'a> {
    pub(crate) fn of(
        tx: &ReadTx<'_>,
        room: &StoredRoom,
        account: &'a AccountView,
    ) -> Result<Self, StoreError> {
        let room_id = room.room_id.as_ref();
        let own_user = &account.user_id;
        // Counts leave out what came with the user's own member event unknown;
        // the rest of what is judged here matches the localpart then.
        let display_name = tx
            .member(room_id, own_user)?
            .and_then(|member| member.display_name)
            .unwrap_or_else(|| own_user.localpart().to_owned());
        let mut context = PushConditionRoomCtx::new(
            room_id.to_owned(),
            UInt::try_from(active_members(room)).unwrap_or(UInt::MAX),
            own_user.clone(),
            display_name,
        );
        context.power_levels = Some(state::power_levels(tx, room_id)?.into());
        Ok(Self {
            ruleset: &account.evaluated,
            context,
        })
    }

    pub(crate) fn verdict(&self, event: &Raw<AnySyncTimelineEvent>) -> Verdict {
        Verdict::of(&self.actions(event))
    }

    pub(crate) fn actions(&self, event: &Raw<AnySyncTimelineEvent>) -> Vec<Action> {
        // Without a thread subscription lookup nothing in the evaluation waits.
        self.ruleset
            .get_actions(event, &self.context)
            .now_or_never()
            .map(<[Action]>::to_vec)
            .unwrap_or_default()
    }
}

/// The mode in effect: the room's own rule, else the account's default for
/// rooms like it.
pub(crate) fn notification_mode(
    ruleset: &Ruleset,
    room_id: &RoomId,
    encrypted: bool,
    active_members: u64,
) -> RoomNotificationModeData {
    user_defined_mode(ruleset, room_id).unwrap_or_else(|| {
        let underride = match (encrypted, active_members == 2) {
            (true, true) => PredefinedUnderrideRuleId::EncryptedRoomOneToOne,
            (false, true) => PredefinedUnderrideRuleId::RoomOneToOne,
            (true, false) => PredefinedUnderrideRuleId::Encrypted,
            (false, false) => PredefinedUnderrideRuleId::Message,
        };
        let notifies = ruleset
            .get(RuleKind::Underride, underride.as_str())
            .is_some_and(|rule| rule.enabled() && rule.triggers_notification());
        if notifies {
            RoomNotificationModeData::AllMessages
        } else {
            RoomNotificationModeData::MentionsOnly
        }
    })
}

pub(crate) fn user_defined_mode(
    ruleset: &Ruleset,
    room_id: &RoomId,
) -> Option<RoomNotificationModeData> {
    let muted = ruleset.override_.iter().any(|rule| {
        rule.enabled
            && rule.conditions.iter().any(|condition| {
                matches!(condition, PushCondition::EventMatch(data)
                    if data.key == "room_id" && data.pattern == room_id.as_str())
            })
            && !rule.actions.iter().any(Action::should_notify)
    });
    if muted {
        return Some(RoomNotificationModeData::Mute);
    }
    let rule = ruleset.get(RuleKind::Room, room_id)?;
    Some(if rule.triggers_notification() {
        RoomNotificationModeData::AllMessages
    } else {
        RoomNotificationModeData::MentionsOnly
    })
}
