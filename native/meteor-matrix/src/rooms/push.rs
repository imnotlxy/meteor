//! Push rule evaluation for one room, and the room's notification mode.

use super::{account::AccountView, row::active_members, state};
use futures_util::FutureExt;
use meteor_dto::RoomNotificationModeData;
use meteor_store::{ReadTx, RoomRow as StoredRoom, StoreError};
use ruma::{
    RoomId, UInt,
    events::AnySyncTimelineEvent,
    push::{
        Action, PredefinedUnderrideRuleId, PushCondition, PushConditionRoomCtx, RuleKind, Ruleset,
    },
    serde::Raw,
};

/// What the push rules say about an event of the room.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Verdict {
    pub(crate) notifies: bool,
    pub(crate) highlights: bool,
}

/// Evaluates events against the rules as the room stands now, so that a
/// change of the rules or of the user's name in the room reaches events
/// stored earlier.
pub(crate) struct RoomPush<'a> {
    ruleset: &'a Ruleset,
    context: PushConditionRoomCtx,
}

impl<'a> RoomPush<'a> {
    pub(crate) fn of(
        tx: &ReadTx<'_>,
        room: &StoredRoom,
        account: &'a AccountView,
    ) -> Result<Self, StoreError> {
        let room_id = room.room_id.as_ref();
        let own_user = &account.user_id;
        // Servers that leave out the user's own member event must not cost
        // the room its mentions, which the localpart still matches.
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
            ruleset: &account.ruleset,
            context,
        })
    }

    pub(crate) fn verdict(&self, event: &Raw<AnySyncTimelineEvent>) -> Verdict {
        // Without a thread subscription lookup nothing in the evaluation waits.
        let Some(actions) = self
            .ruleset
            .get_actions(event, &self.context)
            .now_or_never()
        else {
            return Verdict::default();
        };
        Verdict {
            notifies: actions.iter().any(Action::should_notify),
            highlights: actions.iter().any(Action::is_highlight),
        }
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

fn user_defined_mode(ruleset: &Ruleset, room_id: &RoomId) -> Option<RoomNotificationModeData> {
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
