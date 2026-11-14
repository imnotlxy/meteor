use super::*;
use crate::crypto::test_server::ALICE;
use crate::runtime::testing::{App, member, new_room, state_event};
use meteor_net::testing::Route;
use ruma::room::RestrictedSummary;
use serde_json::{Value, json};

const SPACE: &str = "!space:localhost";
const SUB: &str = "!sub:localhost";
const ROOM: &str = "!room:localhost";
const OTHER: &str = "!other:localhost";

fn create_space_event() -> Value {
    let content = json!({ "creator": ALICE, "room_version": "10", "type": "m.space" });
    state_event("m.room.create", "", content)
}

fn child(room: &str, order: Option<&str>) -> Value {
    let mut content = json!({ "via": ["localhost"] });
    if let Some(order) = order {
        content["order"] = json!(order);
    }
    state_event("m.space.child", room, content)
}

fn admin_levels() -> Value {
    state_event(
        "m.room.power_levels",
        "",
        json!({ "users": { ALICE: 100 } }),
    )
}

fn a_space(name: &str, extra: Vec<Value>) -> Value {
    let mut state = vec![
        member(ALICE, "join", None),
        create_space_event(),
        state_event("m.room.name", "", json!({ "name": name })),
        admin_levels(),
    ];
    state.extend(extra);
    new_room(state, false)
}

fn a_room(extra: Vec<Value>) -> Value {
    let mut state = vec![member(ALICE, "join", None), admin_levels()];
    state.extend(extra);
    new_room(state, false)
}

async fn signed_in(test: &str) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    (app, account)
}

fn answer(app: &App, text: &'static str, route: Route) {
    app.server.state().failures.push((text, route));
}

fn requests(app: &App, text: &str) -> Vec<(String, Value)> {
    let state = app.server.state();
    let matching = state.requests.iter();
    matching
        .filter(|(line, _)| line.contains(text))
        .cloned()
        .collect()
}

fn unwrapped<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn entry(room: &str, name: &str, children: Value) -> Value {
    json!({
        "room_id": room,
        "name": name,
        "num_joined_members": 3,
        "world_readable": false,
        "guest_can_join": false,
        "join_rule": "public",
        "children_state": children,
    })
}

fn stripped_child(room: &str, order: Option<&str>, at: u64) -> Value {
    let mut content = json!({ "via": ["elsewhere.example"], "suggested": true });
    if let Some(order) = order {
        content["order"] = json!(order);
    }
    json!({
        "type": "m.space.child",
        "state_key": room,
        "sender": ALICE,
        "origin_server_ts": at,
        "content": content,
    })
}

fn page(rooms: Vec<Value>, next_batch: Option<&str>) -> Route {
    let mut body = json!({ "rooms": rooms });
    if let Some(next_batch) = next_batch {
        body["next_batch"] = json!(next_batch);
    }
    Route::ok(body)
}

async fn until_list(app: &App, ready: impl Fn(&Value) -> bool) -> Value {
    app.heard
        .until(|heard| {
            let latest = heard.iter().rfind(|heard| heard.name == "space_room_list");
            latest.is_some_and(|heard| ready(&heard.data))
        })
        .await;
    let lists = app.heard.named("space_room_list");
    match lists.last() {
        Some(list) => list.clone(),
        None => panic!("no list was told of"),
    }
}

fn room_ids(list: &Value) -> Vec<String> {
    let rooms = list["rooms"].as_array().cloned().unwrap_or_default();
    let ids = rooms.iter().map(|room| room["roomId"].as_str());
    ids.flatten().map(str::to_owned).collect()
}

fn loaded(list: &Value) -> bool {
    list["isLoading"] == false
}

#[test]
fn join_action_follows_the_join_rule() {
    let action = |rule: JoinRuleSummary| join_action(join_rule_data(&rule));

    assert_eq!(action(JoinRuleSummary::Public), SpaceJoinActionData::Join);
    assert_eq!(
        action(JoinRuleSummary::Restricted(RestrictedSummary::new(vec![]))),
        SpaceJoinActionData::Join
    );
    assert_eq!(
        action(JoinRuleSummary::KnockRestricted(RestrictedSummary::new(
            vec![]
        ))),
        SpaceJoinActionData::JoinOrKnock
    );
    assert_eq!(action(JoinRuleSummary::Knock), SpaceJoinActionData::Knock);
    assert_eq!(
        action(JoinRuleSummary::Invite),
        SpaceJoinActionData::Unavailable
    );
    assert_eq!(
        action(JoinRuleSummary::Private),
        SpaceJoinActionData::Unavailable
    );
}

