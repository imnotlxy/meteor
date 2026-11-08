//! The account's notification defaults: what direct and group chats notify
//! for when a room has no rule of its own, and the switches for `@room`,
//! invites and calls. They are the server's predefined push rules, read and
//! written exactly as Element X does, so that either client shows what the
//! other set.

use super::{
    Turn,
    account_data::ask,
    support::{session_of, store_failure},
};
use crate::accounts::{Account, AccountEvent};
use crate::runtime::Session;
use meteor_dto::{
    ChatKindData, DefaultNotificationModeData, HubError, NotificationDefaultsData,
    NotificationSwitchData,
};
use ruma::{
    api::client::push::{set_pushrule_actions, set_pushrule_enabled},
    push::{
        Action, PredefinedOverrideRuleId, PredefinedUnderrideRuleId, RuleKind, Ruleset,
        SoundTweakValue, Tweak,
    },
};

const DEFAULTS_FAILURE: &str = "Failed to update the notification defaults";

pub async fn notification_defaults(
    account: &Account,
) -> Result<NotificationDefaultsData, HubError> {
    let session = session_of(account)?;
    let ruleset = session.rooms.ruleset().await.map_err(store_failure)?;
    Ok(defaults_of(&ruleset))
}

/// Tells the account's user interface the defaults as they stand now, after
/// sync brought a change of the push rules.
pub(crate) async fn publish_notification_defaults(account: &Account, session: &Session) {
    if let Ok(ruleset) = session.rooms.ruleset().await {
        account.emit(AccountEvent::NotificationDefaults(defaults_of(&ruleset)));
    }
}

/// A place among the account's writes of its defaults, taken when the user
/// makes a change: a later change then always writes after an earlier one,
/// and works from what that left.
pub fn notification_defaults_turn(account: &Account) -> Turn {
    account.push_rule_writes().take_turn()
}

/// Writes the rules first and only then shows the change, so the settings
/// never show defaults the server did not accept.
pub async fn set_default_notification_mode(
    account: &Account,
    turn: Turn,
    chats: ChatKindData,
    mode: DefaultNotificationModeData,
) -> Result<(), HubError> {
    let notifies = match mode {
        DefaultNotificationModeData::AllMessages => true,
        DefaultNotificationModeData::MentionsOnly => false,
        DefaultNotificationModeData::Mismatched => {
            return Err(HubError::invalid("A mismatch is no mode to set"));
        }
    };
    run(account, turn, |ruleset| {
        mode_changes(ruleset, chats, notifies)
    })
    .await
}

pub async fn set_notification_switch(
    account: &Account,
    turn: Turn,
    switch: NotificationSwitchData,
    enabled: bool,
) -> Result<(), HubError> {
    run(account, turn, |ruleset| {
        switch_changes(ruleset, switch, enabled)
    })
    .await
}

/// Works out the requests only once the writes issued before are done, from
/// the rules as they left them.
async fn run(
    account: &Account,
    turn: Turn,
    changes_of: impl FnOnce(&Ruleset) -> Vec<RuleChange>,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    turn.wait().await;
    let ruleset = session.rooms.ruleset().await.map_err(store_failure)?;
    let changes = changes_of(&ruleset);
    if changes.is_empty() {
        return Ok(());
    }
    let written = write(account, &session, changes).await;
    publish_notification_defaults(account, &session).await;
    written
}

/// Takes in each request the server accepted before sending the next, so
/// that a failure part of the way leaves the account showing what the server
/// has: the requests are no transaction.
async fn write(
    account: &Account,
    session: &Session,
    changes: Vec<RuleChange>,
) -> Result<(), HubError> {
    for change in changes {
        match change.clone() {
            RuleChange::Actions(kind, rule_id, actions) => {
                let request = set_pushrule_actions::v3::Request::new(kind, rule_id, actions);
                ask(account, session, request, DEFAULTS_FAILURE).await?;
            }
            RuleChange::Enabled(kind, rule_id, enabled) => {
                let request = set_pushrule_enabled::v3::Request::new(kind, rule_id, enabled);
                ask(account, session, request, DEFAULTS_FAILURE).await?;
            }
        }
        session
            .rooms
            .accept_account_ruleset(move |ruleset| applied(ruleset, &[change]))
            .await
            .map_err(store_failure)?;
    }
    Ok(())
}

/// One request to the server's push rules.
#[derive(Clone, Debug)]
enum RuleChange {
    Actions(RuleKind, String, Vec<Action>),
    Enabled(RuleKind, String, bool),
}

fn applied(mut ruleset: Ruleset, changes: &[RuleChange]) -> Ruleset {
    for change in changes {
        // Sync may have taken the rule away meanwhile, which leaves nothing
        // to change.
        let _ = match change.clone() {
            RuleChange::Actions(kind, rule_id, actions) => {
                ruleset.set_actions(kind, rule_id, actions)
            }
            RuleChange::Enabled(kind, rule_id, enabled) => {
                ruleset.set_enabled(kind, rule_id, enabled)
            }
        };
    }
    ruleset
}

/// The rules of a kind of chat: the encrypted chats' first, as Element X
/// lists them.
fn chat_rules(chats: ChatKindData) -> [PredefinedUnderrideRuleId; 2] {
    match chats {
        ChatKindData::Direct => [
            PredefinedUnderrideRuleId::EncryptedRoomOneToOne,
            PredefinedUnderrideRuleId::RoomOneToOne,
        ],
        ChatKindData::Group => [
            PredefinedUnderrideRuleId::Encrypted,
            PredefinedUnderrideRuleId::Message,
        ],
    }
}

