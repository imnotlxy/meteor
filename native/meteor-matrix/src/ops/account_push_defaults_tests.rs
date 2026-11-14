use super::super::account_testing::{
    BOB, CAROL, account_data_arrives, answer, requests, server_error, session, signed_in,
};
use super::*;
use crate::runtime::testing::{App, member, new_room};
use DefaultNotificationModeData::{AllMessages, MentionsOnly, Mismatched};
use meteor_net::testing::Route;
use ruma::{owned_user_id, push::Ruleset};
use serde_json::{Value, json};

const GROUP: &str = "!group:localhost";

fn turn(account: &Account) -> Turn {
    notification_defaults_turn(account)
}

fn server_default() -> Ruleset {
    Ruleset::server_default(&owned_user_id!("@alice:localhost"))
}

fn with_actions(
    mut ruleset: Ruleset,
    rule_id: PredefinedUnderrideRuleId,
    actions: Vec<Action>,
) -> Ruleset {
    let set = ruleset.set_actions(RuleKind::Underride, rule_id.as_str(), actions);
    assert!(set.is_ok(), "{rule_id:?}");
    ruleset
}

fn with_enabled(mut ruleset: Ruleset, kind: RuleKind, rule_id: &str, enabled: bool) -> Ruleset {
    let set = ruleset.set_enabled(kind, rule_id, enabled);
    assert!(set.is_ok(), "{rule_id}");
    ruleset
}

fn actions_of(ruleset: &Ruleset, rule_id: &PredefinedUnderrideRuleId) -> Value {
    match ruleset.get(RuleKind::Underride, rule_id.as_str()) {
        Some(rule) => json!(rule.actions()),
        None => panic!("no rule {rule_id:?}"),
    }
}

fn changed_rules(changes: &[RuleChange]) -> Vec<String> {
    changes
        .iter()
        .map(|change| match change {
            RuleChange::Actions(_, rule_id, _) => format!("{rule_id} actions"),
            RuleChange::Enabled(_, rule_id, enabled) => format!("{rule_id} enabled={enabled}"),
        })
        .collect()
}

#[test]
fn the_server_defaults_notify_for_every_message_and_have_every_switch_on() {
    let defaults = defaults_of(&server_default());

    assert_eq!(
        defaults,
        NotificationDefaultsData {
            direct_chats: AllMessages,
            group_chats: AllMessages,
            room_mentions: Some(true),
            invites: Some(true),
            calls: Some(true),
        }
    );
}

#[test]
fn rules_that_do_not_notify_read_as_mentions_only_as_element_x_reads_them() {
    let silent = with_actions(
        server_default(),
        PredefinedUnderrideRuleId::Encrypted,
        vec![],
    );
    let silent = with_actions(silent, PredefinedUnderrideRuleId::Message, vec![]);
    let disabled = with_enabled(
        server_default(),
        RuleKind::Underride,
        PredefinedUnderrideRuleId::EncryptedRoomOneToOne.as_str(),
        false,
    );
    let disabled = with_enabled(
        disabled,
        RuleKind::Underride,
        PredefinedUnderrideRuleId::RoomOneToOne.as_str(),
        false,
    );

    assert_eq!(defaults_of(&silent).group_chats, MentionsOnly);
    assert_eq!(defaults_of(&silent).direct_chats, AllMessages);
    assert_eq!(defaults_of(&disabled).direct_chats, MentionsOnly);
}

#[test]
fn encrypted_and_unencrypted_rules_that_disagree_read_as_a_mismatch() {
    let encrypted_only = with_actions(
        server_default(),
        PredefinedUnderrideRuleId::Encrypted,
        vec![],
    );
    let direct_unencrypted_off = with_enabled(
        server_default(),
        RuleKind::Underride,
        PredefinedUnderrideRuleId::RoomOneToOne.as_str(),
        false,
    );

    assert_eq!(defaults_of(&encrypted_only).group_chats, Mismatched);
    assert_eq!(defaults_of(&encrypted_only).direct_chats, AllMessages);
    assert_eq!(
        defaults_of(&direct_unencrypted_off).direct_chats,
        Mismatched
    );
}

#[test]
fn every_mode_written_reads_back_as_it_from_any_start() {
    let starts = [
        server_default(),
        with_actions(
            server_default(),
            PredefinedUnderrideRuleId::Encrypted,
            vec![],
        ),
        with_enabled(
            server_default(),
            RuleKind::Underride,
            PredefinedUnderrideRuleId::RoomOneToOne.as_str(),
            false,
        ),
    ];
    for start in starts {
        for chats in [ChatKindData::Direct, ChatKindData::Group] {
            for (notify, mode) in [(true, AllMessages), (false, MentionsOnly)] {
                let changes = mode_changes(&start, chats, notify);
                let ruleset = applied(start.clone(), &changes);
                assert_eq!(mode_of(&ruleset, chats), mode, "{chats:?} {changes:?}");
            }
        }
    }
}

