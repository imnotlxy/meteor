use super::{
    MemberActions, ban_room_member, kick_room_member, member_actions, members_changed,
    message_senders, room_member_profiles, room_members, unban_room_member,
};
use crate::accounts::Account;
use crate::crypto::test_server::ALICE;
use crate::error::{OpError, OpResult};
use crate::ops::{
    room_power_level_settings, set_room_member_power_level, set_room_power_level_threshold,
};
use crate::runtime::testing::{App, member, new_room, state_event};
use futures_util::poll;
use meteor_dto::{ErrorCode, PowerLevelActionData as Action, RoomMemberData, RoomMembersData};
use meteor_net::testing::Route;
use ruma::{
    UserId,
    events::room::{
        member::MembershipState,
        power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent},
    },
    owned_user_id, room_id,
    room_version_rules::AuthorizationRules,
};
use serde_json::{Value, json};
use std::{pin::pin, sync::Arc};

const ROOM: &str = "!room:localhost";
const ADMIN: &str = "@admin:localhost";
const MODERATOR: &str = "@moderator:localhost";
const MEMBER: &str = "@member:localhost";
const SPAMMER: &str = "@spammer:localhost";
const LEVELS: &str = "state/m.room.power_levels";

fn levels(own_level: i64) -> Value {
    json!({
        "users": { ALICE: own_level, ADMIN: 100, MODERATOR: 50 },
        "events": { "m.room.name": 50 },
        "org.example.unknown": "kept",
    })
}

fn members() -> Vec<Value> {
    vec![
        member(ALICE, "join", Some("Alice")),
        member(ADMIN, "join", Some("Admin")),
        member(MODERATOR, "join", Some("Moderator")),
        member(MEMBER, "join", None),
        member(SPAMMER, "ban", None),
    ]
}

async fn moderation_room(test: &str, own_level: i64) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    app.server
        .state()
        .members
        .insert(ROOM.to_owned(), members());
    let mut entry = new_room(members(), false);
    push_state(
        &mut entry,
        state_event("m.room.power_levels", "", levels(own_level)),
    );
    app.sync_rooms(json!({ ROOM: entry })).await;
    (app, account)
}

fn push_state(entry: &mut Value, event: Value) {
    match entry["required_state"].as_array_mut() {
        Some(state) => state.push(event),
        None => panic!("the room has no state"),
    }
}

fn answer(app: &App, text: &'static str, route: Route) {
    app.server.state().failures.push((text, route));
}

fn server_levels(app: &App, content: Value) {
    answer(app, LEVELS, Route::ok(content));
}

fn writes(app: &App) -> Vec<String> {
    let state = app.server.state();
    let lines = state.requests.iter().map(|(line, _)| line.clone());
    let writing = lines.filter(|line| !line.starts_with("GET") && line.contains("/rooms/"));
    writing.collect()
}

fn body_of(app: &App, text: &str) -> Value {
    let state = app.server.state();
    let mut sent = state
        .requests
        .iter()
        .filter(|(line, _)| line.contains(text) && !line.starts_with("GET"));
    match sent.next_back() {
        Some((_, body)) => body.clone(),
        None => panic!("nothing went to {text}"),
    }
}

fn refused<T>(result: Result<T, OpError>) -> OpError {
    match result {
        Ok(_) => panic!("the action should have failed"),
        Err(error) => error,
    }
}

