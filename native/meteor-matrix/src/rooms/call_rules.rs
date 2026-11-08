//! The push rules that ring the user into calls (MSC4075), for servers that
//! don't have them yet: Synapse has them as server defaults only with the
//! MSC enabled, and other servers not at all. They only take part in what
//! this device evaluates; what the server evaluates for pushes and counts
//! stays with the server's rules.

use ruma::{
    UserId,
    power_levels::NotificationPowerLevelsKey,
    push::{
        Action, ConditionalPushRule, ConditionalPushRuleInit, EventPropertyContainsConditionData,
        EventPropertyIsConditionData, PredefinedOverrideRuleId, PushCondition,
        SenderNotificationPermissionConditionData, SoundTweakValue, Tweak,
    },
};

use crate::rtc::RTC_NOTIFICATION;

/// The IDs Synapse gives the rules.
pub(crate) const INVITE_FOR_ME: &str = ".org.matrix.msc4075.rule.rtc.invite_for_me";
pub(crate) const INVITE_FOR_ROOM: &str = ".org.matrix.msc4075.rule.rtc.invite_for_room";

/// The rules that come before mentions, so that a notification mentioning
/// the user rings rather than merely highlights.
const BEFORE: [PredefinedOverrideRuleId; 2] = [
    PredefinedOverrideRuleId::IsUserMention,
    PredefinedOverrideRuleId::IsRoomMention,
];

fn ringing() -> Vec<Action> {
    vec![
        Action::Notify,
        Action::SetTweak(Tweak::Sound(SoundTweakValue::from("ring"))),
    ]
}

fn is_notification() -> PushCondition {
    PushCondition::EventPropertyIs(EventPropertyIsConditionData::new(
        "type".to_owned(),
        RTC_NOTIFICATION.into(),
    ))
}

fn rule(rule_id: &str, conditions: Vec<PushCondition>) -> ConditionalPushRule {
    ConditionalPushRuleInit {
        actions: ringing(),
        default: true,
        enabled: true,
        rule_id: rule_id.to_owned(),
        conditions,
    }
    .into()
}

/// `ruleset` with the call rules Synapse has, where the server gave none of
/// them. The user's own choices win as they do over every server default.
pub(crate) fn with_call_rules(
    mut ruleset: ruma::push::Ruleset,
    user_id: &UserId,
) -> ruma::push::Ruleset {
    let has = |rule_id: &str| ruleset.override_.iter().any(|rule| rule.rule_id == rule_id);
    if has(INVITE_FOR_ME) || has(INVITE_FOR_ROOM) {
        return ruleset;
    }
    let for_me = rule(
        INVITE_FOR_ME,
        vec![
            is_notification(),
            PushCondition::EventPropertyContains(EventPropertyContainsConditionData::new(
                r"content.m\.mentions.user_ids".to_owned(),
                user_id.as_str().into(),
            )),
        ],
    );
    let for_room = rule(
        INVITE_FOR_ROOM,
        vec![
            is_notification(),
            PushCondition::EventPropertyIs(EventPropertyIsConditionData::new(
                r"content.m\.mentions.room".to_owned(),
                true.into(),
            )),
            PushCondition::SenderNotificationPermission(
                SenderNotificationPermissionConditionData::new(NotificationPowerLevelsKey::Room),
            ),
        ],
    );
    let mut rules: Vec<ConditionalPushRule> = ruleset.override_.into_iter().collect();
    let at = rules
        .iter()
        .position(|rule| BEFORE.iter().any(|before| rule.rule_id == before.as_str()))
        .unwrap_or(rules.len());
    rules.splice(at..at, [for_me, for_room]);
    ruleset.override_ = rules.into_iter().collect();
    ruleset
}

#[cfg(test)]
#[path = "call_rules_tests.rs"]
mod tests;
