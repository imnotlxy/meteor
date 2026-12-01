use super::*;
use crate::crypto::test_server::ALICE;
use crate::runtime::testing::{App, member, new_room, state_event};
use meteor_dto::DirectPartnerData;
use meteor_net::testing::{HeldAnswers, Route};
use ruma::room_version_id;
use serde_json::Value;
use std::collections::BTreeMap;
use std::sync::Arc;

const ROOM: &str = "!room:localhost";
const NEW_ROOM: &str = "!new:localhost";
const BOB: &str = "@bob:localhost";
const CAROL: &str = "@carol:localhost";

fn levels(own: i64) -> Value {
    let content = json!({
        "users": { ALICE: own },
        "users_default": 0,
        "state_default": 50,
        "events": { "m.room.topic": 100 },
    });
    state_event("m.room.power_levels", "", content)
}

fn create_event(version: &str) -> Value {
    let content = json!({ "creator": ALICE, "room_version": version });
    state_event("m.room.create", "", content)
}

/// Alice in `ROOM` with `state`. Sync brings nothing of what is written from
/// here on.
async fn room_with(test: &str, state: Vec<Value>) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    // Keeping the profile for the switcher asks for it once, which must not
    // take the answers the tests give.
    let Some(session) = account.session() else {
        panic!("the account has ended");
    };
    session.account.own_profile.settled_for(1).await;
    let mut required = vec![
        member(ALICE, "join", Some("Alice")),
        member(BOB, "join", Some("Bob")),
    ];
    required.extend(state);
    let mut room = new_room(required, false);
    room["joined_count"] = json!(2);
    app.sync_rooms(json!({ ROOM: room })).await;
    (app, account)
}

async fn admin_room(test: &str, state: Vec<Value>) -> (App, Arc<Account>) {
    let mut all = vec![levels(100), create_event("10")];
    all.extend(state);
    room_with(test, all).await
}

fn requests(app: &App, text: &str) -> Vec<(String, Value)> {
    let state = app.server.state();
    let matching = state.requests.iter();
    matching
        .filter(|(line, _)| line.contains(text))
        .cloned()
        .collect()
}

fn bodies(app: &App, text: &str) -> Vec<Value> {
    let sent = requests(app, text);
    sent.into_iter().map(|(_, body)| body).collect()
}

fn answer(app: &App, text: &'static str, route: Route) {
    app.server.state().failures.push((text, route));
}

fn not_found() -> Route {
    let body = json!({ "errcode": "M_NOT_FOUND", "error": "nothing here" });
    Route::with_status("404 Not Found", body)
}

fn forbidden() -> Route {
    let body = json!({ "errcode": "M_FORBIDDEN", "error": "no" });
    Route::with_status("403 Forbidden", body)
}

fn server_error() -> Route {
    let body = json!({ "errcode": "M_UNKNOWN", "error": "broken" });
    Route::with_status("500 Internal Server Error", body)
}

fn capabilities(default: &str, available: Value) -> Route {
    Route::ok(json!({
        "capabilities": { "m.room_versions": { "default": default, "available": available } },
    }))
}

fn answer_details(app: &App) {
    answer(
        app,
        "/profile/",
        Route::ok(json!({ "displayname": "Global" })),
    );
}

async fn details(app: &App, account: &Arc<Account>) -> RoomDetailsData {
    answer_details(app);
    match room_details(account, ROOM).await {
        Ok(details) => details,
        Err(error) => panic!("{error:?}"),
    }
}

fn answer_security(app: &App, published: Route, aliases: Route) {
    answer(app, "/directory/list/room/", published);
    answer(app, "/aliases", aliases);
}

async fn security(account: &Account) -> RoomSecuritySettingsData {
    match room_security_settings(account, ROOM).await {
        Ok(security) => security,
        Err(error) => panic!("{error:?}"),
    }
}