#[test]
fn mentions_only_empties_the_actions_of_both_rules_and_of_polls() {
    let changes = mode_changes(&server_default(), ChatKindData::Group, false);

    let ruleset = applied(server_default(), &changes);
    for rule_id in [
        PredefinedUnderrideRuleId::Encrypted,
        PredefinedUnderrideRuleId::Message,
        PredefinedUnderrideRuleId::PollStart,
    ] {
        assert_eq!(actions_of(&ruleset, &rule_id), json!([]), "{rule_id:?}");
    }
    let untouched = PredefinedUnderrideRuleId::RoomOneToOne;
    assert_eq!(
        actions_of(&ruleset, &untouched),
        actions_of(&server_default(), &untouched)
    );
}

#[test]
fn all_messages_writes_what_element_x_writes_and_enables_disabled_rules() {
    let start = with_enabled(
        with_actions(
            server_default(),
            PredefinedUnderrideRuleId::Encrypted,
            vec![],
        ),
        RuleKind::Underride,
        PredefinedUnderrideRuleId::Encrypted.as_str(),
        false,
    );

    let changes = mode_changes(&start, ChatKindData::Group, true);

    assert_eq!(
        changed_rules(&changes),
        [
            ".m.rule.encrypted actions",
            ".m.rule.encrypted enabled=true"
        ]
    );
    let ruleset = applied(start, &changes);
    assert_eq!(
        actions_of(&ruleset, &PredefinedUnderrideRuleId::Encrypted),
        json!(["notify", { "set_tweak": "sound", "value": "default" }])
    );
}

#[test]
fn a_rule_that_already_notifies_keeps_its_own_actions() {
    let start = with_actions(
        server_default(),
        PredefinedUnderrideRuleId::EncryptedRoomOneToOne,
        vec![],
    );
    let ring = Action::SetTweak(Tweak::Sound(SoundTweakValue::from("ring")));
    let start = with_actions(
        start,
        PredefinedUnderrideRuleId::RoomOneToOne,
        vec![Action::Notify, ring.clone()],
    );

    let changes = mode_changes(&start, ChatKindData::Direct, true);

    assert_eq!(
        changed_rules(&changes),
        [".m.rule.encrypted_room_one_to_one actions"]
    );
    let ruleset = applied(start, &changes);
    assert_eq!(
        actions_of(&ruleset, &PredefinedUnderrideRuleId::RoomOneToOne),
        json!([Action::Notify, ring])
    );
}

#[test]
fn a_mode_already_in_place_changes_nothing() {
    assert!(mode_changes(&server_default(), ChatKindData::Direct, true).is_empty());
}

#[test]
fn the_switches_name_their_rules() {
    let off = |switch| changed_rules(&switch_changes(&server_default(), switch, false));

    assert_eq!(
        off(NotificationSwitchData::RoomMentions),
        [".m.rule.is_room_mention enabled=false"]
    );
    assert_eq!(
        off(NotificationSwitchData::Invites),
        [".m.rule.invite_for_me enabled=false"]
    );
    assert_eq!(
        off(NotificationSwitchData::Calls),
        [".m.rule.call enabled=false"]
    );
    let on = switch_changes(&server_default(), NotificationSwitchData::Calls, true);
    assert!(on.is_empty());
}

#[test]
fn a_switch_turned_off_reads_back_as_off() {
    for switch in [
        NotificationSwitchData::RoomMentions,
        NotificationSwitchData::Invites,
        NotificationSwitchData::Calls,
    ] {
        let ruleset = applied(
            server_default(),
            &switch_changes(&server_default(), switch, false),
        );
        let defaults = defaults_of(&ruleset);
        let read = match switch {
            NotificationSwitchData::RoomMentions => defaults.room_mentions,
            NotificationSwitchData::Invites => defaults.invites,
            NotificationSwitchData::Calls => defaults.calls,
        };
        assert_eq!(read, Some(false), "{switch:?}");
    }
}

