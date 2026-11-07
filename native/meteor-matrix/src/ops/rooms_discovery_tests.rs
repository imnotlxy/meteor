use super::*;
use crate::crypto::test_server::ALICE;
use crate::runtime::testing::{App, member, new_room, state_event};
use meteor_dto::ErrorCode;
use meteor_net::testing::Route;
use ruma::directory::RoomTypeFilter;
use serde_json::{Value, json};

const ROOM: &str = "!room:localhost";
const SHORT_DEADLINE: Duration = Duration::from_millis(100);

async fn signed_in(test: &str) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    (app, account)
}

async fn joined(test: &str, state: Vec<Value>) -> (App, Arc<Account>) {
    let (app, account) = signed_in(test).await;
    let mut required = vec![member(ALICE, "join", None)];
    required.extend(state);
    app.sync_rooms(json!({ ROOM: new_room(required, false) }))
        .await;
    (app, account)
}

fn answer(app: &App, text: &'static str, route: Route) {
    app.server.state().failures.push((text, route));
}

fn server_error() -> Route {
    let body = json!({ "errcode": "M_UNKNOWN", "error": "broken" });
    Route::with_status("500 Internal Server Error", body)
}

fn error_route(status: &'static str, errcode: &str) -> Route {
    Route::with_status(status, json!({ "errcode": errcode, "error": "no" }))
}

fn requests(app: &App, text: &str) -> Vec<String> {
    let state = app.server.state();
    let lines = state.requests.iter().map(|(line, _)| line);
    lines.filter(|line| line.contains(text)).cloned().collect()
}

fn found<T>(found: Result<Option<T>, HubError>) -> T {
    match found {
        Ok(Some(found)) => found,
        Ok(None) => panic!("nothing was found"),
        Err(error) => panic!("{error:?}"),
    }
}

#[test]
fn directory_filter_limits_to_spaces_on_request() {
    let filter = directory_filter("  ", true);
    assert_eq!(filter.generic_search_term, None);
    assert_eq!(filter.room_types, vec![RoomTypeFilter::Space]);

    let filter = directory_filter(" book ", false);
    assert_eq!(filter.generic_search_term.as_deref(), Some("book"));
    assert!(filter.room_types.is_empty());
}

#[tokio::test]
async fn a_failed_user_search_is_reported_instead_of_empty() {
    let (app, account) = signed_in("a_failed_user_search_is_reported_instead_of_empty").await;
    answer(&app, "/user_directory/search", server_error());

    let searched = search_direct_chat_users(&account, "bob").await;

    assert_eq!(
        searched.map(|_| ()).map_err(|error| error.code),
        Err(ErrorCode::Server)
    );
}

#[tokio::test]
async fn a_blank_user_search_asks_nobody() {
    let (app, account) = signed_in("a_blank_user_search_asks_nobody").await;

    let searched = search_direct_chat_users(&account, "   ").await;

    assert!(searched.is_ok_and(|users| users.is_empty()));
    assert!(requests(&app, "/user_directory/").is_empty());
}

#[tokio::test]
async fn a_full_user_id_is_offered_when_its_profile_fails() {
    let (app, account) = signed_in("a_full_user_id_is_offered_when_its_profile_fails").await;
    answer(&app, "/profile/", server_error());

    let user = found(lookup_direct_chat_user(&account, "@bob:example.org").await);

    assert_eq!(user.mxid, "@bob:example.org");
    assert_eq!(user.display_name, "@bob:example.org");
    assert!(
        lookup_direct_chat_user(&account, "bob")
            .await
            .is_ok_and(|user| user.is_none())
    );
}

#[tokio::test]
async fn a_hanging_room_directory_is_given_up_on_at_the_deadline() {
    let (app, account) = signed_in("a_hanging_room_directory").await;
    let _held = app.server.requests.hold("/publicRooms");

    let searched = discover_rooms_within(&account, "", "book", false, SHORT_DEADLINE).await;

    assert_eq!(
        searched.err().map(|error| error.code),
        Some(ErrorCode::Timeout)
    );
}

#[tokio::test]
async fn a_hanging_user_directory_is_given_up_on_at_the_deadline() {
    let (app, account) = signed_in("a_hanging_user_directory").await;
    let _held = app.server.requests.hold("/user_directory/search");

    let searched = search_direct_chat_users_within(&account, "bob", SHORT_DEADLINE).await;

    assert_eq!(
        searched.err().map(|error| error.code),
        Some(ErrorCode::Timeout)
    );
}