/// Element X sets the polls of a kind of chat along with its messages.
fn poll_rule(chats: ChatKindData) -> PredefinedUnderrideRuleId {
    match chats {
        ChatKindData::Direct => PredefinedUnderrideRuleId::PollStartOneToOne,
        ChatKindData::Group => PredefinedUnderrideRuleId::PollStart,
    }
}

/// Element X's reading: a rule notifies if it is enabled and says to.
fn notifies(ruleset: &Ruleset, rule_id: &PredefinedUnderrideRuleId) -> bool {
    ruleset
        .get(RuleKind::Underride, rule_id.as_str())
        .is_some_and(|rule| rule.enabled() && rule.triggers_notification())
}

fn mode_of(ruleset: &Ruleset, chats: ChatKindData) -> DefaultNotificationModeData {
    let [encrypted, unencrypted] = chat_rules(chats);
    match (
        notifies(ruleset, &encrypted),
        notifies(ruleset, &unencrypted),
    ) {
        (true, true) => DefaultNotificationModeData::AllMessages,
        (false, false) => DefaultNotificationModeData::MentionsOnly,
        _ => DefaultNotificationModeData::Mismatched,
    }
}

fn enabled(ruleset: &Ruleset, kind: RuleKind, rule_id: &str) -> Option<bool> {
    ruleset.get(kind, rule_id).map(|rule| rule.enabled())
}

/// Servers from before MSC3952 have only the legacy rule for `@room`.
#[allow(deprecated)]
const LEGACY_ROOM_MENTION: PredefinedOverrideRuleId = PredefinedOverrideRuleId::RoomNotif;

fn room_mentions(ruleset: &Ruleset) -> Option<bool> {
    let modern = PredefinedOverrideRuleId::IsRoomMention;
    if let Some(enabled) = enabled(ruleset, RuleKind::Override, modern.as_str()) {
        return Some(enabled);
    }
    ruleset
        .get(RuleKind::Override, LEGACY_ROOM_MENTION.as_str())
        .map(|rule| rule.enabled() && rule.triggers_notification())
}

fn defaults_of(ruleset: &Ruleset) -> NotificationDefaultsData {
    NotificationDefaultsData {
        direct_chats: mode_of(ruleset, ChatKindData::Direct),
        group_chats: mode_of(ruleset, ChatKindData::Group),
        room_mentions: room_mentions(ruleset),
        invites: enabled(
            ruleset,
            RuleKind::Override,
            PredefinedOverrideRuleId::InviteForMe.as_str(),
        ),
        calls: enabled(
            ruleset,
            RuleKind::Underride,
            PredefinedUnderrideRuleId::Call.as_str(),
        ),
    }
}

/// What Element X writes for a mode. A rule that already reads as the mode is
/// left as it is, which keeps the sound of the rules that have one.
fn mode_changes(ruleset: &Ruleset, chats: ChatKindData, notify: bool) -> Vec<RuleChange> {
    let actions = if notify {
        vec![
            Action::Notify,
            Action::SetTweak(Tweak::Sound(SoundTweakValue::Default)),
        ]
    } else {
        Vec::new()
    };
    let [encrypted, unencrypted] = chat_rules(chats);
    let poll = poll_rule(chats);
    let mut changes = Vec::new();
    for rule_id in [encrypted, unencrypted, poll.clone()] {
        let Some(rule) = ruleset.get(RuleKind::Underride, rule_id.as_str()) else {
            // A missing rule reads as mentions only. Polls are unstable and
            // missing on many servers; a missing rule for messages the
            // server rejects as unknown, which then shows.
            if notify && rule_id != poll {
                changes.push(RuleChange::Actions(
                    RuleKind::Underride,
                    rule_id.to_string(),
                    actions.clone(),
                ));
            }
            continue;
        };
        if notifies(ruleset, &rule_id) == notify {
            continue;
        }
        changes.push(RuleChange::Actions(
            RuleKind::Underride,
            rule_id.to_string(),
            actions.clone(),
        ));
        if !rule.enabled() {
            changes.push(RuleChange::Enabled(
                RuleKind::Underride,
                rule_id.to_string(),
                true,
            ));
        }
    }
    changes
}

/// The rules a switch turns on or off; `@room` also has its legacy rule
/// follow, as Element X does.
fn switch_changes(
    ruleset: &Ruleset,
    switch: NotificationSwitchData,
    enabled: bool,
) -> Vec<RuleChange> {
    let rules: Vec<(RuleKind, &str)> = match switch {
        NotificationSwitchData::RoomMentions => vec![
            (
                RuleKind::Override,
                PredefinedOverrideRuleId::IsRoomMention.as_str(),
            ),
            (RuleKind::Override, LEGACY_ROOM_MENTION.as_str()),
        ],
        NotificationSwitchData::Invites => vec![(
            RuleKind::Override,
            PredefinedOverrideRuleId::InviteForMe.as_str(),
        )],
        NotificationSwitchData::Calls => vec![(
            RuleKind::Underride,
            PredefinedUnderrideRuleId::Call.as_str(),
        )],
    };
    rules
        .into_iter()
        .filter(|(kind, rule_id)| {
            ruleset
                .get(kind.clone(), rule_id)
                .is_some_and(|rule| rule.enabled() != enabled)
        })
        .map(|(kind, rule_id)| RuleChange::Enabled(kind, rule_id.to_owned(), enabled))
        .collect()
}

#[cfg(test)]
#[path = "account_push_defaults_tests.rs"]
mod tests;