fn find<'a>(members: &'a [RoomMemberData], user_id: &str) -> &'a RoomMemberData {
    match members.iter().find(|member| member.user_id == user_id) {
        Some(member) => member,
        None => panic!("{user_id} is missing"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_member_list_carries_each_members_actions() {
    let (app, account) = moderation_room("member_actions", 75).await;
    let Ok(data) = room_members(&account, ROOM).await else {
        panic!("the members should load");
    };
    assert!(data.can_change_power_levels);
    assert_eq!(data.max_grantable_power_level, Some(75));
    assert_eq!(data.default_power_level, 0);

    let own = find(&data.members, ALICE);
    assert!(own.is_current_user);
    assert_eq!(own.power_level, Some(75));
    assert!(own.can_change_power_level && !own.can_kick && !own.can_ban);

    let admin = find(&data.members, ADMIN);
    assert!(!admin.can_kick && !admin.can_ban && !admin.can_change_power_level);

    let moderator = find(&data.members, MODERATOR);
    assert_eq!(moderator.power_level, Some(50));
    assert!(moderator.can_kick && moderator.can_ban && moderator.can_change_power_level);

    let spammer = find(&data.members, SPAMMER);
    assert!(spammer.can_unban && !spammer.can_ban);
    drop(app);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_room_notification_level_decides_who_may_mention_the_room() {
    let can_notify_room = |data: OpResult<RoomMembersData>| match data {
        Ok(data) => data.can_notify_room,
        Err(error) => panic!("{error:?}"),
    };
    let (_app, account) = moderation_room("room_mention_default_level", 49).await;
    assert!(!can_notify_room(room_members(&account, ROOM).await));
    let (app, account) = moderation_room("room_mention_level", 50).await;
    assert!(can_notify_room(room_members(&account, ROOM).await));

    let mut raised = levels(50);
    raised["notifications"] = json!({ "room": 51 });
    let raised = state_event("m.room.power_levels", "", raised);
    app.sync_rooms(json!({ ROOM: { "required_state": [raised] } }))
        .await;
    assert!(!can_notify_room(room_members(&account, ROOM).await));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_list_puts_the_user_first_then_goes_by_role_membership_and_name() {
    let (_app, account) = moderation_room("member_order", 0).await;
    let Ok(data) = room_members(&account, ROOM).await else {
        panic!("the members should load");
    };
    let order: Vec<_> = data.members.iter().map(|m| m.user_id.as_str()).collect();
    assert_eq!(order, [ALICE, ADMIN, MODERATOR, MEMBER, SPAMMER]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_without_a_name_goes_by_the_localpart() {
    let (_app, account) = moderation_room("member_localpart", 0).await;
    let Ok(data) = room_members(&account, ROOM).await else {
        panic!("the members should load");
    };
    assert_eq!(find(&data.members, MEMBER).display_name, "member");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_members_of_a_room_not_joined_are_refused() {
    let app = App::start("members_not_joined").await;
    let account = app.login("alice").await;
    let entry = new_room(vec![member(ALICE, "leave", None)], false);
    app.sync_rooms(json!({ ROOM: entry })).await;
    let error = refused(room_members(&account, ROOM).await);
    assert_eq!(error.code, ErrorCode::Forbidden);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn moderation_sends_the_trimmed_reason() {
    let (app, account) = moderation_room("trimmed_reason", 100).await;
    let kicked = kick_room_member(&account, ROOM, MEMBER, Some("  off topic ".to_owned())).await;
    assert!(kicked.is_ok(), "{kicked:?}");
    assert_eq!(
        body_of(&app, "/kick"),
        json!({ "user_id": MEMBER, "reason": "off topic" })
    );

    let banned = ban_room_member(&account, ROOM, MODERATOR, Some("   ".to_owned())).await;
    assert!(banned.is_ok(), "{banned:?}");
    assert_eq!(body_of(&app, "/ban"), json!({ "user_id": MODERATOR }));

    let unbanned = unban_room_member(&account, ROOM, SPAMMER).await;
    assert!(unbanned.is_ok(), "{unbanned:?}");
    assert_eq!(body_of(&app, "/unban"), json!({ "user_id": SPAMMER }));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_kick_shows_at_once_through_the_reloaded_members() {
    let (app, account) = moderation_room("kick_reloads", 100).await;
    assert!(room_members(&account, ROOM).await.is_ok());
    let after = vec![
        member(ALICE, "join", Some("Alice")),
        member(MEMBER, "leave", None),
    ];
    app.server.state().members.insert(ROOM.to_owned(), after);
    let kicked = kick_room_member(&account, ROOM, MEMBER, None).await;
    assert!(kicked.is_ok(), "{kicked:?}");
    let Ok(data) = room_members(&account, ROOM).await else {
        panic!("the members should load");
    };
    assert!(matches!(
        find(&data.members, MEMBER).membership,
        meteor_dto::RoomMemberMembershipData::Left
    ));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn actions_beyond_the_power_level_are_refused_before_any_request() {
    let (app, account) = moderation_room("refused_before", 25).await;
    let kick = refused(kick_room_member(&account, ROOM, MODERATOR, None).await);
    let ban = refused(ban_room_member(&account, ROOM, ADMIN, None).await);
    let unban = refused(unban_room_member(&account, ROOM, SPAMMER).await);
    let not_banned = refused(unban_room_member(&account, ROOM, MEMBER).await);
    for error in [kick, ban, unban, not_banned] {
        assert_eq!(error.code, ErrorCode::Forbidden);
    }
    assert_eq!(writes(&app), Vec::<String>::new());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn moderation_finds_out_who_is_in_the_room_first() {
    let app = App::start("moderation_fresh_members").await;
    let account = app.login("alice").await;
    let synced = vec![member(ALICE, "join", None)];
    let mut entry = new_room(synced, false);
    push_state(
        &mut entry,
        state_event("m.room.power_levels", "", levels(100)),
    );
    app.sync_rooms(json!({ ROOM: entry })).await;
    app.server
        .state()
        .members
        .insert(ROOM.to_owned(), members());
    let unbanned = unban_room_member(&account, ROOM, SPAMMER).await;
    assert!(unbanned.is_ok(), "{unbanned:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refusal_by_the_server_is_forbidden_too() {
    let (app, account) = moderation_room("server_refusal", 100).await;
    let forbidden = Route::with_status(
        "403 Forbidden",
        json!({ "errcode": "M_FORBIDDEN", "error": "no" }),
    );
    answer(&app, "/kick", forbidden);
    let error = refused(kick_room_member(&account, ROOM, MEMBER, None).await);
    assert_eq!(error.code, ErrorCode::Forbidden);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_level_change_rewrites_only_the_target_of_what_the_server_holds() {
    let (app, account) = moderation_room("level_rewrites", 100).await;
    let mut newest = levels(100);
    newest["users"]["@other:localhost"] = json!(10);
    server_levels(&app, newest.clone());
    let changed = set_room_member_power_level(&account, ROOM, MEMBER, 50).await;
    assert!(changed.is_ok(), "{changed:?}");
    newest["users"][MEMBER] = json!(50);
    assert_eq!(body_of(&app, LEVELS), newest);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_default_level_takes_the_user_off_the_list() {
    let (app, account) = moderation_room("level_default", 100).await;
    server_levels(&app, levels(100));
    let changed = set_room_member_power_level(&account, ROOM, MODERATOR, 0).await;
    assert!(changed.is_ok(), "{changed:?}");
    assert_eq!(body_of(&app, LEVELS)["users"].get(MODERATOR), None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_level_change_shows_when_it_returns() {
    let (app, account) = moderation_room("level_shows", 100).await;
    server_levels(&app, levels(100));
    let changed = set_room_member_power_level(&account, ROOM, MEMBER, 50).await;
    assert!(changed.is_ok(), "{changed:?}");
    let Ok(data) = room_members(&account, ROOM).await else {
        panic!("the members should load");
    };
    assert_eq!(find(&data.members, MEMBER).power_level, Some(50));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_server_power_levels_decide_what_is_allowed() {
    let (app, account) = moderation_room("server_decides", 100).await;
    server_levels(&app, levels(10));
    let error = refused(set_room_member_power_level(&account, ROOM, MEMBER, 5).await);
    assert_eq!(error.code, ErrorCode::Forbidden);
    assert_eq!(writes(&app), Vec::<String>::new());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_without_power_levels_writes_the_defaults_out() {
    let app = App::start("levels_written_out").await;
    let account = app.login("alice").await;
    let create = state_event(
        "m.room.create",
        "",
        json!({ "creator": ALICE, "room_version": "10" }),
    );
    let mut entry = new_room(vec![member(ALICE, "join", None)], false);
    push_state(&mut entry, create);
    app.sync_rooms(json!({ ROOM: entry })).await;
    let not_found = Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_NOT_FOUND", "error": "none" }),
    );
    answer(&app, LEVELS, not_found);
    let changed = set_room_member_power_level(&account, ROOM, MEMBER, 50).await;
    assert!(changed.is_ok(), "{changed:?}");
    let written = body_of(&app, LEVELS);
    assert_eq!(written["users"][MEMBER], json!(50));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_level_of_a_banned_member_may_be_changed() {
    let (app, account) = moderation_room("banned_level", 100).await;
    server_levels(&app, levels(100));
    let changed = set_room_member_power_level(&account, ROOM, SPAMMER, 10).await;
    assert!(changed.is_ok(), "{changed:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_own_level_may_be_lowered_but_not_raised() {
    let (app, account) = moderation_room("own_level", 75).await;
    server_levels(&app, levels(75));
    let lowered = set_room_member_power_level(&account, ROOM, ALICE, 60).await;
    assert!(lowered.is_ok(), "{lowered:?}");

    server_levels(&app, levels(75));
    let raised = refused(set_room_member_power_level(&account, ROOM, ALICE, 80).await);
    assert_eq!(raised.code, ErrorCode::Forbidden);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn out_of_range_levels_are_invalid() {
    let (_app, account) = moderation_room("level_range", 100).await;
    let error = refused(set_room_member_power_level(&account, ROOM, MEMBER, i64::MAX).await);
    assert_eq!(error.code, ErrorCode::Invalid);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn changes_of_one_room_take_turns_on_the_server_copy() {
    let (app, account) = moderation_room("level_turns", 100).await;
    let held = app.server.requests.hold("PUT");
    let first = tokio::spawn({
        let account = account.clone();
        async move { set_room_member_power_level(&account, ROOM, MEMBER, 50).await }
    });
    held.until_arrived().await;
    let second = tokio::spawn({
        let account = account.clone();
        async move { set_room_member_power_level(&account, ROOM, SPAMMER, 10).await }
    });
    let users = ["@stranger:localhost".to_owned()];
    assert!(room_member_profiles(&account, ROOM, &users).await.is_ok());
    held.release();
    let (first, second) = (first.await, second.await);
    assert!(matches!(first, Ok(Ok(()))), "{first:?}");
    assert!(matches!(second, Ok(Ok(()))), "{second:?}");
    let state = app.server.state();
    let verbs: Vec<_> = state
        .requests
        .iter()
        .filter(|(line, _)| line.contains(LEVELS))
        .filter_map(|(line, _)| line.split(' ').next())
        .collect();
    assert_eq!(verbs, ["GET", "PUT", "GET", "PUT"]);
}

fn level_of(settings: &meteor_dto::RoomPowerLevelSettingsData, action: Action) -> (i64, bool) {
    match settings.thresholds.iter().find(|t| t.action == action) {
        Some(threshold) => (threshold.level, threshold.can_change),
        None => panic!("{action:?} is missing"),
    }
}

async fn settings_with(test: &str, content: Value) -> meteor_dto::RoomPowerLevelSettingsData {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let mut entry = new_room(members(), false);
    push_state(&mut entry, state_event("m.room.power_levels", "", content));
    app.sync_rooms(json!({ ROOM: entry })).await;
    match room_power_level_settings(&account, ROOM).await {
        Ok(settings) => settings,
        Err(error) => panic!("{error:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn state_events_without_their_own_entry_follow_the_state_default() {
    let settings = settings_with(
        "threshold_state_default",
        json!({
            "users": { ALICE: 60 },
            "state_default": 40,
            "events": { "m.room.topic": 70 },
        }),
    )
    .await;
    assert_eq!(level_of(&settings, Action::ChangeName), (40, true));
    assert_eq!(level_of(&settings, Action::ChangeTopic), (70, false));
    assert_eq!(level_of(&settings, Action::ChangeOtherSettings), (40, true));
    assert_eq!(settings.own_level, Some(60));
    assert!(settings.can_change);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn message_overrides_decide_the_level_for_sending_messages() {
    let settings = settings_with(
        "threshold_messages",
        json!({
            "users": { ALICE: 60 },
            "events_default": 0,
            "events": { "m.room.encrypted": 80 },
        }),
    )
    .await;
    assert_eq!(level_of(&settings, Action::SendMessages), (80, false));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn creators_of_v12_rooms_may_change_every_threshold() {
    let app = App::start("threshold_creator").await;
    let account = app.login("alice").await;
    let mut entry = new_room(vec![member(ALICE, "join", None)], false);
    let create = json!({
        "type": "m.room.create",
        "state_key": "",
        "event_id": "$create",
        "sender": ALICE,
        "origin_server_ts": 1,
        "content": { "room_version": "12" },
    });
    push_state(&mut entry, create);
    push_state(
        &mut entry,
        state_event("m.room.power_levels", "", json!({ "ban": 150 })),
    );
    app.sync_rooms(json!({ ROOM: entry })).await;
    let Ok(settings) = room_power_level_settings(&account, ROOM).await else {
        panic!("the settings should load");
    };
    assert_eq!(settings.own_level, None);
    assert_eq!(level_of(&settings, Action::Ban), (150, true));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_threshold_change_rewrites_only_its_own_entry() {
    let (app, account) = moderation_room("threshold_rewrites", 100).await;
    server_levels(&app, levels(100));
    let changed = set_room_power_level_threshold(&account, ROOM, Action::Kick, 60).await;
    assert!(changed.is_ok(), "{changed:?}");
    let mut expected = levels(100);
    expected["kick"] = json!(60);
    assert_eq!(body_of(&app, LEVELS), expected);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_room_notification_threshold_sits_under_notifications() {
    let (app, account) = moderation_room("threshold_notifications", 100).await;
    server_levels(&app, levels(100));
    let changed = set_room_power_level_threshold(&account, ROOM, Action::NotifyRoom, 60).await;
    assert!(changed.is_ok(), "{changed:?}");
    assert_eq!(body_of(&app, LEVELS)["notifications"]["room"], json!(60));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sending_messages_also_moves_existing_message_overrides() {
    let (app, account) = moderation_room("threshold_overrides", 100).await;
    let mut content = levels(100);
    content["events"]["m.room.encrypted"] = json!(10);
    server_levels(&app, content);
    let changed = set_room_power_level_threshold(&account, ROOM, Action::SendMessages, 30).await;
    assert!(changed.is_ok(), "{changed:?}");
    let written = body_of(&app, LEVELS);
    assert_eq!(written["events_default"], json!(30));
    assert_eq!(written["events"]["m.room.encrypted"], json!(30));
    assert_eq!(written["events"].get("m.room.message"), None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_state_default_change_keeps_the_listed_state_events_where_they_were() {
    let (app, account) = moderation_room("threshold_state_keeps", 100).await;
    server_levels(&app, levels(100));
    let action = Action::ChangeOtherSettings;
    let changed = set_room_power_level_threshold(&account, ROOM, action, 80).await;
    assert!(changed.is_ok(), "{changed:?}");
    let written = body_of(&app, LEVELS);
    assert_eq!(written["state_default"], json!(80));
    assert_eq!(written["events"]["m.room.topic"], json!(50));
    assert_eq!(written["events"]["m.room.name"], json!(50));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn thresholds_beyond_the_own_level_are_refused_before_any_request() {
    let (app, account) = moderation_room("threshold_refused", 60).await;
    server_levels(&app, levels(60));
    let above = refused(set_room_power_level_threshold(&account, ROOM, Action::Kick, 70).await);
    assert_eq!(above.code, ErrorCode::Forbidden);

    let mut content = levels(60);
    content["kick"] = json!(70);
    server_levels(&app, content);
    let from_above =
        refused(set_room_power_level_threshold(&account, ROOM, Action::Kick, 10).await);
    assert_eq!(from_above.code, ErrorCode::Forbidden);
    assert_eq!(writes(&app), Vec::<String>::new());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn stored_members_resolve_without_requests_and_only_missing_ones_are_fetched() {
    let (app, account) = moderation_room("profiles_missing", 0).await;
    let stranger = "@stranger:localhost";
    let gone = "@gone:localhost";
    let content = json!({ "membership": "leave", "displayname": "Stranger" });
    answer(
        &app,
        "state/m.room.member/@stranger:localhost",
        Route::ok(content),
    );
    answer(
        &app,
        "state/m.room.member/@gone:localhost",
        Route::with_status(
            "404 Not Found",
            json!({ "errcode": "M_NOT_FOUND", "error": "none" }),
        ),
    );
    let users = [ALICE, MEMBER, stranger, gone].map(str::to_owned);
    let Ok(found) = room_member_profiles(&account, ROOM, &users).await else {
        panic!("the profiles should load");
    };
    let shown: Vec<_> = found
        .profiles
        .iter()
        .map(|profile| (profile.user_id.as_str(), profile.display_name.as_str()))
        .collect();
    assert_eq!(
        shown,
        [(ALICE, "Alice"), (MEMBER, "member"), (stranger, "Stranger")]
    );
    assert!(found.failed_user_ids.is_empty());
    let state = app.server.state();
    let fetched = state
        .requests
        .iter()
        .filter(|(line, _)| line.contains("state/m.room.member"));
    assert_eq!(fetched.count(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_fetch_is_reported_for_a_later_retry() {
    let (app, account) = moderation_room("profiles_failed", 0).await;
    let stranger = "@stranger:localhost";
    answer(
        &app,
        "state/m.room.member/@stranger:localhost",
        Route::with_status("500 Internal Server Error", json!({})),
    );
    let users = [stranger.to_owned()];
    let Ok(found) = room_member_profiles(&account, ROOM, &users).await else {
        panic!("the profiles should load");
    };
    assert!(found.profiles.is_empty());
    assert_eq!(found.failed_user_ids, [stranger]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_change_of_members_waits_for_what_is_being_prepared() {
    let app = App::start("a_change_of_members_waits_for_what_is_being_prepared").await;
    let account = app.login("alice").await;
    let room = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ ROOM: room })).await;
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let room = room_id!("!room:localhost");
    let asked = session.rooms.members_asked(room).await;
    let Ok(asked) = asked else {
        panic!("{asked:?}");
    };
    let guard = session.send.gates().key_turn(room).await;

    let mut change = pin!(members_changed(&session, room, false));
    assert!(poll!(&mut change).is_pending());
    let stored = session
        .rooms
        .store_all_members(room, asked.into(), Vec::new().into())
        .await;
    assert!(stored.is_ok(), "{stored:?}");
    let complete = || async {
        let row = session.store.read(move |tx| tx.room(room)).await;
        matches!(row, Ok(Some(row)) if row.members_complete)
    };
    assert!(complete().await, "the change went ahead of the preparation");

    drop(guard);
    assert!(change.await.is_ok());
    assert!(!complete().await);
}

fn power_levels(content: Value, rules: &AuthorizationRules) -> RoomPowerLevels {
    let content = match serde_json::from_value::<RoomPowerLevelsEventContent>(content) {
        Ok(content) => content,
        Err(error) => panic!("invalid power levels: {error}"),
    };
    RoomPowerLevels::new(
        content.into(),
        rules,
        [owned_user_id!("@creator:localhost")],
    )
}

fn staffed_room(extra: Value) -> RoomPowerLevels {
    let mut content = json!({
        "users": { ADMIN: 100, MODERATOR: 50, "@admin2:localhost": 100 },
        "events": { "m.room.power_levels": 100 },
    });
    if let (Some(content), Some(extra)) = (content.as_object_mut(), extra.as_object()) {
        content.extend(extra.clone());
    }
    power_levels(content, &AuthorizationRules::V1)
}

fn user(id: &str) -> &UserId {
    match <&UserId>::try_from(id) {
        Ok(user_id) => user_id,
        Err(error) => panic!("invalid user id {id}: {error}"),
    }
}

fn actions(kick: bool, ban: bool, unban: bool, change: bool) -> MemberActions {
    MemberActions {
        can_kick: kick,
        can_ban: ban,
        can_unban: unban,
        can_change_power_level: change,
    }
}

#[test]
fn administrators_moderate_everyone_below_them() {
    let levels = staffed_room(json!({}));
    let join = MembershipState::Join;
    let of = |target| member_actions(&levels, user(ADMIN), user(target), &join);

    assert_eq!(of(MODERATOR), actions(true, true, false, true));
    assert_eq!(of(MEMBER), actions(true, true, false, true));
    assert_eq!(of("@admin2:localhost"), MemberActions::default());
    assert_eq!(of(ADMIN), actions(false, false, false, true));
}

#[test]
fn moderators_kick_and_ban_but_change_no_levels_by_default() {
    let levels = staffed_room(json!({}));
    let join = MembershipState::Join;
    let of = |target| member_actions(&levels, user(MODERATOR), user(target), &join);

    assert_eq!(of(MEMBER), actions(true, true, false, false));
    assert_eq!(of(ADMIN), MemberActions::default());
}

#[test]
fn each_action_follows_its_own_level() {
    let levels = staffed_room(json!({
        "kick": 75,
        "ban": 50,
        "events": { "m.room.power_levels": 50 },
    }));
    let join = MembershipState::Join;

    assert_eq!(
        member_actions(&levels, user(MODERATOR), user(MEMBER), &join),
        actions(false, true, false, true)
    );
    assert_eq!(
        member_actions(&levels, user(MEMBER), user("@other:localhost"), &join),
        MemberActions::default()
    );
}

#[test]
fn the_membership_decides_which_actions_apply() {
    let levels = staffed_room(json!({}));
    let of = |membership| member_actions(&levels, user(ADMIN), user(MEMBER), &membership);

    assert_eq!(
        of(MembershipState::Invite),
        actions(true, true, false, true)
    );
    assert_eq!(of(MembershipState::Ban), actions(false, false, true, true));
    assert_eq!(
        of(MembershipState::Leave),
        actions(false, true, false, true)
    );
    assert_eq!(
        member_actions(&levels, user(MODERATOR), user(ADMIN), &MembershipState::Ban),
        MemberActions::default(),
    );
}

#[test]
fn a_raised_default_level_counts_for_unlisted_members() {
    let levels = staffed_room(json!({ "users_default": 50 }));

    assert_eq!(
        member_actions(
            &levels,
            user(MODERATOR),
            user(MEMBER),
            &MembershipState::Join
        ),
        MemberActions::default()
    );
}

#[test]
fn creators_of_v12_rooms_outrank_everyone_and_keep_their_level() {
    let creator = user("@creator:localhost");
    let levels = power_levels(json!({ "users": { ADMIN: 100 } }), &AuthorizationRules::V12);
    let join = MembershipState::Join;

    assert_eq!(
        member_actions(&levels, creator, user(ADMIN), &join),
        actions(true, true, false, true)
    );
    assert_eq!(
        member_actions(&levels, creator, creator, &join),
        MemberActions::default()
    );
    assert_eq!(
        member_actions(&levels, user(ADMIN), creator, &join),
        MemberActions::default()
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limit_holds_a_removal_back_but_a_failing_server_is_not_asked_twice() {
    let (app, account) = moderation_room("removal-under-trouble", 100).await;
    let limited = json!({ "errcode": "M_LIMIT_EXCEEDED", "retry_after_ms": 1 });
    answer(
        &app,
        "/kick",
        Route::with_status("429 Too Many Requests", limited),
    );
    answer(&app, "/kick", Route::ok(json!({})));

    let kicked = kick_room_member(&account, ROOM, MEMBER, None).await;

    assert!(kicked.is_ok(), "{kicked:?}");
    assert_eq!(writes_to(&app, "/kick"), 2);

    let broken = json!({ "errcode": "M_UNKNOWN", "error": "broken" });
    answer(
        &app,
        "/kick",
        Route::with_status("500 Internal Server Error", broken),
    );

    let kicked = kick_room_member(&account, ROOM, MEMBER, None).await;

    assert!(kicked.is_err());
    assert_eq!(writes_to(&app, "/kick"), 3);
}

fn writes_to(app: &App, text: &str) -> usize {
    let state = app.server.state();
    let lines = state.requests.iter().map(|(line, _)| line);
    lines.filter(|line| line.contains(text)).count()
}

async fn senders_named(account: &Arc<Account>, search: &str) -> Vec<String> {
    let Ok(senders) = message_senders(account, search).await else {
        panic!("the senders should load");
    };
    senders
        .into_iter()
        .map(|sender| sender.profile.display_name)
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_senders_offered_are_the_people_of_the_rooms_whoever_spoke_last_first() {
    let (app, account) = moderation_room("senders_offered", 0).await;
    let said = json!({
        "type": "m.room.message",
        "event_id": "$said",
        "sender": MODERATOR,
        "origin_server_ts": 10,
        "content": { "msgtype": "m.text", "body": "hello" },
    });
    app.sync_rooms(json!({ ROOM: { "timeline": [said] } }))
        .await;

    assert_eq!(
        senders_named(&account, "").await,
        ["Moderator", "Admin", "Alice", "member", "spammer"]
    );
    assert_eq!(senders_named(&account, " MOD ").await, ["Moderator"]);
    assert_eq!(senders_named(&account, "@spam").await, ["spammer"]);
    assert!(senders_named(&account, "nobody").await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sender_without_a_membership_comes_with_the_room_to_look_them_up_in() {
    let (app, account) = moderation_room("senders_unloaded", 0).await;
    let said = json!({
        "type": "m.room.message",
        "event_id": "$said",
        "sender": "@quiet:localhost",
        "origin_server_ts": 10,
        "content": { "msgtype": "m.text", "body": "hello" },
    });
    app.sync_rooms(json!({ ROOM: { "timeline": [said] } }))
        .await;

    let Ok(senders) = message_senders(&account, "").await else {
        panic!("the senders should load");
    };
    let rooms: Vec<_> = senders
        .iter()
        .map(|sender| {
            (
                sender.profile.display_name.as_str(),
                sender.profile_room_id.as_deref(),
            )
        })
        .collect();
    assert_eq!(
        rooms,
        [
            ("quiet", Some(ROOM)),
            ("Admin", None),
            ("Alice", None),
            ("member", None),
            ("Moderator", None),
            ("spammer", None),
        ]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_user_is_a_sender_offered_without_any_room() {
    let app = App::start("senders_alone").await;
    let account = app.login("alice").await;

    assert_eq!(senders_named(&account, "").await, ["alice"]);
    assert_eq!(senders_named(&account, "ALI").await, ["alice"]);
    assert!(senders_named(&account, "bob").await.is_empty());
}

/// The account's end is nothing to tell its user about, whatever was under
/// way: the wait for a rate limit ends as any other work of the account does.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_ending_while_a_member_is_removed_says_that_the_session_ended() {
    let (app, account) = moderation_room("kick_while_ending", 100).await;
    let an_hour = json!({ "errcode": "M_LIMIT_EXCEEDED", "retry_after_ms": 3_600_000 });
    answer(
        &app,
        "/kick",
        Route::with_status("429 Too Many Requests", an_hour),
    );
    let account_ending = {
        let tasks = account.tasks().clone();
        let app = &app;
        async move {
            while !writes(app).iter().any(|line| line.contains("/kick")) {
                tokio::task::yield_now().await;
            }
            tasks.token().cancel();
        }
    };

    let kick = kick_room_member(&account, ROOM, MEMBER, None);
    let (kicked, ()) = tokio::join!(kick, account_ending);

    let error = refused(kicked);
    assert_eq!(error.code, ErrorCode::SessionEnded);
    assert_eq!(error.message, "Not logged in");
}

/// A token the server no longer takes ends the account as well, but the
/// request has the server's answer by then, and that is what it reports.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_token_the_server_rejects_is_reported_as_the_server_answered() {
    let (app, account) = moderation_room("kick_with_a_rejected_token", 100).await;
    let rejected = json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "no" });
    answer(
        &app,
        "/kick",
        Route::with_status("401 Unauthorized", rejected),
    );

    let error = refused(kick_room_member(&account, ROOM, MEMBER, None).await);

    assert_eq!(error.code, ErrorCode::Forbidden);
    assert_eq!(
        error.message,
        "Failed to remove member: the session has no refresh token"
    );
}