#[tokio::test]
async fn an_exact_lookup_on_a_hanging_server_still_offers_what_was_typed() {
    let (app, account) = signed_in("an_exact_lookup_on_a_hanging_server").await;
    let _alias = app.server.requests.hold("/directory/room/");
    let _profile = app.server.requests.hold("/profile/");

    let room = lookup_room_address_within(&account, "#club:example.org", &[], SHORT_DEADLINE);
    let user = lookup_direct_chat_user_within(&account, "@bob:example.org", SHORT_DEADLINE);

    assert_eq!(found(room.await).alias, "#club:example.org");
    assert_eq!(found(user.await).mxid, "@bob:example.org");
}

#[tokio::test]
async fn a_failed_room_search_is_reported_instead_of_empty() {
    let (app, account) = signed_in("a_failed_room_search_is_reported_instead_of_empty").await;
    answer(&app, "/publicRooms", server_error());

    let searched = discover_rooms(&account, "", "book club", false).await;

    assert_eq!(
        searched.map(|_| ()).map_err(|error| error.code),
        Err(ErrorCode::Server)
    );
}

#[tokio::test]
async fn an_alias_of_a_joined_room_resolves_without_the_directory() {
    let aliases = json!({ "alias": "#club:localhost", "alt_aliases": ["#old:localhost"] });
    let (app, account) = joined(
        "an_alias_of_a_joined_room_resolves_without_the_directory",
        vec![state_event("m.room.canonical_alias", "", aliases)],
    )
    .await;

    for alias in ["#club:localhost", "#old:localhost"] {
        answer(
            &app,
            "GET /_matrix/client/v3/directory/room/",
            server_error(),
        );
        let room = found(lookup_room_address(&account, alias, &[]).await);
        app.server.state().failures.clear();

        assert_eq!(room.room_id, ROOM);
        assert_eq!(room.membership, SpaceRoomMembershipData::Joined);
    }
    assert!(requests(&app, "/directory/room/").is_empty());
}

#[tokio::test]
async fn a_room_address_is_offered_when_it_cannot_be_previewed() {
    let (_app, account) = signed_in("a_room_address_is_offered_when_it_cannot_be_previewed").await;

    let room = found(lookup_room_address(&account, "#club:example.org", &[]).await);

    assert_eq!(room.alias, "#club:example.org");
    assert_eq!(room.room_id, "");

    let room = found(lookup_room_address(&account, "!room:example.org", &[]).await);

    assert_eq!(room.room_id, "!room:example.org");
    assert!(
        lookup_room_address(&account, "book club", &[])
            .await
            .is_ok_and(|room| room.is_none())
    );
}

fn one_public_room() -> Route {
    Route::ok(json!({
        "chunk": [{
            "room_id": "!serverless",
            "name": "Club",
            "num_joined_members": 3,
            "world_readable": false,
            "guest_can_join": false,
        }],
    }))
}

#[tokio::test]
async fn rooms_from_another_directory_are_joined_through_its_server() {
    let (app, account) =
        signed_in("rooms_from_another_directory_are_joined_through_its_server").await;
    answer(&app, "/publicRooms", one_public_room());

    let rooms = discover_rooms(&account, "https://example.org/", "", false).await;

    let via = rooms.map(|rooms| rooms[0].via.clone());
    assert_eq!(via, Ok(vec!["example.org".to_owned()]));
    assert!(requests(&app, "/publicRooms")[0].contains("server=example.org"));

    answer(&app, "/publicRooms", one_public_room());

    let rooms = discover_rooms(&account, "", "", false).await;

    assert_eq!(rooms.map(|rooms| rooms[0].via.len()), Ok(0));
}

#[tokio::test]
async fn a_directory_ignoring_the_filter_still_lists_only_spaces() {
    let (app, account) = signed_in("a_directory_ignoring_the_filter_still_lists_only_spaces").await;
    answer(&app, "/publicRooms", one_public_room());

    let rooms = discover_rooms(&account, "", "", true).await;

    assert_eq!(rooms.map(|rooms| rooms.len()), Ok(0));
}

async fn join_or_knock_answered(test: &str, status: &'static str, errcode: &str) -> (App, bool) {
    let (app, account) = signed_in(test).await;
    answer(&app, "/join/", error_route(status, errcode));
    answer(
        &app,
        "/knock/",
        Route::ok(json!({ "room_id": "!asked:example.org" })),
    );

    let knocked = knock_discovered_room(
        &account,
        "!asked:example.org",
        &[],
        None,
        SpaceJoinActionData::JoinOrKnock,
    )
    .await;

    (app, knocked.is_ok())
}