fn unwrapped<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn permissions_follow_each_state_event_level() {
    let (app, account) = room_with(
        "permissions_follow_each_state_event_level",
        vec![levels(50), create_event("10")],
    )
    .await;

    let permissions = details(&app, &account).await.profile_permissions;

    assert!(permissions.can_edit_name);
    assert!(permissions.can_edit_avatar);
    assert!(!permissions.can_edit_topic);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_details_tell_both_display_names() {
    let (app, account) = admin_room("the_details_tell_both_display_names", vec![]).await;
    answer(&app, "/capabilities", server_error());

    let details = details(&app, &account).await;

    assert_eq!(details.my_room_nickname.as_deref(), Some("Alice"));
    assert_eq!(details.my_global_display_name.as_deref(), Some("Global"));
    assert_eq!(details.joined_members_count, 2);
    assert!(details.upgrade.is_none(), "the server did not say");
}

/// The partner the details tell of Alice's `ROOM` with `members`, which
/// `m.direct` has as `direct`.
async fn direct_partner(
    test: &str,
    members: Vec<Value>,
    active_members: u64,
    direct: Value,
) -> Option<DirectPartnerData> {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let mut room = new_room(members, false);
    room["joined_count"] = json!(active_members);
    let global = [json!({ "type": "m.direct", "content": direct })];
    let extensions = json!({ "account_data": { "global": global } });
    app.sync_response(json!({ ROOM: room }), extensions).await;
    answer(&app, "/capabilities", server_error());
    let details = details(&app, &account).await;
    assert!(details.is_direct);
    details.direct_partner
}

fn partner(user_id: &str, is_present: bool) -> Option<DirectPartnerData> {
    Some(DirectPartnerData {
        user_id: user_id.to_owned(),
        is_present,
    })
}

fn alice() -> Value {
    member(ALICE, "join", Some("Alice"))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_details_name_the_partner_of_a_direct_chat() {
    let test = "the_details_name_the_partner_of_a_direct_chat";
    let members = vec![alice(), member(BOB, "join", Some("Bob"))];

    let found = direct_partner(test, members, 2, json!({ BOB: [ROOM] })).await;

    assert_eq!(found, partner(BOB, true));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_not_marked_as_direct_has_no_partner() {
    let (app, account) = admin_room("a_room_not_marked_as_direct_has_no_partner", vec![]).await;
    answer(&app, "/capabilities", server_error());

    assert_eq!(details(&app, &account).await.direct_partner, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invited_partner_is_in_the_direct_chat() {
    let test = "an_invited_partner_is_in_the_direct_chat";
    let members = vec![alice(), member(BOB, "invite", None)];

    let found = direct_partner(test, members, 1, json!({ BOB: [ROOM] })).await;

    assert_eq!(found, partner(BOB, true));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_partner_who_left_is_no_longer_in_the_direct_chat() {
    let test = "a_partner_who_left_is_no_longer_in_the_direct_chat";
    let members = vec![alice(), member(BOB, "leave", None)];

    let found = direct_partner(test, members, 1, json!({ BOB: [ROOM] })).await;

    assert_eq!(found, partner(BOB, false));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_partner_is_in_the_direct_chat_before_their_member_event_is_known() {
    let test = "a_partner_is_in_the_direct_chat_before_their_member_event_is_known";

    let found = direct_partner(test, vec![alice()], 2, json!({ BOB: [ROOM] })).await;

    assert_eq!(found, partner(BOB, true));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_partner_the_counts_leave_no_room_for_is_not_in_the_direct_chat() {
    let test = "a_partner_the_counts_leave_no_room_for_is_not_in_the_direct_chat";

    let found = direct_partner(test, vec![alice()], 1, json!({ BOB: [ROOM] })).await;

    assert_eq!(found, partner(BOB, false));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_direct_chat_somebody_else_joined_has_no_partner() {
    let test = "a_direct_chat_somebody_else_joined_has_no_partner";
    let bob = member(BOB, "join", Some("Bob"));
    let members = vec![alice(), bob, member(CAROL, "join", None)];

    let found = direct_partner(test, members, 3, json!({ BOB: [ROOM] })).await;

    assert_eq!(found, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn somebody_else_counts_before_their_member_event_is_known() {
    let test = "somebody_else_counts_before_their_member_event_is_known";
    let members = vec![alice(), member(BOB, "join", Some("Bob"))];

    let found = direct_partner(test, members, 3, json!({ BOB: [ROOM] })).await;

    assert_eq!(found, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_direct_chat_with_several_people_has_no_partner() {
    let test = "a_direct_chat_with_several_people_has_no_partner";
    let members = vec![alice(), member(BOB, "join", Some("Bob"))];
    let direct = json!({ BOB: [ROOM], CAROL: [ROOM] });

    assert_eq!(direct_partner(test, members, 2, direct).await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_direct_chat_marked_with_somebody_not_in_it_has_no_partner() {
    let test = "a_direct_chat_marked_with_somebody_not_in_it_has_no_partner";
    let members = vec![alice(), member(BOB, "join", Some("Bob"))];

    let found = direct_partner(test, members, 2, json!({ CAROL: [ROOM] })).await;

    assert_eq!(found, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_chat_with_oneself_has_no_partner() {
    let test = "a_chat_with_oneself_has_no_partner";

    let found = direct_partner(test, vec![alice()], 1, json!({ ALICE: [ROOM] })).await;

    assert_eq!(found, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_without_a_profile_still_has_details() {
    let (app, account) = admin_room("an_account_without_a_profile_still_has_details", vec![]).await;
    answer(&app, "/profile/", not_found());
    answer(&app, "/capabilities", server_error());

    let details = unwrapped(room_details(&account, ROOM).await);

    assert_eq!(details.my_global_display_name, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn renaming_sends_the_trimmed_name_and_shows_at_once() {
    let (app, account) =
        admin_room("renaming_sends_the_trimmed_name_and_shows_at_once", vec![]).await;

    assert_eq!(set_room_name(&account, ROOM, "  Lounge ").await, Ok(()));

    assert_eq!(
        bodies(&app, "/state/m.room.name"),
        [json!({"name": "Lounge"})]
    );
    answer(&app, "/capabilities", server_error());
    let details = details(&app, &account).await;
    assert_eq!(details.name, "Lounge");
    assert_eq!(details.explicit_name.as_deref(), Some("Lounge"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_cleared_name_falls_back_to_the_members() {
    let name = state_event("m.room.name", "", json!({ "name": "Lounge" }));
    let (app, account) = admin_room("a_cleared_name_falls_back_to_the_members", vec![name]).await;

    assert_eq!(set_room_name(&account, ROOM, "   ").await, Ok(()));

    assert_eq!(bodies(&app, "/state/m.room.name"), [json!({"name": ""})]);
    answer(&app, "/capabilities", server_error());
    let details = details(&app, &account).await;
    assert_eq!(details.explicit_name, None);
    assert_eq!(details.name, "Bob");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn topics_are_set_and_cleared() {
    let (app, account) = admin_room("topics_are_set_and_cleared", vec![]).await;

    assert_eq!(set_room_topic(&account, ROOM, Some(" news ")).await, Ok(()));
    answer(&app, "/capabilities", server_error());
    assert_eq!(details(&app, &account).await.topic.as_deref(), Some("news"));

    assert_eq!(set_room_topic(&account, ROOM, None).await, Ok(()));
    answer(&app, "/capabilities", server_error());
    assert_eq!(details(&app, &account).await.topic, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn avatars_are_uploaded_then_set_and_removed() {
    let (app, account) = admin_room("avatars_are_uploaded_then_set_and_removed", vec![]).await;
    let uploaded = json!({ "content_uri": "mxc://localhost/avatar" });
    answer(&app, "/media/v3/upload", Route::ok(uploaded));

    let set = set_room_avatar(&account, ROOM, Some("image/png"), vec![1, 2, 3]).await;

    assert_eq!(set, Ok(()));
    assert_eq!(
        bodies(&app, "/state/m.room.avatar"),
        [json!({
            "url": "mxc://localhost/avatar",
            "info": { "mimetype": "image/png", "size": 3 },
        })],
    );
    answer(&app, "/capabilities", server_error());
    assert_eq!(
        details(&app, &account).await.room_avatar_url.as_deref(),
        Some("mxc://localhost/avatar"),
    );

    assert_eq!(remove_room_avatar(&account, ROOM).await, Ok(()));

    answer(&app, "/capabilities", server_error());
    assert_eq!(details(&app, &account).await.room_avatar_url, None);
}

const AVATAR: &str = "mxc://localhost/avatar";

fn avatar_bytes() -> Vec<u8> {
    Route::ok(json!("the picture")).body
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_avatar_is_the_thumbnail_of_the_side_for_its_size_and_comes_from_the_cache_after_that()
 {
    let (app, account) = room_with("room-avatar-thumbnail", vec![]).await;
    answer(&app, "/thumbnail/", Route::ok(json!("the picture")));

    let first = room_avatar(&account, ROOM, AVATAR, 48, 64).await;
    let again = room_avatar(&account, ROOM, AVATAR, 48, 64).await;

    assert_eq!(first, Ok(Some(avatar_bytes())));
    assert_eq!(again, first);
    let fetched = requests(&app, "/thumbnail/");
    assert_eq!(fetched.len(), 1, "{fetched:?}");
    assert!(fetched[0].0.contains("width=64"), "{fetched:?}");
    assert!(fetched[0].0.contains("height=64"), "{fetched:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_avatar_the_server_cannot_thumbnail_is_the_file_itself() {
    let (app, account) = room_with("room-avatar-file", vec![]).await;
    answer(&app, "/thumbnail/", not_found());
    answer(&app, "/download/", Route::ok(json!("the picture")));

    let avatar = room_avatar(&account, ROOM, AVATAR, 48, 48).await;

    assert_eq!(avatar, Ok(Some(avatar_bytes())));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_without_an_avatar_asks_the_server_for_nothing() {
    let (app, account) = room_with("room-avatar-none", vec![]).await;

    assert_eq!(room_avatar(&account, ROOM, "", 48, 48).await, Ok(None));

    assert!(requests(&app, "/media/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_avatar_of_a_room_the_account_never_saw_is_not_fetched() {
    let (app, account) = room_with("room-avatar-unknown", vec![]).await;

    let avatar = room_avatar(&account, "!elsewhere:localhost", AVATAR, 48, 48).await;

    assert_eq!(avatar.map_err(|error| error.code), Err(ErrorCode::NotFound));
    assert!(requests(&app, "/media/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn changes_beyond_the_power_level_are_refused_before_any_request() {
    let (app, account) = room_with(
        "changes_beyond_the_power_level_are_refused_before_any_request",
        vec![levels(0)],
    )
    .await;

    let renamed = set_room_name(&account, ROOM, "Lounge").await;
    let avatar = set_room_avatar(&account, ROOM, Some("image/png"), vec![1]).await;
    let published = set_room_directory_visibility(&account, ROOM, true).await;

    for refused in [renamed, avatar, published] {
        assert_eq!(
            refused.map_err(|error| error.code),
            Err(ErrorCode::Forbidden)
        );
    }
    assert!(requests(&app, "/state/").is_empty());
    assert!(requests(&app, "/media/v3/upload").is_empty());
    assert!(requests(&app, "/directory/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refusal_by_the_server_is_forbidden_too() {
    let (app, account) = admin_room("a_refusal_by_the_server_is_forbidden_too", vec![]).await;
    answer(&app, "/state/m.room.name", forbidden());

    let renamed = set_room_name(&account, ROOM, "Lounge").await;

    assert_eq!(
        renamed.map_err(|error| error.code),
        Err(ErrorCode::Forbidden)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_nickname_keeps_the_rest_of_the_member_event() {
    let mine = json!({
        "membership": "join",
        "displayname": "Alice",
        "avatar_url": "mxc://localhost/me",
    });
    let (app, account) = room_with(
        "a_nickname_keeps_the_rest_of_the_member_event",
        vec![state_event("m.room.member", ALICE, mine)],
    )
    .await;

    let set = set_my_room_nickname(&account, ROOM, Some(" Ali ".to_owned())).await;

    assert_eq!(set, Ok(()));
    assert_eq!(
        bodies(&app, "/state/m.room.member"),
        [json!({
            "membership": "join",
            "displayname": "Ali",
            "avatar_url": "mxc://localhost/me",
        })],
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_empty_nickname_goes_back_to_the_account_name() {
    let (app, account) = room_with("an_empty_nickname_goes_back_to_the_account_name", vec![]).await;
    answer_details(&app);

    let set = set_my_room_nickname(&account, ROOM, Some("  ".to_owned())).await;

    assert_eq!(set, Ok(()));
    assert_eq!(
        bodies(&app, "/state/m.room.member"),
        [json!({ "membership": "join", "displayname": "Global" })],
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_without_a_name_leaves_the_nickname_out() {
    let (app, account) =
        room_with("an_account_without_a_name_leaves_the_nickname_out", vec![]).await;
    answer(&app, "/profile/", not_found());

    let set = set_my_room_nickname(&account, ROOM, None).await;

    assert_eq!(set, Ok(()));
    assert_eq!(
        bodies(&app, "/state/m.room.member"),
        [json!({ "membership": "join" })],
    );
}

#[test]
fn restricted_rules_need_a_space() {
    let restricted = [JoinRuleData::Restricted, JoinRuleData::KnockRestricted];
    for kind in restricted {
        assert!(join_rule(kind, &[]).is_err());
    }
    let spaces = ["!space:localhost".to_owned()];
    assert!(join_rule(JoinRuleData::Restricted, &spaces).is_ok());
    assert!(join_rule(JoinRuleData::Restricted, &["nonsense".to_owned()]).is_err());
    assert!(join_rule(JoinRuleData::Other, &[]).is_err());
}

#[test]
fn values_a_server_made_up_map_to_known_variants() {
    assert!(matches!(
        join_rule_data(Some(&JoinRule::Private)),
        JoinRuleData::Invite
    ));
    assert!(matches!(join_rule_data(None), JoinRuleData::Invite));
    assert!(matches!(
        history_visibility_data(&HistoryVisibility::from("made_up")),
        HistoryVisibilityData::Shared
    ));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn settings_read_the_synced_state_and_the_directory() {
    let join_rules = state_event(
        "m.room.join_rules",
        "",
        json!({
            "join_rule": "restricted",
            "allow": [{ "type": "m.room_membership", "room_id": "!space:localhost" }],
        }),
    );
    let history = state_event(
        "m.room.history_visibility",
        "",
        json!({ "history_visibility": "joined" }),
    );
    let addresses = state_event(
        "m.room.canonical_alias",
        "",
        json!({ "alias": "#main:localhost", "alt_aliases": ["#alt:localhost"] }),
    );
    let (app, account) = admin_room(
        "settings_read_the_synced_state_and_the_directory",
        vec![join_rules, history, addresses],
    )
    .await;
    answer_security(
        &app,
        Route::ok(json!({ "visibility": "public" })),
        Route::ok(json!({ "aliases": ["#main:localhost", "#local:localhost"] })),
    );
    answer(&app, "/state/m.room.encryption", not_found());

    let settings = security(&account).await;

    assert!(matches!(settings.join_rule, JoinRuleData::Restricted));
    assert_eq!(settings.allowed_space_ids, ["!space:localhost"]);
    assert!(settings.supports_restricted);
    assert!(matches!(
        settings.history_visibility,
        HistoryVisibilityData::Joined
    ));
    assert_eq!(settings.is_published_in_directory, Some(true));
    assert_eq!(settings.canonical_alias.as_deref(), Some("#main:localhost"));
    assert_eq!(settings.alt_aliases, ["#alt:localhost"]);
    assert_eq!(
        settings.local_aliases,
        Some(vec![
            "#main:localhost".to_owned(),
            "#local:localhost".to_owned()
        ]),
    );
    assert_eq!(settings.alias_server_name, "localhost");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unreachable_directory_leaves_the_rest_readable() {
    let (app, account) =
        admin_room("an_unreachable_directory_leaves_the_rest_readable", vec![]).await;
    answer_security(&app, server_error(), server_error());

    let settings = security(&account).await;

    assert_eq!(settings.is_published_in_directory, None);
    assert_eq!(settings.local_aliases, None);
    assert_eq!(settings.is_encrypted, Some(false));
}

/// Alice in `ROOM` as far as sync went, without an answer that settles
/// anything about its encryption.
async fn unsettled_room(test: &str) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let room = json!({ "required_state": [member(ALICE, "join", None)], "timeline": [] });
    app.sync_rooms(json!({ ROOM: room })).await;
    (app, account)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn encryption_unconfirmed_by_sync_is_asked_from_the_homeserver() {
    let (app, account) =
        unsettled_room("encryption_unconfirmed_by_sync_is_asked_from_the_homeserver").await;
    answer_security(&app, server_error(), server_error());
    let megolm = json!({ "algorithm": "m.megolm.v1.aes-sha2" });
    answer(&app, "/state/m.room.encryption", Route::ok(megolm));

    assert_eq!(security(&account).await.is_encrypted, Some(true));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_without_the_encryption_state_is_not_encrypted() {
    let (app, account) =
        unsettled_room("a_room_without_the_encryption_state_is_not_encrypted").await;
    answer_security(&app, server_error(), server_error());
    answer(&app, "/state/m.room.encryption", not_found());

    assert_eq!(security(&account).await.is_encrypted, Some(false));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn unconfirmed_encryption_stays_unknown_when_the_homeserver_cannot_tell() {
    let (app, account) =
        unsettled_room("unconfirmed_encryption_stays_unknown_when_the_homeserver_cannot_tell")
            .await;
    answer_security(&app, server_error(), server_error());
    answer(&app, "/state/m.room.encryption", server_error());

    assert_eq!(security(&account).await.is_encrypted, None);
}

/// The room's row in the room list as last told, once `condition` holds
/// for it.
async fn listed_room(app: &App, condition: impl Fn(&Value) -> bool) -> Value {
    let latest = |heard: &[crate::runtime::testing::Heard]| {
        heard.iter().rev().find_map(|heard| {
            let rows = match heard.name {
                "room_list" => heard.data.as_array().cloned().unwrap_or_default(),
                "room_summary" => vec![heard.data.clone()],
                _ => return None,
            };
            rows.into_iter().find(|row| row["id"] == ROOM)
        })
    };
    app.heard
        .until(|heard| latest(heard).is_some_and(|row| condition(&row)))
        .await;
    latest(&app.heard.all()).unwrap_or_default()
}

fn encryption_asked(app: &App) -> usize {
    app.server.requests.count("/state/m.room.encryption")
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn encryption_sync_did_not_tell_is_listed_as_unknown_until_the_homeserver_tells() {
    let (app, account) = unsettled_room("encryption_sync_did_not_tell_is_listed_as_unknown").await;
    let unknown = listed_room(&app, |row| row["isEncryptionKnown"] == false).await;
    assert_eq!(unknown["isEncrypted"], false);
    let megolm = json!({ "algorithm": "m.megolm.v1.aes-sha2" });
    answer(&app, "/state/m.room.encryption", Route::ok(megolm));

    assert_eq!(room_encryption(&account, ROOM).await, Ok(true));

    let known = listed_room(&app, |row| row["isEncryptionKnown"] == true).await;
    assert_eq!(known["isEncrypted"], true);
    assert_eq!(encryption_asked(&app), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn encryption_the_homeserver_has_no_state_of_is_none() {
    let (app, account) = unsettled_room("encryption_the_homeserver_has_no_state_of").await;
    answer(&app, "/state/m.room.encryption", not_found());

    assert_eq!(room_encryption(&account, ROOM).await, Ok(false));

    let known = listed_room(&app, |row| row["isEncryptionKnown"] == true).await;
    assert_eq!(known["isEncrypted"], false);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn encryption_the_homeserver_could_not_tell_stays_unknown() {
    let (app, account) = unsettled_room("encryption_the_homeserver_could_not_tell").await;
    answer(&app, "/state/m.room.encryption", server_error());

    assert!(room_encryption(&account, ROOM).await.is_err());
    let megolm = json!({ "algorithm": "m.megolm.v1.aes-sha2" });
    answer(&app, "/state/m.room.encryption", Route::ok(megolm));

    assert_eq!(room_encryption(&account, ROOM).await, Ok(true));
    assert_eq!(encryption_asked(&app), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn encryption_sync_told_is_not_asked_of_the_homeserver() {
    let (app, account) = admin_room("encryption_sync_told_is_not_asked", vec![]).await;

    assert_eq!(room_encryption(&account, ROOM).await, Ok(false));
    let listed = listed_room(&app, |row| row["isEncryptionKnown"] == true).await;
    assert_eq!(listed["isEncrypted"], false);
    assert_eq!(encryption_asked(&app), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn join_rules_and_history_visibility_are_sent_as_state() {
    let (app, account) = admin_room(
        "join_rules_and_history_visibility_are_sent_as_state",
        vec![],
    )
    .await;
    let spaces = ["!space:localhost".to_owned()];

    let rule = set_room_join_rule(&account, ROOM, JoinRuleData::Restricted, &spaces).await;
    let history = set_room_history_visibility(&account, ROOM, HistoryVisibilityData::Invited).await;

    assert_eq!(rule, Ok(()));
    assert_eq!(history, Ok(()));
    assert_eq!(
        bodies(&app, "/state/m.room.join_rules"),
        [json!({
            "join_rule": "restricted",
            "allow": [{ "type": "m.room_membership", "room_id": "!space:localhost" }],
        })],
    );
    assert_eq!(
        bodies(&app, "/state/m.room.history_visibility"),
        [json!({ "history_visibility": "invited" })],
    );
    answer_security(&app, server_error(), server_error());
    let settings = security(&account).await;
    assert!(matches!(settings.join_rule, JoinRuleData::Restricted));
    assert!(matches!(
        settings.history_visibility,
        HistoryVisibilityData::Invited
    ));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn encryption_is_enabled_with_megolm() {
    let (app, account) = admin_room("encryption_is_enabled_with_megolm", vec![]).await;

    assert_eq!(enable_room_encryption(&account, ROOM).await, Ok(()));

    let sent = bodies(&app, "/state/m.room.encryption");
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["algorithm"], "m.megolm.v1.aes-sha2");
    answer_security(&app, server_error(), server_error());
    assert_eq!(security(&account).await.is_encrypted, Some(true));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn publishing_sets_the_directory_visibility() {
    let (app, account) = admin_room("publishing_sets_the_directory_visibility", vec![]).await;
    answer(&app, "/directory/list/room/", Route::ok(json!({})));

    let published = set_room_directory_visibility(&account, ROOM, true).await;

    assert_eq!(published, Ok(()));
    assert_eq!(
        bodies(&app, "/directory/list/room/"),
        [json!({ "visibility": "public" })],
    );
}

fn added_alias_routes(app: &App) {
    answer(app, "GET /_matrix/client/v3/directory/room/", not_found());
    answer(
        app,
        "PUT /_matrix/client/v3/directory/room/",
        Route::ok(json!({})),
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_first_address_becomes_the_main_one() {
    let (app, account) = admin_room("the_first_address_becomes_the_main_one", vec![]).await;
    added_alias_routes(&app);

    let added = unwrapped(add_room_alias(&account, ROOM, " #lounge ").await);

    assert_eq!(added.alias, "#lounge:localhost");
    assert!(added.added);
    assert_eq!(added.main_address_error, None);
    assert_eq!(
        bodies(&app, "/state/m.room.canonical_alias"),
        [json!({ "alias": "#lounge:localhost" })],
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn members_add_and_remove_addresses_the_room_does_not_name() {
    let (app, account) = room_with(
        "members_add_and_remove_addresses_the_room_does_not_name",
        vec![levels(0)],
    )
    .await;
    added_alias_routes(&app);
    answer(
        &app,
        "DELETE /_matrix/client/v3/directory/room/",
        Route::ok(json!({})),
    );

    let added = unwrapped(add_room_alias(&account, ROOM, "lounge").await);
    let removed = remove_room_alias(&account, ROOM, "#lounge:localhost").await;

    assert!(added.added);
    assert_eq!(removed, Ok(()));
    assert!(requests(&app, "/state/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn removing_an_address_reports_whether_the_homeserver_deleted_it() {
    let (app, account) = admin_room(
        "removing_an_address_reports_whether_the_homeserver_deleted_it",
        vec![],
    )
    .await;

    answer(
        &app,
        "DELETE /_matrix/client/v3/directory/room/",
        not_found(),
    );
    let gone_already = remove_room_alias(&account, ROOM, "#gone:localhost").await;
    answer(
        &app,
        "DELETE /_matrix/client/v3/directory/room/",
        forbidden(),
    );
    let refused = remove_room_alias(&account, ROOM, "#theirs:localhost").await;

    assert_eq!(gone_already, Ok(()));
    assert_eq!(
        refused.map_err(|error| error.code),
        Err(ErrorCode::Forbidden)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_main_address_leaves_the_new_address_added() {
    let (app, account) =
        admin_room("a_failed_main_address_leaves_the_new_address_added", vec![]).await;
    added_alias_routes(&app);
    answer(&app, "/state/m.room.canonical_alias", forbidden());

    let added = unwrapped(add_room_alias(&account, ROOM, "lounge").await);

    assert!(added.added);
    assert_eq!(added.main_address_error, Some(ErrorCode::Forbidden));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_address_already_leading_here_counts_as_added() {
    let (app, account) = room_with(
        "an_address_already_leading_here_counts_as_added",
        vec![levels(0)],
    )
    .await;
    let resolved = json!({ "room_id": ROOM, "servers": ["localhost"] });
    answer(
        &app,
        "GET /_matrix/client/v3/directory/room/",
        Route::ok(resolved),
    );

    let added = unwrapped(add_room_alias(&account, ROOM, "lounge").await);

    assert!(added.added);
    assert!(requests(&app, "PUT /_matrix/client/v3/directory/room/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_taken_address_is_reported_without_claiming_it() {
    let (app, account) =
        admin_room("a_taken_address_is_reported_without_claiming_it", vec![]).await;
    let resolved = json!({ "room_id": "!elsewhere:localhost", "servers": ["localhost"] });
    answer(
        &app,
        "GET /_matrix/client/v3/directory/room/",
        Route::ok(resolved),
    );

    let added = unwrapped(add_room_alias(&account, ROOM, "lounge").await);

    assert!(!added.added);
    assert!(requests(&app, "PUT /_matrix/client/v3/directory/room/").is_empty());
    assert!(requests(&app, "/state/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_address_with_spaces_or_colons_is_refused() {
    let (app, account) = admin_room("an_address_with_spaces_or_colons_is_refused", vec![]).await;

    for localpart in ["", "a b", "a:b", "#"] {
        let added = add_room_alias(&account, ROOM, localpart).await;
        assert_eq!(
            added.map(|_| ()).map_err(|error| error.code),
            Err(ErrorCode::Invalid),
        );
    }
    assert!(requests(&app, "/directory/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn removing_the_main_address_clears_it_before_deleting_it() {
    let addresses = state_event(
        "m.room.canonical_alias",
        "",
        json!({ "alias": "#main:localhost", "alt_aliases": ["#alt:localhost"] }),
    );
    let (app, account) = admin_room(
        "removing_the_main_address_clears_it_before_deleting_it",
        vec![addresses],
    )
    .await;
    answer(
        &app,
        "DELETE /_matrix/client/v3/directory/room/",
        Route::ok(json!({})),
    );

    let removed = remove_room_alias(&account, ROOM, "#main:localhost").await;

    assert_eq!(removed, Ok(()));
    let order: Vec<String> = app
        .server
        .state()
        .requests
        .iter()
        .map(|(line, _)| line.clone())
        .filter(|line| line.contains("canonical_alias") || line.contains("/directory/room/"))
        .collect();
    assert_eq!(order.len(), 2);
    assert!(order[0].contains("canonical_alias"), "{order:?}");
    assert_eq!(
        bodies(&app, "/state/m.room.canonical_alias"),
        [json!({ "alt_aliases": ["#alt:localhost"] })],
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_main_address_leaves_the_alternatives() {
    let addresses = state_event(
        "m.room.canonical_alias",
        "",
        json!({
            "alias": "#main:localhost",
            "alt_aliases": ["#alt:localhost", "#other:localhost"],
        }),
    );
    let (app, account) = admin_room(
        "a_new_main_address_leaves_the_alternatives",
        vec![addresses],
    )
    .await;

    let set = set_room_canonical_alias(&account, ROOM, Some("#alt:localhost")).await;

    assert_eq!(set, Ok(()));
    assert_eq!(
        bodies(&app, "/state/m.room.canonical_alias"),
        [json!({ "alias": "#alt:localhost", "alt_aliases": ["#other:localhost"] })],
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn typing_tells_the_server_how_long_it_lasts() {
    let (app, account) = room_with("typing_tells_the_server_how_long_it_lasts", vec![]).await;
    answer(&app, "/typing/", Route::ok(json!({})));
    answer(&app, "/typing/", Route::ok(json!({})));

    assert_eq!(send_typing_notice(&account, ROOM, true).await, Ok(()));
    assert_eq!(send_typing_notice(&account, ROOM, false).await, Ok(()));

    assert_eq!(
        bodies(&app, "/typing/"),
        [
            json!({ "typing": true, "timeout": 8000 }),
            json!({ "typing": false }),
        ],
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_notice_from_an_ended_session_is_not_sent() {
    let (app, account) = room_with("a_notice_from_an_ended_session_is_not_sent", vec![]).await;
    account.tasks().token().cancel();

    let sent = send_typing_notice(&account, ROOM, true).await;

    assert_eq!(
        sent.map_err(|error| error.code),
        Err(ErrorCode::SessionEnded)
    );
    assert!(requests(&app, "/typing/").is_empty());
}

fn tombstone(replacement: &str) -> Value {
    let mut event = state_event(
        "m.room.tombstone",
        "",
        json!({ "body": "moved", "replacement_room": replacement }),
    );
    event["sender"] = json!("@upgrader:elsewhere.example");
    event
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn joining_the_successor_goes_through_the_upgrader_server() {
    let (app, account) = room_with(
        "joining_the_successor_goes_through_the_upgrader_server",
        vec![tombstone(NEW_ROOM)],
    )
    .await;
    answer(&app, "/join/", Route::ok(json!({ "room_id": NEW_ROOM })));

    let joined = join_successor_room(&account, ROOM).await;

    assert_eq!(joined.as_deref(), Ok(NEW_ROOM));
    let sent = requests(&app, "/join/");
    assert!(sent[0].0.contains("via=elsewhere.example"), "{}", sent[0].0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_successor_the_user_is_in_is_not_joined_again() {
    let (app, account) = room_with(
        "a_successor_the_user_is_in_is_not_joined_again",
        vec![tombstone(NEW_ROOM)],
    )
    .await;
    let successor = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ NEW_ROOM: successor })).await;

    let joined = join_successor_room(&account, ROOM).await;

    assert_eq!(joined.as_deref(), Ok(NEW_ROOM));
    assert!(requests(&app, "/join/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_that_was_not_replaced_has_no_successor_to_join() {
    let (app, account) = room_with(
        "a_room_that_was_not_replaced_has_no_successor_to_join",
        vec![],
    )
    .await;

    let joined = join_successor_room(&account, ROOM).await;

    assert_eq!(joined.map_err(|error| error.code), Err(ErrorCode::Invalid));
    assert!(requests(&app, "/join/").is_empty());
}

fn versions(
    default: RoomVersionId,
    available: &[(&str, RoomVersionStability)],
) -> RoomVersionsCapability {
    let available: BTreeMap<RoomVersionId, RoomVersionStability> = available
        .iter()
        .map(|(version, stability)| {
            (
                unwrapped(RoomVersionId::try_from(*version)),
                stability.clone(),
            )
        })
        .collect();
    RoomVersionsCapability::new(default, available)
}

#[test]
fn only_a_newer_default_or_an_unstable_room_version_is_an_upgrade() {
    use RoomVersionStability::{Stable, Unstable};
    let stable = [("9", Stable), ("10", Stable), ("11", Stable)];
    let v9 = room_version_id!("9");
    let v10 = room_version_id!("10");
    let v11 = room_version_id!("11");

    assert_eq!(
        upgrade_target(&v9, &versions(v10.clone(), &stable)),
        Some(v10.clone()),
    );
    assert_eq!(upgrade_target(&v10, &versions(v10.clone(), &stable)), None);
    assert_eq!(upgrade_target(&v11, &versions(v10.clone(), &stable)), None);

    let experimental = unwrapped(RoomVersionId::try_from("org.example.5"));
    assert_eq!(
        upgrade_target(&experimental, &versions(v10.clone(), &stable)),
        Some(v10.clone()),
        "the room's version is no stable one here",
    );
    let known = [("org.example.5", Stable), ("10", Stable)];
    assert_eq!(
        upgrade_target(&experimental, &versions(v10.clone(), &known)),
        None
    );
    let known = [("org.example.5", Unstable), ("10", Stable)];
    assert_eq!(
        upgrade_target(&experimental, &versions(v10.clone(), &known)),
        Some(v10),
    );
}

async fn until_versions_answered(account: &Account) {
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    while !session.room_versions.waiting().is_empty() {
        tokio::task::yield_now().await;
    }
}

fn details_changes(app: &App) -> usize {
    let changes = app.heard.named("room_details_changed");
    changes.iter().filter(|room| *room == &json!(ROOM)).count()
}

/// `seen` is what [`details_changes`] said before the question went out. Sync
/// reports changes of its own, so a change alone doesn't mean an answer.
async fn until_details_changed(app: &App, account: &Account, seen: usize) {
    until_versions_answered(account).await;
    app.heard
        .until(|heard| {
            let changes = heard
                .iter()
                .filter(|heard| heard.name == "room_details_changed" && heard.data == json!(ROOM));
            changes.count() > seen
        })
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_admin_is_offered_the_server_default_and_upgrades_to_it() {
    let (app, account) = room_with(
        "an_admin_is_offered_the_server_default_and_upgrades_to_it",
        vec![levels(100), create_event("9")],
    )
    .await;
    let route = || capabilities("11", json!({ "9": "stable", "11": "stable" }));
    answer(&app, "/capabilities", route());

    let seen = details_changes(&app);
    assert!(details(&app, &account).await.upgrade.is_none());
    until_details_changed(&app, &account, seen).await;
    let offer = details(&app, &account).await.upgrade;

    let Some(offer) = offer else {
        panic!("no upgrade was offered");
    };
    assert_eq!(offer.current_version, "9");
    assert_eq!(offer.target_version, "11");

    answer(&app, "/capabilities", route());
    let replaced = json!({ "replacement_room": NEW_ROOM });
    answer(&app, "/upgrade", Route::ok(replaced));

    let upgraded = upgrade_room(&account, ROOM).await;

    assert_eq!(upgraded.as_deref(), Ok(NEW_ROOM));
    assert_eq!(bodies(&app, "/upgrade"), [json!({ "new_version": "11" })]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn details_show_while_the_server_has_yet_to_name_its_versions() {
    let (app, account) = room_with(
        "details_show_while_the_server_has_yet_to_name_its_versions",
        vec![levels(100), create_event("9")],
    )
    .await;
    let held = app.server.requests.hold("/capabilities");
    answer(
        &app,
        "/capabilities",
        capabilities("11", json!({ "9": "stable", "11": "stable" })),
    );

    let seen = details_changes(&app);
    assert!(details(&app, &account).await.upgrade.is_none());
    held.until_arrived().await;
    assert!(details(&app, &account).await.upgrade.is_none());
    held.release();
    until_details_changed(&app, &account, seen).await;

    assert!(details(&app, &account).await.upgrade.is_some());
    assert_eq!(requests(&app, "/capabilities").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn one_answer_of_the_server_serves_the_session() {
    let (app, account) = room_with(
        "one_answer_of_the_server_serves_the_session",
        vec![levels(100), create_event("9")],
    )
    .await;
    answer(
        &app,
        "/capabilities",
        capabilities("11", json!({ "9": "stable", "11": "stable" })),
    );
    let seen = details_changes(&app);
    details(&app, &account).await;
    until_details_changed(&app, &account, seen).await;

    details(&app, &account).await;
    details(&app, &account).await;

    assert_eq!(requests(&app, "/capabilities").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_question_is_asked_again_by_the_next_details() {
    let (app, account) = room_with(
        "a_failed_question_is_asked_again_by_the_next_details",
        vec![levels(100), create_event("9")],
    )
    .await;
    until_details_changed(&app, &account, 0).await;
    let seen = details_changes(&app);
    answer(&app, "/capabilities", server_error());
    details(&app, &account).await;
    until_versions_answered(&account).await;

    answer(
        &app,
        "/capabilities",
        capabilities("11", json!({ "9": "stable", "11": "stable" })),
    );
    details(&app, &account).await;
    until_details_changed(&app, &account, seen).await;

    assert!(details(&app, &account).await.upgrade.is_some());
    assert_eq!(requests(&app, "/capabilities").len(), 2);
    assert_eq!(details_changes(&app), seen + 1, "a failure tells nobody");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn details_asking_together_share_a_question_that_fails() {
    let (app, account) = room_with(
        "details_asking_together_share_a_question_that_fails",
        vec![levels(100), create_event("9")],
    )
    .await;
    let held = app.server.requests.hold("/capabilities");
    answer(&app, "/capabilities", server_error());
    answer(&app, "/capabilities", server_error());
    details(&app, &account).await;
    held.until_arrived().await;
    details(&app, &account).await;

    held.release();
    until_versions_answered(&account).await;
    details(&app, &account).await;
    until_versions_answered(&account).await;

    assert_eq!(requests(&app, "/capabilities").len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_upgrade_goes_by_what_the_server_says_now() {
    let (app, account) = room_with(
        "an_upgrade_goes_by_what_the_server_says_now",
        vec![levels(100), create_event("9")],
    )
    .await;
    answer(
        &app,
        "/capabilities",
        capabilities("11", json!({ "9": "stable", "11": "stable" })),
    );
    let seen = details_changes(&app);
    details(&app, &account).await;
    until_details_changed(&app, &account, seen).await;

    let newer = json!({ "9": "stable", "11": "stable", "12": "stable" });
    answer(&app, "/capabilities", capabilities("12", newer));
    let replaced = json!({ "replacement_room": NEW_ROOM });
    answer(&app, "/upgrade", Route::ok(replaced));

    assert_eq!(upgrade_room(&account, ROOM).await.as_deref(), Ok(NEW_ROOM));

    assert_eq!(bodies(&app, "/upgrade"), [json!({ "new_version": "12" })]);
    let offer = details(&app, &account).await.upgrade;
    assert_eq!(
        offer.map(|offer| offer.target_version).as_deref(),
        Some("12")
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_who_may_not_send_the_tombstone_is_offered_no_upgrade() {
    let (app, account) = room_with(
        "a_member_who_may_not_send_the_tombstone_is_offered_no_upgrade",
        vec![levels(0), create_event("9")],
    )
    .await;

    let details = details(&app, &account).await;

    assert!(details.upgrade.is_none());
    assert!(requests(&app, "/capabilities").is_empty());
    let upgraded = upgrade_room(&account, ROOM).await;
    assert_eq!(
        upgraded.map_err(|error| error.code),
        Err(ErrorCode::Invalid)
    );
    assert!(requests(&app, "/upgrade").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_replaced_room_offers_no_further_upgrade() {
    let (app, account) = room_with(
        "a_replaced_room_offers_no_further_upgrade",
        vec![levels(100), create_event("9"), tombstone(NEW_ROOM)],
    )
    .await;

    assert!(details(&app, &account).await.upgrade.is_none());
    assert!(requests(&app, "/capabilities").is_empty());
}

/// An operation that ends with its account as a whole says the same as its
/// request does: the request is asked first and has its own answer by then.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_ending_while_the_room_is_upgraded_says_that_the_session_ended() {
    let (app, account) = room_with(
        "an_account_ending_while_the_room_is_upgraded",
        vec![levels(100), create_event("9")],
    )
    .await;
    let route = || capabilities("11", json!({ "9": "stable", "11": "stable" }));
    answer(&app, "/capabilities", route());
    let seen = details_changes(&app);
    details(&app, &account).await;
    until_details_changed(&app, &account, seen).await;
    answer(&app, "/capabilities", route());
    let held = HeldAnswers::default();
    let replaced = Route::ok(json!({ "replacement_room": NEW_ROOM }));
    answer(&app, "/upgrade", replaced.held_by(&held));
    let account_ending = async {
        held.until_arrived().await;
        account.tasks().token().cancel();
    };

    let (upgraded, ()) = tokio::join!(upgrade_room(&account, ROOM), account_ending);

    assert_eq!(
        upgraded,
        Err(OpError::new(ErrorCode::SessionEnded, "Not logged in"))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_upgrade_the_server_refuses_is_forbidden() {
    let (app, account) = room_with(
        "an_upgrade_the_server_refuses_is_forbidden",
        vec![levels(100), create_event("9")],
    )
    .await;
    let route = || capabilities("11", json!({ "9": "stable", "11": "stable" }));
    answer(&app, "/capabilities", route());
    let seen = details_changes(&app);
    details(&app, &account).await;
    until_details_changed(&app, &account, seen).await;
    answer(&app, "/capabilities", route());
    answer(&app, "/upgrade", forbidden());

    let upgraded = upgrade_room(&account, ROOM).await;

    let said = "Failed to upgrade the room: the server returned an error: \
                [403 / M_FORBIDDEN] no";
    assert_eq!(upgraded, Err(OpError::new(ErrorCode::Forbidden, said)));
}
