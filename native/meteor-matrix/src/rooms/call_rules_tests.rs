use super::*;
use futures_util::FutureExt;
use ruma::{
    RoomId, UInt,
    events::AnySyncTimelineEvent,
    events::room::power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent},
    owned_user_id,
    push::{PushConditionRoomCtx, Ruleset},
    room_version_rules::AuthorizationRules,
    serde::Raw,
};
use serde_json::json;

fn ids(ruleset: &Ruleset) -> Vec<&str> {
    ruleset
        .override_
        .iter()
        .map(|rule| rule.rule_id.as_str())
        .collect()
}

fn context(user_id: &UserId) -> PushConditionRoomCtx {
    let mut context = PushConditionRoomCtx::new(
        RoomId::parse("!room:localhost").unwrap_or_else(|error| panic!("{error}")),
        UInt::new_saturating(5),
        user_id.to_owned(),
        "Alice".to_owned(),
    );
    let content: RoomPowerLevelsEventContent =
        serde_json::from_value(json!({ "users": { "@bob:localhost": 50 } }))
            .unwrap_or_else(|error| panic!("{error}"));
    let levels = RoomPowerLevels::new(content.into(), &AuthorizationRules::V1, []);
    context.power_levels = Some(levels.into());
    context
}

fn notification(mentions: serde_json::Value) -> Raw<AnySyncTimelineEvent> {
    Raw::new(&json!({
        "type": RTC_NOTIFICATION,
        "event_id": "$ring",
        "sender": "@bob:localhost",
        "origin_server_ts": 1,
        "content": { "notification_type": "ring", "m.mentions": mentions },
    }))
    .unwrap_or_else(|error| panic!("{error}"))
    .cast_unchecked()
}

fn actions(
    ruleset: &Ruleset,
    user_id: &UserId,
    event: &Raw<AnySyncTimelineEvent>,
) -> serde_json::Value {
    let actions = ruleset
        .get_actions(event, &context(user_id))
        .now_or_never()
        .map(<[Action]>::to_vec)
        .unwrap_or_default();
    serde_json::to_value(actions).unwrap_or_else(|error| panic!("{error}"))
}

#[test]
fn the_call_rules_come_before_the_mentions_where_the_server_has_none() {
    let alice = owned_user_id!("@alice:localhost");

    let ruleset = with_call_rules(Ruleset::server_default(&alice), &alice);

    let ids = ids(&ruleset);
    let position = |id: &str| ids.iter().position(|known| *known == id);
    let (Some(for_me), Some(for_room), Some(mention)) = (
        position(INVITE_FOR_ME),
        position(INVITE_FOR_ROOM),
        position(".m.rule.is_user_mention"),
    ) else {
        panic!("{ids:?}");
    };
    assert!(for_me < for_room && for_room < mention, "{ids:?}");
    assert!(position(".m.rule.master") < Some(for_me), "{ids:?}");
}

#[test]
fn a_notification_mentioning_the_user_or_the_room_rings() {
    let alice = owned_user_id!("@alice:localhost");
    let ruleset = with_call_rules(Ruleset::server_default(&alice), &alice);
    let ringing = json!(["notify", { "set_tweak": "sound", "value": "ring" }]);

    let for_me = actions(
        &ruleset,
        &alice,
        &notification(json!({ "user_ids": ["@alice:localhost"] })),
    );
    let for_room = actions(&ruleset, &alice, &notification(json!({ "room": true })));
    let for_nobody = actions(&ruleset, &alice, &notification(json!({})));

    assert_eq!(for_me, ringing);
    assert_eq!(for_room, ringing);
    assert_eq!(for_nobody, json!([]));
}

#[test]
fn the_rules_of_a_server_that_has_them_stay_as_they_are() {
    let alice = owned_user_id!("@alice:localhost");
    let mut server = Ruleset::server_default(&alice);
    let mut own = rule(INVITE_FOR_ME, vec![is_notification()]);
    own.enabled = false;
    server.override_.insert(own);
    let before = ids(&server)
        .into_iter()
        .map(str::to_owned)
        .collect::<Vec<_>>();

    let ruleset = with_call_rules(server, &alice);

    assert_eq!(ids(&ruleset), before);
    assert!(
        !ruleset
            .override_
            .iter()
            .any(|rule| rule.rule_id == INVITE_FOR_ROOM)
    );
}
