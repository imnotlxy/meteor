use super::*;
use crate::accounts::SyncPolicy;
use crate::crypto::test_server::ALICE;
use crate::runtime::testing::{App, member, new_room, state_event};
use meteor_dto::ErrorCode;
use meteor_net::RetryWatch;
use meteor_net::testing::{HeldAnswers, Route};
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

fn forbidden() -> Route {
    error_route("403 Forbidden", "M_FORBIDDEN")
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_user_search_is_reported_instead_of_empty() {
    let (app, account) = signed_in("a_failed_user_search_is_reported_instead_of_empty").await;
    answer(&app, "/user_directory/search", forbidden());

    let searched = search_direct_chat_users(&account, "bob", &RetryWatch::default()).await;

    assert_eq!(
        searched.map(|_| ()).map_err(|error| error.code),
        Err(ErrorCode::Forbidden)
    );
    assert_eq!(requests(&app, "/user_directory/search").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_blank_user_search_asks_nobody() {
    let (app, account) = signed_in("a_blank_user_search_asks_nobody").await;

    let searched = search_direct_chat_users(&account, "   ", &RetryWatch::default()).await;

    assert!(searched.is_ok_and(|users| users.is_empty()));
    assert!(requests(&app, "/user_directory/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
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

/// What a server in trouble says, with the time it asks for where it does.
fn passing_troubles() -> [(&'static str, Route); 4] {
    let limited = |body| Route::with_status("429 Too Many Requests", body);
    [
        (
            "unavailable",
            Route::with_status("503 Service Unavailable", json!({})),
        ),
        (
            "limited",
            limited(json!({ "errcode": "M_LIMIT_EXCEEDED", "retry_after_ms": 1 })),
        ),
        ("limited_by_a_proxy", limited(json!({}))),
        ("disconnected", Route::hang_up()),
    ]
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_search_outlasts_passing_trouble() {
    for (name, trouble) in passing_troubles() {
        let (app, account) = signed_in(&format!("a_room_search_outlasts_{name}")).await;
        answer(&app, "/publicRooms", trouble);
        answer(&app, "/publicRooms", one_public_room());

        let rooms = discover_rooms(&account, "", "book", false, &RetryWatch::default()).await;

        assert_eq!(rooms.map(|rooms| rooms.len()), Ok(1), "{name}");
        assert_eq!(requests(&app, "/publicRooms").len(), 2, "{name}");
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_user_search_outlasts_passing_trouble() {
    let found = Route::ok(json!({
        "limited": false,
        "results": [{ "user_id": "@bob:example.org" }],
    }));
    for (name, trouble) in passing_troubles() {
        let (app, account) = signed_in(&format!("a_user_search_outlasts_{name}")).await;
        answer(&app, "/user_directory/search", trouble);
        answer(&app, "/user_directory/search", found.clone());

        let users = search_direct_chat_users(&account, "bob", &RetryWatch::default()).await;

        assert_eq!(users.map(|users| users.len()), Ok(1), "{name}");
        assert_eq!(requests(&app, "/user_directory/search").len(), 2, "{name}");
    }
}

fn always_limited(app: &App, text: &str) {
    let body = json!({ "errcode": "M_LIMIT_EXCEEDED", "retry_after_ms": 1 });
    let limited = Route::with_status("429 Too Many Requests", body);
    app.server.state().outages.push((text.to_owned(), limited));
}

async fn until_asked_twice(app: &App, text: &str) {
    while requests(app, text).len() < 2 {
        tokio::task::yield_now().await;
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_dropped_search_asks_no_more() {
    let (app, account) = signed_in("a_dropped_search_asks_no_more").await;
    always_limited(&app, "/publicRooms");
    let searching = tokio::spawn({
        let account = account.clone();
        async move { discover_rooms(&account, "", "book", false, &RetryWatch::default()).await }
    });
    until_asked_twice(&app, "/publicRooms").await;

    searching.abort();
    assert!(searching.await.is_err_and(|error| error.is_cancelled()));
    let asked = requests(&app, "/publicRooms").len();

    // It waited a millisecond between attempts, so these would be seen.
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(requests(&app, "/publicRooms").len(), asked);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_search_ends_with_the_account() {
    let (app, account) = signed_in("a_search_ends_with_the_account").await;
    always_limited(&app, "/user_directory/search");
    let searching = tokio::spawn({
        let account = account.clone();
        async move { search_direct_chat_users(&account, "bob", &RetryWatch::default()).await }
    });
    while requests(&app, "/user_directory/search").is_empty() {
        tokio::task::yield_now().await;
    }

    account.tasks().token().cancel();

    assert!(searching.await.is_ok_and(|searched| searched.is_err()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_search_ends_with_a_logout() {
    let (app, account) = signed_in("a_search_ends_with_a_logout").await;
    always_limited(&app, "/user_directory/search");
    let searching = tokio::spawn({
        let account = account.clone();
        async move { search_direct_chat_users(&account, "bob", &RetryWatch::default()).await }
    });
    while requests(&app, "/user_directory/search").is_empty() {
        tokio::task::yield_now().await;
    }

    app.manager.logout(&app.issued()).await;

    assert!(searching.await.is_ok_and(|searched| searched.is_err()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_search_of_an_account_left_in_a_switch_ends_with_it() {
    let app = App::start_under(
        "a_search_of_an_account_left_in_a_switch_ends_with_it",
        SyncPolicy::ForegroundOnly,
    )
    .await;
    let account = app.login("alice").await;
    always_limited(&app, "/user_directory/search");
    let searching = tokio::spawn({
        let account = account.clone();
        async move { search_direct_chat_users(&account, "bob", &RetryWatch::default()).await }
    });
    while requests(&app, "/user_directory/search").is_empty() {
        tokio::task::yield_now().await;
    }

    app.login("bob").await;

    assert!(searching.await.is_ok_and(|searched| searched.is_err()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failing_search_tells_its_watcher_and_still_answers() {
    let (app, account) = signed_in("a_failing_search_tells_its_watcher_and_still_answers").await;
    answer(
        &app,
        "/user_directory/search",
        Route::with_status("503 Service Unavailable", json!({})),
    );
    answer(
        &app,
        "/user_directory/search",
        Route::ok(json!({ "results": [], "limited": false })),
    );
    let heard = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let watch = RetryWatch::new({
        let heard = heard.clone();
        move |_| {
            heard.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
    });

    let users = search_direct_chat_users(&account, "bob", &watch).await;

    assert!(users.is_ok_and(|users| users.is_empty()));
    assert_eq!(heard.load(std::sync::atomic::Ordering::SeqCst), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_search_the_server_sits_on_moves_on_to_the_next_attempt() {
    let (app, account) = signed_in("a_search_the_server_sits_on_moves_on").await;
    let never_released = HeldAnswers::default();
    let answered = json!({ "results": [], "limited": false });
    answer(
        &app,
        "/user_directory/search",
        Route::ok(json!({})).held_by(&never_released),
    );
    answer(&app, "/user_directory/search", Route::ok(answered));

    let users = search_direct_chat_users(&account, "bob", &RetryWatch::default()).await;

    assert!(users.is_ok_and(|users| users.is_empty()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lookup_outlasts_passing_trouble() {
    let (app, account) = signed_in("a_lookup_outlasts_passing_trouble").await;
    let body = json!({ "room_id": "!club:example.org", "servers": [] });
    answer(
        &app,
        "/directory/room/",
        Route::with_status("503 Service Unavailable", json!({})),
    );
    answer(&app, "/directory/room/", Route::ok(body));
    answer(
        &app,
        "/summary",
        Route::with_status("503 Service Unavailable", json!({})),
    );
    let summary = json!({
        "room_id": "!club:example.org",
        "name": "Book Club",
        "num_joined_members": 3,
        "world_readable": false,
        "guest_can_join": false,
        "join_rule": "public",
    });
    answer(&app, "/summary", Route::ok(summary));

    let room = lookup_room_address(&account, "#club:example.org", &[]).await;

    assert_eq!(found(room).name, "Book Club");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lookup_while_disconnected_offers_what_was_typed_at_once() {
    let (app, account) = signed_in("a_lookup_while_disconnected").await;
    answer(&app, "/directory/room/", Route::hang_up());

    let room = lookup_room_address(&account, "#club:example.org", &[]).await;

    assert_eq!(found(room).alias, "#club:example.org");
    assert_eq!(requests(&app, "/directory/room/").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_user_lookup_outlasts_passing_trouble_and_shows_who_it_is() {
    let (app, account) = signed_in("a_user_lookup_outlasts_passing_trouble").await;
    answer(
        &app,
        "/profile/",
        Route::with_status("503 Service Unavailable", json!({})),
    );
    app.server.state().requires_auth_for_profiles = true;
    app.server.state().rooms_api = Some(Box::new(|line, _| {
        line.contains("/profile/")
            .then(|| Route::ok(json!({ "displayname": "Bob" })))
    }));

    let user = lookup_direct_chat_user(&account, "@bob:example.org").await;

    assert_eq!(found(user).display_name, "Bob");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_join_outlasts_a_failing_server_but_reports_a_refusal() {
    let (app, account) = signed_in("a_join_outlasts_a_failing_server").await;
    let room = "!asked:example.org";
    answer(
        &app,
        "/join/",
        Route::with_status("503 Service Unavailable", json!({})),
    );
    answer(&app, "/join/", Route::ok(json!({ "room_id": room })));

    let joined = join_discovered_room(&account, room, &[]).await;

    assert_eq!(joined.as_deref(), Ok(room));
    assert_eq!(requests(&app, "/join/").len(), 2);

    answer(&app, "/join/", forbidden());
    let joined = join_discovered_room(&account, room, &[]).await;
    assert_eq!(
        joined.map(|_| ()).map_err(|error| error.code),
        Err(ErrorCode::Forbidden)
    );
    assert_eq!(requests(&app, "/join/").len(), 3);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_exact_lookup_on_a_hanging_server_still_offers_what_was_typed() {
    let (app, account) = signed_in("an_exact_lookup_on_a_hanging_server").await;
    let _alias = app.server.requests.hold("/directory/room/");
    let _profile = app.server.requests.hold("/profile/");

    let room = lookup_room_address_within(&account, "#club:example.org", &[], SHORT_DEADLINE);
    let user = lookup_direct_chat_user_within(&account, "@bob:example.org", SHORT_DEADLINE);

    assert_eq!(found(room.await).alias, "#club:example.org");
    assert_eq!(found(user.await).mxid, "@bob:example.org");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_room_search_is_reported_instead_of_empty() {
    let (app, account) = signed_in("a_failed_room_search_is_reported_instead_of_empty").await;
    answer(&app, "/publicRooms", forbidden());

    let searched = discover_rooms(&account, "", "book club", false, &RetryWatch::default()).await;

    assert_eq!(
        searched.map(|_| ()).map_err(|error| error.code),
        Err(ErrorCode::Forbidden)
    );
    assert_eq!(requests(&app, "/publicRooms").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn rooms_from_another_directory_are_joined_through_its_server() {
    let (app, account) =
        signed_in("rooms_from_another_directory_are_joined_through_its_server").await;
    answer(&app, "/publicRooms", one_public_room());

    let rooms = discover_rooms(
        &account,
        "https://example.org/",
        "",
        false,
        &RetryWatch::default(),
    )
    .await;

    let via = rooms.map(|rooms| rooms[0].via.clone());
    assert_eq!(via, Ok(vec!["example.org".to_owned()]));
    assert!(requests(&app, "/publicRooms")[0].contains("server=example.org"));

    answer(&app, "/publicRooms", one_public_room());

    let rooms = discover_rooms(&account, "", "", false, &RetryWatch::default()).await;

    assert_eq!(rooms.map(|rooms| rooms[0].via.len()), Ok(0));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_directory_ignoring_the_filter_still_lists_only_spaces() {
    let (app, account) = signed_in("a_directory_ignoring_the_filter_still_lists_only_spaces").await;
    answer(&app, "/publicRooms", one_public_room());

    let rooms = discover_rooms(&account, "", "", true, &RetryWatch::default()).await;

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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn nothing_to_withdraw_sends_nothing() {
    let (app, account) = joined("nothing_to_withdraw_sends_nothing", vec![]).await;

    let retracted = retract_knock(&account, ROOM).await;

    assert!(retracted.is_err());
    assert!(requests(&app, "/leave").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_link_goes_by_the_stored_members_while_offline() {
    let (app, account) = joined("a_link_goes_by_the_stored_members_while_offline", vec![]).await;
    answer(&app, "/members", server_error());

    let permalink = room_permalink(&account, ROOM).await;

    assert_eq!(
        permalink.map(|permalink| permalink.via),
        Ok(vec!["localhost".to_owned()])
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lookup_takes_the_membership_the_summary_tells_of_a_room_sync_has_not_brought() {
    let (app, account) = signed_in("a_lookup_takes_the_membership_the_summary_tells").await;
    for (membership, expected) in [
        ("join", SpaceRoomMembershipData::Joined),
        ("invite", SpaceRoomMembershipData::Invited),
        ("knock", SpaceRoomMembershipData::Knocked),
        ("leave", SpaceRoomMembershipData::Left),
    ] {
        let summary = json!({
            "room_id": "!club:example.org",
            "name": "Book Club",
            "num_joined_members": 3,
            "world_readable": false,
            "guest_can_join": false,
            "join_rule": "public",
            "membership": membership,
        });
        answer(&app, "/summary", Route::ok(summary));

        let room = lookup_room_address(&account, "!club:example.org", &[]).await;

        assert_eq!(found(room).membership, expected, "{membership}");
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lookup_without_a_membership_in_the_summary_knows_of_none() {
    let (app, account) = signed_in("a_lookup_without_a_membership_in_the_summary").await;
    let summary = json!({
        "room_id": "!club:example.org",
        "num_joined_members": 3,
        "world_readable": false,
        "guest_can_join": false,
        "join_rule": "public",
    });
    answer(&app, "/summary", Route::ok(summary));

    let room = lookup_room_address(&account, "!club:example.org", &[]).await;

    assert_eq!(found(room).membership, SpaceRoomMembershipData::None);
}

fn summary_telling(membership: &str) -> Route {
    Route::ok(json!({
        "room_id": ROOM,
        "num_joined_members": 3,
        "world_readable": false,
        "guest_can_join": false,
        "join_rule": "knock",
        "membership": membership,
    }))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_only_the_server_knows_of_is_withdrawn() {
    let (app, account) = signed_in("a_request_only_the_server_knows_of_is_withdrawn").await;
    answer(&app, "/summary", summary_telling("knock"));

    let retracted = retract_knock(&account, ROOM).await;

    assert_eq!(retracted, Ok(()));
    assert_eq!(requests(&app, "/summary").len(), 1);
    assert_eq!(requests(&app, "/leave").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_joined_elsewhere_since_is_not_left_by_withdrawing() {
    let (app, account) = signed_in("a_room_joined_elsewhere_since_is_not_left").await;
    answer(&app, "/summary", summary_telling("join"));

    let retracted = retract_knock(&account, ROOM).await;

    assert_eq!(
        retracted.map_err(|error| error.code),
        Err(ErrorCode::Invalid)
    );
    assert!(requests(&app, "/leave").is_empty());
}