#[test]
fn membership_distinguishes_unknown_rooms() {
    assert_eq!(membership_data(None), SpaceRoomMembershipData::None);
    assert_eq!(
        membership_data(Some(&MembershipState::Join)),
        SpaceRoomMembershipData::Joined
    );
    assert_eq!(
        membership_data(Some(&MembershipState::Leave)),
        SpaceRoomMembershipData::Left
    );
}

#[test]
fn leaving_always_includes_the_space() {
    let rooms = rooms_to_leave(SPACE, vec![ROOM.to_owned()]);

    assert!(rooms.contains(SPACE));
    assert!(rooms.contains(ROOM));
    assert_eq!(rooms.len(), 2);
}

fn power_levels_json(is_public: bool) -> Value {
    serde_json::to_value(space_power_levels(is_public)).unwrap_or_default()
}

#[test]
fn space_timeline_is_read_only() {
    let private = power_levels_json(false);
    assert_eq!(private["events_default"], 100);
    assert_eq!(private["invite"], 50);

    assert_eq!(power_levels_json(true)["invite"], 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_spaces_nothing_contains_are_at_the_top() {
    let (app, account) = signed_in("only_spaces_nothing_contains_are_at_the_top").await;

    app.sync_rooms(json!({
        SPACE: a_space("Top", vec![child(SUB, None), child(ROOM, None)]),
        SUB: a_space("Sub", vec![]),
        ROOM: a_room(vec![]),
    }))
    .await;

    let spaces = unwrapped(space_list(&account).await);
    let names: Vec<&str> = spaces.iter().map(|space| space.name.as_str()).collect();
    assert_eq!(names, ["Top"]);
    assert_eq!(spaces[0].children_count, 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn spaces_containing_each_other_do_not_vanish() {
    let (app, account) = signed_in("spaces_containing_each_other_do_not_vanish").await;

    app.sync_rooms(json!({
        SPACE: a_space("One", vec![child(SUB, None)]),
        SUB: a_space("Two", vec![child(SPACE, None)]),
    }))
    .await;

    assert!(!unwrapped(space_list(&account).await).is_empty());
}

async fn until_top_level_named(app: &App, name: &str) {
    app.heard
        .until(|heard| {
            let latest = heard.iter().rfind(|heard| heard.name == "space_list");
            latest.is_some_and(|heard| heard.data[0]["name"] == name)
        })
        .await;
}

async fn until_top_level_empty(app: &App) {
    app.heard
        .until(|heard| {
            let latest = heard.iter().rfind(|heard| heard.name == "space_list");
            latest.is_some_and(|heard| heard.data == json!([]))
        })
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_space_the_user_left_goes_from_the_top_level() {
    let (app, _account) = signed_in("a_space_the_user_left_goes_from_the_top_level").await;
    app.sync_rooms(json!({ SPACE: a_space("Top", vec![]) }))
        .await;
    until_top_level_named(&app, "Top").await;

    let left = member(ALICE, "leave", None);
    let update = json!({ "required_state": [left], "timeline": [] });
    app.sync_rooms(json!({ SPACE: update })).await;

    until_top_level_empty(&app).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_forgotten_space_goes_from_the_top_level() {
    let (app, account) = signed_in("a_forgotten_space_goes_from_the_top_level").await;
    app.sync_rooms(json!({ SPACE: a_space("Top", vec![]) }))
        .await;
    until_top_level_named(&app, "Top").await;

    let session = unwrapped(session_of(&account));
    unwrapped(
        session
            .rooms
            .forget_room(unwrapped(parse_room(SPACE)))
            .await,
    );

    until_top_level_empty(&app).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_top_level_is_told_of_only_when_it_changes() {
    let (app, _account) = signed_in("the_top_level_is_told_of_only_when_it_changes").await;
    app.sync_rooms(json!({ SPACE: a_space("Top", vec![]) }))
        .await;
    until_top_level_named(&app, "Top").await;
    let told = app.heard.named("space_list").len();

    let same_name = state_event("m.room.name", "", json!({ "name": "Top" }));
    let update = json!({ "required_state": [same_name], "timeline": [] });
    app.sync_rooms(json!({ SPACE: update })).await;
    let renamed = state_event("m.room.name", "", json!({ "name": "Renamed" }));
    let update = json!({ "required_state": [renamed], "timeline": [] });
    app.sync_rooms(json!({ SPACE: update })).await;

    until_top_level_named(&app, "Renamed").await;
    assert_eq!(app.heard.named("space_list").len(), told + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_open_space_lists_its_children_in_their_order() {
    let (app, account) = signed_in("an_open_space_lists_its_children_in_their_order").await;
    app.sync_rooms(json!({
        SPACE: a_space("Top", vec![]),
        ROOM: a_room(vec![]),
    }))
    .await;
    let children = json!([
        stripped_child(ROOM, Some("b"), 1),
        stripped_child(OTHER, Some("a"), 2),
    ]);
    let rooms = vec![
        entry(SPACE, "Top", children),
        entry(ROOM, "Room", json!([])),
        entry(OTHER, "Other", json!([])),
    ];
    answer(&app, "/hierarchy", page(rooms, None));

    let opened = unwrapped(open_space_room_list(&account, SPACE).await);
    assert!(opened.is_loading);

    let list = until_list(&app, loaded).await;
    assert_eq!(room_ids(&list), [OTHER, ROOM]);
    assert_eq!(list["endReached"], true);
    assert_eq!(list["canManageChildren"], true);
    assert_eq!(list["rooms"][1]["membership"], "joined");
    assert_eq!(list["rooms"][0]["membership"], "none");
    assert_eq!(list["rooms"][0]["via"], json!(["elsewhere.example"]));
    assert_eq!(list["rooms"][0]["suggested"], true);
    assert_eq!(list["rooms"][0]["joinAction"], "join");
    assert_eq!(list["rooms"][0]["joinedMembersCount"], 3);
    let sent = requests(&app, "/hierarchy");
    assert!(sent[0].0.contains("max_depth=1"), "{}", sent[0].0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn pages_add_up_until_the_end() {
    let (app, account) = signed_in("pages_add_up_until_the_end").await;
    let first = vec![
        entry(SPACE, "Top", json!([])),
        entry(ROOM, "Room", json!([])),
    ];
    answer(&app, "/hierarchy", page(first, Some("next")));
    unwrapped(open_space_room_list(&account, SPACE).await);
    let list = until_list(&app, loaded).await;
    assert_eq!(list["endReached"], false);
    answer(
        &app,
        "from=next",
        page(vec![entry(OTHER, "Other", json!([]))], None),
    );

    let paginated = paginate_space_room_list(&account, SPACE).await;

    assert_eq!(paginated, Ok(()));
    let list = until_list(&app, |list| list["endReached"] == true).await;
    assert_eq!(room_ids(&list), [ROOM, OTHER]);

    assert_eq!(paginate_space_room_list(&account, SPACE).await, Ok(()));
    assert_eq!(requests(&app, "/hierarchy").len(), 2, "the end was reached");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_child_on_a_later_page_keeps_what_the_space_said_of_it() {
    let (app, account) = signed_in("a_child_on_a_later_page_keeps_what_the_space_said_of_it").await;
    let children = json!([
        stripped_child(ROOM, None, 1),
        stripped_child(OTHER, None, 2),
    ]);
    let first = vec![
        entry(SPACE, "Top", children),
        entry(ROOM, "Room", json!([])),
    ];
    answer(&app, "/hierarchy", page(first, Some("next")));
    unwrapped(open_space_room_list(&account, SPACE).await);
    until_list(&app, loaded).await;
    let second = vec![entry(OTHER, "Other", json!([]))];
    answer(&app, "from=next", page(second, None));

    let paginated = paginate_space_room_list(&account, SPACE).await;

    assert_eq!(paginated, Ok(()));
    let list = until_list(&app, |list| list["endReached"] == true).await;
    assert_eq!(room_ids(&list), [ROOM, OTHER]);
    assert_eq!(list["rooms"][1]["via"], json!(["elsewhere.example"]));
    assert_eq!(list["rooms"][1]["suggested"], true);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reload_forgets_what_the_space_said_of_its_children() {
    let (app, account) = signed_in("a_reload_forgets_what_the_space_said_of_its_children").await;
    let children = json!([stripped_child(ROOM, None, 1)]);
    let first = vec![
        entry(SPACE, "Top", children),
        entry(ROOM, "Room", json!([])),
    ];
    answer(&app, "/hierarchy", page(first, None));
    unwrapped(open_space_room_list(&account, SPACE).await);
    let list = until_list(&app, loaded).await;
    assert_eq!(list["rooms"][0]["via"], json!(["elsewhere.example"]));

    let without_state = vec![entry(ROOM, "Room", json!([]))];
    answer(&app, "/hierarchy", page(without_state, None));
    assert_eq!(reload_space_room_list(&account, SPACE).await, Ok(()));

    let list = until_list(&app, |list| {
        loaded(list) && list["rooms"][0]["via"] == json!([])
    })
    .await;
    assert_eq!(list["rooms"][0]["suggested"], false);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_to_a_replaced_listing_is_dropped() {
    let (app, account) = signed_in("an_answer_to_a_replaced_listing_is_dropped").await;
    let stale = vec![
        entry(SPACE, "Top", json!([])),
        entry(ROOM, "Stale", json!([])),
    ];
    let held = app.server.requests.hold("/hierarchy");
    answer(&app, "/hierarchy", page(stale, None));
    unwrapped(open_space_room_list(&account, SPACE).await);
    held.until_arrived().await;
    let session = unwrapped(session_of(&account));
    let epoch = restart_list(&account, &session, &unwrapped(parse_room(SPACE))).await;
    assert!(epoch.is_some());

    held.release();
    let fresh = vec![
        entry(SPACE, "Top", json!([])),
        entry(OTHER, "Fresh", json!([])),
    ];
    answer(&app, "/hierarchy", page(fresh, None));
    let reloaded = reload_space_room_list(&account, SPACE).await;

    assert_eq!(reloaded, Ok(()));
    let list = until_list(&app, loaded).await;
    assert_eq!(room_ids(&list), [OTHER]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_list_opened_twice_takes_two_closes() {
    let (app, account) = signed_in("a_list_opened_twice_takes_two_closes").await;
    answer(
        &app,
        "/hierarchy",
        page(vec![entry(SPACE, "Top", json!([]))], None),
    );
    unwrapped(open_space_room_list(&account, SPACE).await);
    until_list(&app, loaded).await;
    unwrapped(open_space_room_list(&account, SPACE).await);

    assert_eq!(close_space_room_list(&account, SPACE).await, Ok(()));
    assert_eq!(paginate_space_room_list(&account, SPACE).await, Ok(()));

    assert_eq!(close_space_room_list(&account, SPACE).await, Ok(()));
    let closed = paginate_space_room_list(&account, SPACE).await;
    assert_eq!(closed.map_err(|error| error.code), Err(ErrorCode::NotFound));
    assert_eq!(
        requests(&app, "/hierarchy").len(),
        1,
        "opening twice loads once"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_open_list_follows_the_membership_of_its_rooms() {
    let (app, account) = signed_in("an_open_list_follows_the_membership_of_its_rooms").await;
    let rooms = vec![
        entry(SPACE, "Top", json!([])),
        entry(ROOM, "Room", json!([])),
    ];
    answer(&app, "/hierarchy", page(rooms, None));
    unwrapped(open_space_room_list(&account, SPACE).await);
    until_list(&app, loaded).await;

    app.sync_rooms(json!({ ROOM: a_room(vec![]) })).await;

    let list = until_list(&app, |list| list["rooms"][0]["membership"] == "joined").await;
    assert_eq!(room_ids(&list), [ROOM]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_page_is_reported_and_ends_the_loading() {
    let (app, account) = signed_in("a_failed_page_is_reported_and_ends_the_loading").await;
    answer(
        &app,
        "/hierarchy",
        page(vec![entry(SPACE, "Top", json!([]))], Some("next")),
    );
    unwrapped(open_space_room_list(&account, SPACE).await);
    until_list(&app, loaded).await;
    let refused = json!({ "errcode": "M_FORBIDDEN", "error": "no" });
    let route = Route::with_status("403 Forbidden", refused);
    answer(&app, "from=next", route);

    let paginated = paginate_space_room_list(&account, SPACE).await;

    assert_eq!(
        paginated.map_err(|error| error.code),
        Err(ErrorCode::Forbidden)
    );
    let list = until_list(&app, loaded).await;
    assert_eq!(list["isLoading"], false);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_list_of_an_ended_session_is_gone() {
    let (app, account) = signed_in("a_list_of_an_ended_session_is_gone").await;
    let held = app.server.requests.hold("/hierarchy");
    unwrapped(open_space_room_list(&account, SPACE).await);
    held.until_arrived().await;

    account.tasks().token().cancel();

    held.until_hung_up().await;
}

async fn joining_answered(test: &str, status: &'static str, errcode: &str) -> (App, bool) {
    let (app, account) = signed_in(test).await;
    let body = json!({ "errcode": errcode, "error": "no" });
    answer(&app, "/join/", Route::with_status(status, body));
    answer(&app, "/knock/", Route::ok(json!({ "room_id": ROOM })));

    let joined = join_space_room(&account, ROOM, &[], SpaceJoinActionData::JoinOrKnock).await;

    let knocked = joined == Ok(JoinSpaceRoomOutcomeData::Knocked);
    (app, knocked)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_join_asks_to_join_instead() {
    let (app, knocked) = joining_answered(
        "a_refused_join_asks_to_join_instead",
        "403 Forbidden",
        "M_FORBIDDEN",
    )
    .await;

    assert!(knocked);
    assert_eq!(requests(&app, "/knock/").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_join_that_failed_for_another_reason_does_not_knock() {
    let (app, knocked) = joining_answered(
        "a_join_that_failed_for_another_reason_does_not_knock",
        "404 Not Found",
        "M_NOT_FOUND",
    )
    .await;

    assert!(!knocked);
    assert!(requests(&app, "/knock/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_needing_an_invite_is_not_tried() {
    let (app, account) = signed_in("a_room_needing_an_invite_is_not_tried").await;

    let joined = join_space_room(&account, ROOM, &[], SpaceJoinActionData::Unavailable).await;

    assert_eq!(
        joined.map_err(|error| error.code),
        Err(ErrorCode::Forbidden)
    );
    assert!(requests(&app, "/join/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invalid_room_id_does_not_stop_adding_the_others() {
    let (app, account) = signed_in("an_invalid_room_id_does_not_stop_adding_the_others").await;
    app.sync_rooms(json!({
        SPACE: a_space("Top", vec![]),
        ROOM: a_room(vec![]),
    }))
    .await;

    let added = add_rooms_to_space(
        &account,
        SPACE,
        vec!["not-a-room-id".to_owned(), ROOM.to_owned()],
    )
    .await;

    let added = unwrapped(added);
    assert_eq!(added.added_room_ids, [ROOM]);
    assert_eq!(added.failed_room_ids, ["not-a-room-id"]);
    assert_eq!(added.error_code, Some(ErrorCode::Invalid));
    assert_eq!(
        requests(&app, "/state/m.space.child/")[0].1,
        json!({ "via": ["localhost"] }),
    );
    assert_eq!(
        requests(&app, "/state/m.space.parent/")[0].1,
        json!({ "via": ["localhost"] }),
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_child_the_user_may_not_edit_is_still_added() {
    let (app, account) = signed_in("a_child_the_user_may_not_edit_is_still_added").await;
    let no_rights = state_event("m.room.power_levels", "", json!({ "users": { ALICE: 0 } }));
    let mut child_state = vec![member(ALICE, "join", None), no_rights];
    child_state.push(state_event("m.room.name", "", json!({ "name": "Theirs" })));
    app.sync_rooms(json!({
        SPACE: a_space("Top", vec![]),
        ROOM: new_room(child_state, false),
    }))
    .await;

    let added = add_rooms_to_space(&account, SPACE, vec![ROOM.to_owned()]).await;

    assert_eq!(unwrapped(added).added_room_ids, [ROOM]);
    assert!(requests(&app, "/state/m.space.parent/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_space_is_created_with_the_type_and_counts_as_joined() {
    let (app, account) =
        signed_in("a_new_space_is_created_with_the_type_and_counts_as_joined").await;
    let new = NewSpace {
        name: "  Top ".to_owned(),
        topic: None,
        alias: None,
        is_public: false,
        avatar_content_type: None,
        avatar: Vec::new(),
    };

    let created = unwrapped(create_space(&account, new).await);

    let sent = requests(&app, "/createRoom");
    assert_eq!(sent[0].1["creation_content"]["type"], "m.space");
    assert_eq!(sent[0].1["name"], "Top");
    let session = unwrapped(session_of(&account));
    let membership = session
        .rooms
        .membership(unwrapped(parse_room(&created)))
        .await;
    assert_eq!(unwrapped(membership), Some(MembershipState::Join));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_nameless_space_is_refused() {
    let (app, account) = signed_in("a_nameless_space_is_refused").await;
    let new = NewSpace {
        name: "   ".to_owned(),
        topic: None,
        alias: None,
        is_public: true,
        avatar_content_type: None,
        avatar: Vec::new(),
    };

    let created = create_space(&account, new).await;

    assert_eq!(created.map_err(|error| error.code), Err(ErrorCode::Invalid));
    assert!(requests(&app, "/createRoom").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn leaving_goes_from_the_bottom_up_and_ends_with_the_space() {
    let (app, account) = signed_in("leaving_goes_from_the_bottom_up_and_ends_with_the_space").await;
    app.sync_rooms(json!({
        SPACE: a_space("Top", vec![child(SUB, None)]),
        SUB: a_space("Sub", vec![child(ROOM, None)]),
        ROOM: a_room(vec![]),
        OTHER: a_room(vec![]),
    }))
    .await;

    let preview = unwrapped(leave_space_preview(&account, SPACE).await);
    let rooms: Vec<&str> = preview
        .iter()
        .map(|room| room.room.room_id.as_str())
        .collect();
    assert_eq!(rooms, [ROOM, SUB, SPACE]);
    assert!(preview.iter().all(|room| room.is_last_owner));

    let left = leave_space(&account, SPACE, vec![ROOM.to_owned()]).await;

    assert_eq!(left, Ok(()));
    let order: Vec<String> = requests(&app, "/leave")
        .into_iter()
        .map(|(line, _)| line)
        .collect();
    assert_eq!(order.len(), 2, "{order:?}");
    assert!(order[0].contains(ROOM), "{order:?}");
    assert!(order[1].contains(SPACE), "{order:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn another_admin_means_the_user_is_not_the_last_owner() {
    let (app, account) = signed_in("another_admin_means_the_user_is_not_the_last_owner").await;
    let bob = "@bob:localhost";
    let levels = json!({ "users": { ALICE: 100, bob: 100 } });
    let room = new_room(
        vec![
            member(ALICE, "join", None),
            member(bob, "join", None),
            create_space_event(),
            state_event("m.room.power_levels", "", levels),
        ],
        false,
    );
    app.sync_rooms(json!({ SPACE: room })).await;
    let members = vec![member(ALICE, "join", None), member(bob, "join", None)];
    app.server.state().members.insert(SPACE.to_owned(), members);

    let preview = unwrapped(leave_space_preview(&account, SPACE).await);

    assert!(!preview[0].is_last_owner);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unknown_space_is_not_left() {
    let (_app, account) = signed_in("an_unknown_space_is_not_left").await;

    let left = leave_space(&account, SPACE, Vec::new()).await;

    assert_eq!(left.map_err(|error| error.code), Err(ErrorCode::NotFound));
}

/// `/hierarchy` names the avatar of an invite the store holds back when the
/// user's settings hide invite avatars.
#[test]
fn an_invite_takes_the_avatar_the_store_has_for_it() {
    let listed = SpaceRoomData {
        room_id: ROOM.to_owned(),
        name: "Room".to_owned(),
        canonical_alias: None,
        topic: None,
        avatar_url: Some("mxc://localhost/avatar".to_owned()),
        is_space: false,
        joined_members_count: 2,
        children_count: 0,
        membership: SpaceRoomMembershipData::None,
        join_rule: SpaceJoinRuleData::Invite,
        join_action: join_action(SpaceJoinRuleData::Invite),
        suggested: false,
        via: Vec::new(),
    };
    let known = |membership: MembershipState| KnownRoom {
        room_id: RoomId::parse(ROOM).unwrap_or_else(|error| panic!("{error}")),
        display_name: "Room".to_owned(),
        canonical_alias: None,
        topic: None,
        avatar: None,
        is_space: false,
        joined_count: 2,
        children_count: 0,
        membership,
        join_rule: None,
        is_outdated_version: false,
    };

    let invited = with_known(listed.clone(), Some(&known(MembershipState::Invite)));
    let joined = with_known(listed, Some(&known(MembershipState::Join)));

    assert_eq!(invited.avatar_url, None);
    assert_eq!(joined.avatar_url.as_deref(), Some("mxc://localhost/avatar"));
}
