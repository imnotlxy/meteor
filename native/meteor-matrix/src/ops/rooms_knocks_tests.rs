use super::*;
use crate::crypto::test_server::ALICE;
use crate::runtime::testing::{App, member, new_room, state_event};
use meteor_dto::ErrorCode;
use meteor_net::testing::Route;
use ruma::{
    events::room::power_levels::RoomPowerLevelsEventContent, owned_user_id,
    room_version_rules::AuthorizationRules,
};
use serde_json::{Value, json};

const ROOM: &str = "!room:localhost";
const BOB: &str = "@bob:localhost";
const CAROL: &str = "@carol:localhost";

fn power_levels(overrides: Value) -> RoomPowerLevels {
    let mut content = json!({
        "users": { "@admin:x": 100, "@mod:x": 50, "@high_knocker:x": 60 },
    });
    if let (Some(content), Some(overrides)) = (content.as_object_mut(), overrides.as_object()) {
        content.extend(overrides.clone());
    }
    let content = match serde_json::from_value::<RoomPowerLevelsEventContent>(content) {
        Ok(content) => content,
        Err(error) => panic!("invalid power levels: {error}"),
    };
    RoomPowerLevels::new(content.into(), &AuthorizationRules::V1, [])
}

fn accept_only() -> KnockActions {
    KnockActions {
        can_accept: true,
        ..KnockActions::default()
    }
}

#[test]
fn answering_follows_the_invite_kick_and_ban_levels() {
    let levels = power_levels(json!({}));
    let admin = owned_user_id!("@admin:x");
    let moderator = owned_user_id!("@mod:x");
    let member = owned_user_id!("@member:x");
    let knocker = owned_user_id!("@knocker:x");
    let all = KnockActions {
        can_accept: true,
        can_decline: true,
        can_ban: true,
    };

    assert_eq!(knock_actions(&levels, &admin, &knocker), all);
    assert_eq!(knock_actions(&levels, &moderator, &knocker), all);
    assert_eq!(knock_actions(&levels, &member, &knocker), accept_only());
}

#[test]
fn only_a_higher_level_may_decline_or_ban() {
    let levels = power_levels(json!({}));
    let moderator = owned_user_id!("@mod:x");
    let high_knocker = owned_user_id!("@high_knocker:x");

    assert_eq!(
        knock_actions(&levels, &moderator, &high_knocker),
        accept_only()
    );
}

#[test]
fn raised_thresholds_hide_the_actions() {
    let levels = power_levels(json!({ "invite": 50, "kick": 75, "ban": 100 }));
    let moderator = owned_user_id!("@mod:x");
    let member = owned_user_id!("@member:x");
    let knocker = owned_user_id!("@knocker:x");

    assert_eq!(knock_actions(&levels, &moderator, &knocker), accept_only());
    assert_eq!(
        knock_actions(&levels, &member, &knocker),
        KnockActions::default()
    );
    assert!(may_answer_knocks(&levels, &moderator));
    assert!(!may_answer_knocks(&levels, &member));
}

#[test]
fn nobody_answers_their_own_request() {
    let levels = power_levels(json!({}));
    let admin = owned_user_id!("@admin:x");

    assert_eq!(
        knock_actions(&levels, &admin, &admin),
        KnockActions::default()
    );
}

fn request(user_id: &str, timestamp_millis: Option<u64>) -> KnockRequestData {
    KnockRequestData {
        event_id: format!("$knock-{user_id}"),
        user_id: user_id.to_owned(),
        display_name: None,
        avatar_url: None,
        reason: None,
        timestamp_millis,
        is_seen: false,
        can_accept: true,
        can_decline: true,
        can_ban: true,
    }
}

#[test]
fn requests_are_listed_newest_first() {
    let mut requests = vec![
        request("@a:x", Some(1)),
        request("@c:x", None),
        request("@b:x", Some(3)),
        request("@d:x", Some(3)),
    ];

    sort_newest_first(&mut requests);

    let order: Vec<&str> = requests.iter().map(|r| r.user_id.as_str()).collect();
    assert_eq!(order, ["@b:x", "@d:x", "@a:x", "@c:x"]);
}

fn knock(user: &str, reason: Option<&str>, at: u64) -> Value {
    let mut content = json!({ "membership": "knock", "displayname": "Asker" });
    if let Some(reason) = reason {
        content["reason"] = json!(reason);
    }
    let mut event = state_event("m.room.member", user, content);
    event["sender"] = json!(user);
    event["origin_server_ts"] = json!(at);
    event
}