#[test]
fn the_defaults_use_camel_case_on_the_wire() -> Result<(), serde_json::Error> {
    let wire = serde_json::to_value(defaults_of(&server_default()))?;
    assert_eq!(
        wire,
        json!({
            "directChats": "allMessages",
            "groupChats": "allMessages",
            "roomMentions": true,
            "invites": true,
            "calls": true,
        })
    );
    assert_eq!(serde_json::to_value(Mismatched)?, json!("mismatched"));
    Ok(())
}

async fn in_group(app: &App) {
    let members = vec![
        member("@alice:localhost", "join", None),
        member(BOB, "join", None),
        member(CAROL, "join", None),
    ];
    app.sync_rooms(json!({ GROUP: new_room(members, false) }))
        .await;
}

fn group_mode_on_screen(account: &Account) -> Option<Value> {
    let snapshot = session(account).rooms.snapshot();
    let row = snapshot.rows.iter().find(|row| row.room_id == GROUP)?;
    let row: Value = serde_json::from_slice(&row.encoded).ok()?;
    Some(row["notificationMode"].clone())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_default_the_server_took_shows_in_rooms_and_settings_without_sync() -> Result<(), HubError>
{
    let (app, account) = signed_in("push_defaults_set").await;
    in_group(&app).await;
    assert_eq!(group_mode_on_screen(&account), Some(json!("allMessages")));
    for _ in 0..3 {
        answer(&app, "/pushrules/", Route::ok(json!({})));
    }

    set_default_notification_mode(&account, turn(&account), ChatKindData::Group, MentionsOnly)
        .await?;

    let bodies = requests(&app, "/pushrules/global/underride/.m.rule.message/actions");
    assert_eq!(bodies, [json!({ "actions": [] })]);
    let encrypted = requests(
        &app,
        "/pushrules/global/underride/.m.rule.encrypted/actions",
    );
    assert_eq!(encrypted.len(), 1);
    assert_eq!(group_mode_on_screen(&account), Some(json!("mentionsOnly")));
    let heard = app.heard.named("notification_defaults");
    assert_eq!(
        heard.last().map(|data| data["groupChats"].clone()),
        Some(json!("mentionsOnly"))
    );
    assert_eq!(
        notification_defaults(&account).await?.group_chats,
        MentionsOnly
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_default_the_server_refused_changes_nothing() -> Result<(), HubError> {
    let (app, account) = signed_in("push_defaults_refused").await;
    in_group(&app).await;
    answer(&app, "/pushrules/", server_error());

    let set =
        set_default_notification_mode(&account, turn(&account), ChatKindData::Group, MentionsOnly)
            .await;

    assert!(set.is_err());
    assert_eq!(group_mode_on_screen(&account), Some(json!("allMessages")));
    let heard = app.heard.named("notification_defaults");
    assert!(heard.iter().all(|data| data["groupChats"] == "allMessages"));
    Ok(())
}

/// The requests are no transaction: those the server took before one
/// failed stay taken, and the account shows them.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_write_failing_part_of_the_way_shows_what_the_server_took() -> Result<(), HubError> {
    let (app, account) = signed_in("push_defaults_part_way").await;
    in_group(&app).await;
    answer(&app, "/pushrules/", Route::ok(json!({})));
    answer(&app, "/pushrules/", server_error());

    let set =
        set_default_notification_mode(&account, turn(&account), ChatKindData::Group, MentionsOnly)
            .await;

    assert!(set.is_err());
    assert_eq!(
        notification_defaults(&account).await?.group_chats,
        Mismatched
    );
    let heard = app.heard.named("notification_defaults");
    assert_eq!(
        heard.last().map(|data| data["groupChats"].clone()),
        Some(json!("mismatched"))
    );
    assert_eq!(group_mode_on_screen(&account), Some(json!("allMessages")));

    answer(&app, "/pushrules/", Route::ok(json!({})));
    answer(&app, "/pushrules/", Route::ok(json!({})));
    set_default_notification_mode(&account, turn(&account), ChatKindData::Group, MentionsOnly)
        .await?;

    let sent = |rule: &str| requests(&app, &format!("/underride/{rule}/actions")).len();
    assert_eq!(sent(".m.rule.encrypted"), 1);
    assert_eq!(sent(".m.rule.message"), 2);
    assert_eq!(sent(PredefinedUnderrideRuleId::PollStart.as_str()), 1);
    assert_eq!(
        notification_defaults(&account).await?.group_chats,
        MentionsOnly
    );
    assert_eq!(group_mode_on_screen(&account), Some(json!("mentionsOnly")));
    Ok(())
}

/// A change the user made later is written later, even when its command
/// starts running first, and works from what the earlier one left.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_later_choice_is_the_one_written_last() -> Result<(), HubError> {
    let (app, account) = signed_in("push_defaults_order").await;
    in_group(&app).await;
    for _ in 0..6 {
        answer(&app, "/pushrules/", Route::ok(json!({})));
    }
    let first = turn(&account);
    let second = turn(&account);
    let held = app.server.requests.hold("/pushrules/");

    let later = tokio::spawn({
        let account = account.clone();
        async move {
            set_default_notification_mode(&account, second, ChatKindData::Group, AllMessages).await
        }
    });
    let earlier = tokio::spawn({
        let account = account.clone();
        async move {
            set_default_notification_mode(&account, first, ChatKindData::Group, MentionsOnly).await
        }
    });
    held.until_arrived().await;
    held.release();
    let joined = |result: Result<Result<(), HubError>, tokio::task::JoinError>| match result {
        Ok(set) => set,
        Err(error) => panic!("a write panicked: {error}"),
    };
    joined(earlier.await)?;
    joined(later.await)?;

    let notify = json!({ "actions": ["notify", { "set_tweak": "sound", "value": "default" }] });
    let message = requests(&app, "/underride/.m.rule.message/actions");
    assert_eq!(message, [json!({ "actions": [] }), notify]);
    assert_eq!(
        notification_defaults(&account).await?.group_chats,
        AllMessages
    );
    assert_eq!(group_mode_on_screen(&account), Some(json!("allMessages")));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mismatch_is_no_mode_to_set() {
    let (app, account) = signed_in("push_defaults_mismatch").await;

    let turn = turn(&account);
    let set = set_default_notification_mode(&account, turn, ChatKindData::Direct, Mismatched).await;

    assert_eq!(
        set.err().map(|error| error.code),
        Some(meteor_dto::ErrorCode::Invalid)
    );
    assert!(requests(&app, "/pushrules/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_switch_sends_only_what_it_changes() -> Result<(), HubError> {
    let (app, account) = signed_in("push_defaults_switch").await;
    answer(&app, "/pushrules/", Route::ok(json!({})));

    set_notification_switch(
        &account,
        turn(&account),
        NotificationSwitchData::Calls,
        false,
    )
    .await?;

    let bodies = requests(&app, "/pushrules/global/underride/.m.rule.call/enabled");
    assert_eq!(bodies, [json!({ "enabled": false })]);
    assert_eq!(notification_defaults(&account).await?.calls, Some(false));
    Ok(())
}

/// Another device, or Element, changing the rules shows in the settings.
#[tokio::test(crate = "crate::testing::scoped")]
async fn rules_changed_elsewhere_reach_the_settings() {
    let (app, _account) = signed_in("push_defaults_elsewhere").await;
    let mut ruleset = with_actions(server_default(), PredefinedUnderrideRuleId::Message, vec![]);
    ruleset = with_actions(ruleset, PredefinedUnderrideRuleId::Encrypted, vec![]);
    let event = json!({ "type": "m.push_rules", "content": { "global": ruleset } });

    account_data_arrives(&app, vec![event.clone()]).await;
    account_data_arrives(&app, vec![event]).await;

    let heard = app.heard.named("notification_defaults");
    assert_eq!(heard.len(), 1);
    assert_eq!(heard[0]["groupChats"], "mentionsOnly");
    assert_eq!(heard[0]["directChats"], "allMessages");
}

/// A server from before MSC3952 has only `.m.rule.roomnotif` for `@room`.
fn legacy_room_mention_rules() -> Ruleset {
    let mut ruleset = server_default();
    let modern = PredefinedOverrideRuleId::IsRoomMention.as_str();
    let legacy: ruma::push::ConditionalPushRule = ruma::push::ConditionalPushRuleInit {
        actions: vec![Action::Notify],
        default: true,
        enabled: true,
        rule_id: LEGACY_ROOM_MENTION.as_str().to_owned(),
        conditions: Vec::new(),
    }
    .into();
    ruleset.override_ = ruleset
        .override_
        .into_iter()
        .filter(|rule| rule.rule_id != modern)
        .chain([legacy])
        .collect();
    ruleset
}

#[test]
fn room_mentions_fall_back_to_the_legacy_rule() {
    let legacy = legacy_room_mention_rules();
    assert_eq!(defaults_of(&legacy).room_mentions, Some(true));

    let changes = switch_changes(&legacy, NotificationSwitchData::RoomMentions, false);

    assert_eq!(changed_rules(&changes), [".m.rule.roomnotif enabled=false"]);
    assert_eq!(
        defaults_of(&applied(legacy, &changes)).room_mentions,
        Some(false)
    );
}