#[tokio::test]
async fn only_a_refused_join_falls_back_to_knocking() {
    let cases = [
        ("forbidden", "403 Forbidden", "M_FORBIDDEN", true),
        (
            "unable",
            "400 Bad Request",
            "M_UNABLE_TO_AUTHORISE_JOIN",
            true,
        ),
        ("not_found", "404 Not Found", "M_NOT_FOUND", false),
        ("broken", "500 Internal Server Error", "M_UNKNOWN", false),
    ];
    for (name, status, errcode, knocks) in cases {
        let test = format!("only_a_refused_join_falls_back_to_knocking_{name}");

        let (app, knocked) = join_or_knock_answered(&test, status, errcode).await;

        assert_eq!(knocked, knocks, "{errcode}");
        assert_eq!(
            requests(&app, "/knock/").len(),
            usize::from(knocks),
            "{errcode}"
        );
    }
}

#[tokio::test]
async fn a_withdrawn_request_leaves_the_room() {
    let (app, account) = signed_in("a_withdrawn_request_leaves_the_room").await;
    answer(&app, "/knock/", Route::ok(json!({ "room_id": ROOM })));
    let action = SpaceJoinActionData::Knock;
    let knocked = knock_discovered_room(&account, ROOM, &[], None, action).await;
    assert!(knocked.is_ok());

    let retracted = retract_knock(&account, ROOM).await;

    assert_eq!(retracted, Ok(()));
    assert_eq!(requests(&app, "/leave").len(), 1);
    let membership = own_membership(&account, ROOM).await;
    assert_eq!(
        membership.map(|own| own.membership),
        Ok(SpaceRoomMembershipData::Left)
    );
}

#[tokio::test]
async fn nothing_to_withdraw_sends_nothing() {
    let (app, account) = joined("nothing_to_withdraw_sends_nothing", vec![]).await;

    let retracted = retract_knock(&account, ROOM).await;

    assert!(retracted.is_err());
    assert!(requests(&app, "/leave").is_empty());
}

#[tokio::test]
async fn a_room_the_account_does_not_know_has_no_membership() {
    let (_app, account) = signed_in("a_room_the_account_does_not_know_has_no_membership").await;

    let membership = own_membership(&account, ROOM).await;

    assert_eq!(
        membership.map(|own| own.membership),
        Ok(SpaceRoomMembershipData::None)
    );
}

fn on_server(user: &str) -> Value {
    member(user, "join", None)
}

#[tokio::test]
async fn routes_through_the_admin_server_then_the_most_populated_ones() {
    let power = json!({ "users": { "@admin:admin.example": 100 } });
    let (app, account) = joined(
        "routes_through_the_admin_server_then_the_most_populated_ones",
        vec![state_event("m.room.power_levels", "", power)],
    )
    .await;
    let members = [
        "@admin:admin.example",
        "@a:big.example",
        "@b:big.example",
        "@c:big.example",
        "@d:big.example",
        "@e:medium.example",
        "@f:medium.example",
        "@g:small.example",
    ];
    let mut listed: Vec<Value> = members.iter().map(|user| on_server(user)).collect();
    listed.push(on_server(ALICE));
    app.server.state().members.insert(ROOM.to_owned(), listed);

    let permalink = room_permalink(&account, ROOM).await;

    let Ok(permalink) = permalink else {
        panic!("building the permalink failed");
    };
    assert_eq!(permalink.room_id, ROOM);
    assert_eq!(permalink.alias, None);
    assert_eq!(
        permalink.via,
        ["admin.example", "big.example", "medium.example"]
    );
}

#[tokio::test]
async fn prefers_the_canonical_alias() {
    let aliases = json!({ "alias": "#club:localhost" });
    let (app, account) = joined(
        "prefers_the_canonical_alias",
        vec![state_event("m.room.canonical_alias", "", aliases)],
    )
    .await;
    let members = vec![on_server(ALICE)];
    app.server.state().members.insert(ROOM.to_owned(), members);

    let permalink = room_permalink(&account, ROOM).await;

    let Ok(permalink) = permalink else {
        panic!("building the permalink failed");
    };
    assert_eq!(permalink.alias.as_deref(), Some("#club:localhost"));
    assert_eq!(permalink.via, ["localhost"]);
}

#[tokio::test]
async fn a_link_goes_by_the_stored_members_while_offline() {
    let (app, account) = joined("a_link_goes_by_the_stored_members_while_offline", vec![]).await;
    answer(&app, "/members", server_error());

    let permalink = room_permalink(&account, ROOM).await;

    assert_eq!(
        permalink.map(|permalink| permalink.via),
        Ok(vec!["localhost".to_owned()])
    );
}