fn rule(join_rule: &str) -> Value {
    state_event("m.room.join_rules", "", json!({ "join_rule": join_rule }))
}

fn levels(own: i64) -> Value {
    let content = json!({ "users": { ALICE: own }, "invite": 50, "kick": 50, "ban": 75 });
    state_event("m.room.power_levels", "", content)
}

/// Alice in `ROOM`, on a server that has the same members as the room.
async fn room_with(test: &str, state: Vec<Value>) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let mut members = vec![member(ALICE, "join", None)];
    let knocks = state
        .iter()
        .filter(|event| event["type"] == "m.room.member");
    members.extend(knocks.cloned());
    app.server.state().members.insert(ROOM.to_owned(), members);
    let mut required = vec![member(ALICE, "join", None)];
    required.extend(state);
    app.sync_rooms(json!({ ROOM: new_room(required, false) }))
        .await;
    (app, account)
}

async fn listed(account: &Arc<Account>) -> Vec<KnockRequestData> {
    match room_knock_requests(account, ROOM).await {
        Ok(requests) => requests.requests,
        Err(error) => panic!("{error:?}"),
    }
}

fn requests(app: &App, text: &str) -> Vec<(String, Value)> {
    let state = app.server.state();
    let matching = state.requests.iter();
    matching
        .filter(|(line, _)| line.contains(text))
        .cloned()
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_moderator_sees_the_requests_of_a_knock_room() {
    let (_app, account) = room_with(
        "a_moderator_sees_the_requests_of_a_knock_room",
        vec![
            rule("knock"),
            levels(50),
            knock(BOB, Some("  "), 1),
            knock(CAROL, Some("hello"), 2),
        ],
    )
    .await;

    let requests = listed(&account).await;

    let users: Vec<&str> = requests.iter().map(|r| r.user_id.as_str()).collect();
    assert_eq!(users, [CAROL, BOB]);
    assert_eq!(requests[0].reason.as_deref(), Some("hello"));
    assert_eq!(requests[1].reason, None, "a blank reason says nothing");
    assert_eq!(requests[0].display_name.as_deref(), Some("Asker"));
    assert!(requests[0].can_accept);
    assert!(requests[0].can_decline);
    assert!(!requests[0].can_ban);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_knock_rules_are_followed() {
    let restricted = state_event(
        "m.room.join_rules",
        "",
        json!({
            "join_rule": "knock_restricted",
            "allow": [{ "type": "m.room_membership", "room_id": "!space:localhost" }],
        }),
    );
    let (_app, account) = room_with(
        "only_knock_rules_are_followed",
        vec![restricted, levels(50), knock(BOB, None, 1)],
    )
    .await;
    assert_eq!(listed(&account).await.len(), 1);

    let (_app, account) = room_with(
        "only_knock_rules_are_followed_not_public",
        vec![rule("public"), levels(50), knock(BOB, None, 1)],
    )
    .await;
    assert!(listed(&account).await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_sync_left_out_is_found_among_the_members() {
    let (app, account) = room_with(
        "a_request_sync_left_out_is_found_among_the_members",
        vec![rule("knock"), levels(50)],
    )
    .await;
    let known_to_the_server = knock(BOB, None, 1);
    let members = app.server.state().members.remove(ROOM);
    let mut members = members.unwrap_or_default();
    members.push(known_to_the_server);
    app.server.state().members.insert(ROOM.to_owned(), members);

    let requests = listed(&account).await;

    let users: Vec<&str> = requests.iter().map(|r| r.user_id.as_str()).collect();
    assert_eq!(users, [BOB]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn someone_who_cannot_answer_loads_no_members_for_it() {
    let (app, account) = room_with(
        "someone_who_cannot_answer_loads_no_members_for_it",
        vec![rule("knock"), levels(0), knock(BOB, None, 1)],
    )
    .await;

    assert!(listed(&account).await.is_empty());

    assert!(requests(&app, "/members").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn accepting_invites_the_one_who_asked() {
    let (app, account) = room_with(
        "accepting_invites_the_one_who_asked",
        vec![rule("knock"), levels(50), knock(BOB, None, 1)],
    )
    .await;
    listed(&account).await;

    let accepted = accept_knock_request(&account, ROOM, BOB).await;

    assert_eq!(accepted, Ok(()));
    assert_eq!(requests(&app, "/invite")[0].1["user_id"], BOB);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_no_longer_pending_is_not_answered() {
    let (app, account) = room_with(
        "a_request_no_longer_pending_is_not_answered",
        vec![rule("knock"), levels(50)],
    )
    .await;

    let accepted = accept_knock_request(&account, ROOM, BOB).await;

    assert_eq!(
        accepted.map_err(|error| error.code),
        Err(ErrorCode::NotFound)
    );
    assert!(requests(&app, "/invite").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn declining_kicks_with_the_trimmed_reason_and_banning_bans() {
    let (app, account) = room_with(
        "declining_kicks_with_the_trimmed_reason_and_banning_bans",
        vec![
            rule("knock"),
            levels(100),
            knock(BOB, None, 1),
            knock(CAROL, None, 2),
        ],
    )
    .await;

    let declined = decline_knock_request(&account, ROOM, BOB, Some(" no ".to_owned()), false).await;
    let banned = decline_knock_request(&account, ROOM, CAROL, None, true).await;

    assert_eq!(declined, Ok(()));
    assert_eq!(banned, Ok(()));
    assert_eq!(
        requests(&app, "/kick")[0].1,
        json!({ "user_id": BOB, "reason": "no" })
    );
    assert_eq!(requests(&app, "/ban")[0].1, json!({ "user_id": CAROL }));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_the_level_does_not_allow_is_not_sent() {
    let (app, account) = room_with(
        "what_the_level_does_not_allow_is_not_sent",
        vec![rule("knock"), levels(50), knock(BOB, None, 1)],
    )
    .await;

    let banned = decline_knock_request(&account, ROOM, BOB, None, true).await;

    assert_eq!(
        banned.map_err(|error| error.code),
        Err(ErrorCode::Forbidden)
    );
    assert!(requests(&app, "/ban").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_answer_is_reported() {
    let (app, account) = room_with(
        "a_refused_answer_is_reported",
        vec![rule("knock"), levels(50), knock(BOB, None, 1)],
    )
    .await;
    let refused = json!({ "errcode": "M_FORBIDDEN", "error": "no" });
    let route = Route::with_status("403 Forbidden", refused);
    app.server.state().failures.push(("/invite", route));

    let accepted = accept_knock_request(&account, ROOM, BOB).await;

    assert_eq!(
        accepted.map_err(|error| error.code),
        Err(ErrorCode::Forbidden)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_seen_stays_seen_until_the_user_asks_again() {
    let (app, account) = room_with(
        "a_request_seen_stays_seen_until_the_user_asks_again",
        vec![rule("knock"), levels(50), knock(BOB, None, 1)],
    )
    .await;
    assert!(!listed(&account).await[0].is_seen);

    let marked = mark_knock_requests_seen(&account, ROOM, &[BOB.to_owned()]).await;

    assert_eq!(marked, Ok(()));
    assert!(listed(&account).await[0].is_seen);
    let told = app.heard.named("knock_requests");
    assert_eq!(told.len(), 1, "{told:?}");
    assert_eq!(told[0]["requests"][0]["isSeen"], true);

    let again = knock(BOB, Some("please"), 5);
    let update = json!({ "required_state": [again], "timeline": [] });
    app.sync_rooms(json!({ ROOM: update })).await;

    assert!(!listed(&account).await[0].is_seen);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_rooms_someone_asked_about_are_told_of() {
    let (app, _account) = room_with(
        "only_rooms_someone_asked_about_are_told_of",
        vec![rule("knock"), levels(50)],
    )
    .await;
    let update = json!({ "required_state": [knock(BOB, None, 1)], "timeline": [] });

    app.sync_rooms(json!({ ROOM: update })).await;
    app.heard.until_idle().await;

    assert!(app.heard.named("knock_requests").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_request_reaches_whoever_asked() {
    let (app, account) = room_with(
        "a_new_request_reaches_whoever_asked",
        vec![rule("knock"), levels(50)],
    )
    .await;
    assert!(listed(&account).await.is_empty());
    let update = json!({ "required_state": [knock(BOB, None, 1)], "timeline": [] });

    app.sync_rooms(json!({ ROOM: update })).await;

    app.heard
        .until(|heard| heard.iter().any(|heard| heard.name == "knock_requests"))
        .await;
    assert_eq!(
        app.heard.named("knock_requests")[0]["requests"][0]["userId"],
        BOB
    );
}
