use super::*;
use crate::crypto::test_server::ALICE;
use crate::runtime::testing::{App, member, new_room, state_event};
use meteor_net::testing::{HeldAnswers, Route};
use ruma::api::{
    IncomingResponseExt, OutgoingRequestExt, SupportedVersions, auth_scheme::SendAccessToken,
    error::FromHttpResponseError,
};
use serde_json::json;
use std::sync::Arc;
use tokio::task::JoinHandle;

const ROOM: &str = "!room:localhost";
const OTHER: &str = "!other:localhost";

fn tags(value: Value) -> Tags {
    match value {
        Value::Object(tags) => tags,
        other => panic!("{other} is no object"),
    }
}

fn wanted(names: &[&str]) -> BTreeSet<String> {
    names.iter().map(|name| (*name).to_owned()).collect()
}

fn names(names: &[&str]) -> Vec<String> {
    names.iter().map(|name| (*name).to_owned()).collect()
}

fn save<'a>(
    previous_name: Option<&'a str>,
    name: &'a str,
    added_room_ids: &'a [String],
    removed_room_ids: &'a [String],
) -> FolderSave<'a> {
    FolderSave {
        previous_name,
        name,
        added_room_ids,
        removed_room_ids,
    }
}

fn request_for(name: &str, tag: Value) -> http::Request<Vec<u8>> {
    let user = ruma::owned_user_id!("@me:localhost");
    let room = ruma::owned_room_id!("!room:localhost");
    let write = RawTagWrite {
        request: create_tag::v3::Request::new(user, room, name.to_owned(), Default::default()),
        tag: tags(tag),
    };
    let versions = SupportedVersions::from_parts(&["v1.11".to_owned()], &Default::default());
    match write.try_into_http_request::<Vec<u8>>(
        "https://localhost",
        SendAccessToken::IfRequired("token"),
        std::borrow::Cow::Owned(versions),
    ) {
        Ok(request) => request,
        Err(error) => panic!("building the request failed: {error:?}"),
    }
}

fn body_of(request: &http::Request<Vec<u8>>) -> Value {
    match serde_json::from_slice(request.body()) {
        Ok(body) => body,
        Err(error) => panic!("the body is no JSON: {error:?}"),
    }
}

#[test]
fn the_tag_write_puts_every_field_of_the_tag() {
    let request = request_for(FAVOURITE_TAG, json!({"order": 0.25, "u.colour": "teal"}));

    assert_eq!(request.method(), http::Method::PUT);
    assert_eq!(
        request.uri().path(),
        "/_matrix/client/v3/user/@me:localhost/rooms/!room:localhost/tags/m.favourite",
    );
    assert_eq!(
        body_of(&request),
        json!({"order": 0.25, "u.colour": "teal"})
    );
}

#[test]
fn the_tags_read_keeps_every_field_of_each_tag() {
    let body = json!({"tags": {"u.Work": {"order": 0.25, "x.colour": "teal"}}}).to_string();
    let response = http::Response::new(body.as_bytes());

    let read = RawTagsResponse::try_from_http_response(response).map(|read| read.tags);

    assert_eq!(
        read.ok().map(Value::Object),
        Some(json!({"u.Work": {"order": 0.25, "x.colour": "teal"}})),
    );
}

#[test]
fn a_refused_tags_read_is_a_server_error() {
    let mut response = http::Response::new(&br#"{"errcode":"M_FORBIDDEN"}"#[..]);
    *response.status_mut() = http::StatusCode::FORBIDDEN;

    assert!(matches!(
        RawTagsResponse::try_from_http_response(response),
        Err(FromHttpResponseError::Server(_)),
    ));
}

#[test]
fn a_user_tag_name_is_escaped_in_the_path() {
    let request = request_for("u.Work stuff/2", json!({}));

    assert_eq!(
        request.uri().path(),
        "/_matrix/client/v3/user/@me:localhost/rooms/!room:localhost/tags/u.Work%20stuff%2F2",
    );
    assert_eq!(body_of(&request), json!({}));
}

#[test]
fn orders_outside_the_unit_interval_are_refused() {
    assert!(validate_order(0.0).is_ok());
    assert!(validate_order(0.5).is_ok());
    assert!(validate_order(1.0).is_ok());
    assert!(validate_order(-0.1).is_err());
    assert!(validate_order(1.5).is_err());
    assert!(validate_order(f64::NAN).is_err());
}

#[test]
fn folder_names_become_user_tags() {
    assert_eq!(folder_tag("Work").ok(), Some("u.Work".to_owned()));
    assert_eq!(folder_tag(" spaced ").ok(), Some("u. spaced ".to_owned()));
}

#[test]
fn folder_tags_longer_than_the_spec_allows_are_refused() {
    assert!(folder_tag(&"a".repeat(253)).is_ok());
    assert!(folder_tag(&"a".repeat(254)).is_err());
    assert!(folder_tag(&"é".repeat(127)).is_err());
}

#[test]
fn a_new_folder_needs_a_name() {
    assert!(new_folder_tag("").is_err());
    assert!(new_folder_tag("  ").is_err());
    assert!(new_folder_tag("Work").is_ok());
}

#[test]
fn setting_folders_changes_only_the_folders_named() {
    let current = tags(json!({
        "m.favourite": {"order": 0.5},
        "m.lowpriority": {},
        "u.Work": {"order": 0.2},
        "u.Old": {},
        "u.Elsewhere": {},
    }));

    let changes = room_folder_changes(
        &current,
        &wanted(&["u.Work", "u.New"]),
        &wanted(&["u.Old", "u.Gone"]),
    );

    assert_eq!(
        changes,
        vec![
            TagChange::Put {
                tag: "u.New".to_owned(),
                info: Map::new(),
            },
            TagChange::Remove("u.Old".to_owned()),
        ],
    );
}

#[test]
fn a_rename_moves_the_fields_and_puts_before_it_removes() {
    let current = tags(json!({"u.Work": {"order": 0.3, "x.colour": "teal"}}));

    assert_eq!(
        folder_changes(&current, Some("u.Work"), "u.Job", Membership::Unchanged),
        vec![
            TagChange::Put {
                tag: "u.Job".to_owned(),
                info: tags(json!({"order": 0.3, "x.colour": "teal"})),
            },
            TagChange::Remove("u.Work".to_owned()),
        ],
    );
}

#[test]
fn a_room_taken_out_while_renaming_loses_both_tags() {
    let current = tags(json!({"u.Work": {}}));

    assert_eq!(
        folder_changes(&current, Some("u.Work"), "u.Job", Membership::Removed),
        vec![TagChange::Remove("u.Work".to_owned())],
    );
}

#[test]
fn a_room_already_on_the_new_tag_only_loses_the_old_one() {
    let current = tags(json!({"u.Work": {"order": 0.3}, "u.Job": {"order": 0.3}}));

    assert_eq!(
        folder_changes(&current, Some("u.Work"), "u.Job", Membership::Unchanged),
        vec![TagChange::Remove("u.Work".to_owned())],
    );
}

#[test]
fn renaming_leaves_rooms_outside_the_folder_alone() {
    let current = tags(json!({"u.Family": {}}));

    assert!(folder_changes(&current, Some("u.Work"), "u.Job", Membership::Unchanged).is_empty());
}

#[test]
fn a_name_is_taken_by_another_folder_whatever_its_case() {
    let folders = wanted(&["Work", "Job"]);

    assert!(name_is_taken("job", Some("Work"), &folders));
    assert!(name_is_taken("Job", None, &folders));
    assert!(!name_is_taken("work", Some("Work"), &folders));
    assert!(!name_is_taken("Games", Some("Work"), &folders));
}

#[test]
fn deleting_a_folder_forgets_the_saves_it_took_part_in() {
    let save = |previous_tag: Option<&str>| InterruptedSave {
        previous_tag: previous_tag.map(str::to_owned),
        added: BTreeSet::new(),
        removed: BTreeSet::new(),
    };
    let mut saves = InterruptedSaves::default();
    saves.0.insert("u.Job".to_owned(), save(Some("u.Work")));
    saves.0.insert("u.Games".to_owned(), save(None));
    saves.0.insert("u.Fun".to_owned(), save(Some("u.Old")));

    saves.forget("u.Work");
    saves.forget("u.Games");

    assert_eq!(saves.0.keys().collect::<Vec<_>>(), vec!["u.Fun"]);
}

/// Alice in `ROOM` and `OTHER`, with `tags` on `ROOM` both here and on the
/// server. Sync brings nothing of what is written from here on.
async fn tagged_room(test: &str, room_tags: Value) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    sync_tags(&app, ROOM, room_tags.clone()).await;
    app.sync_rooms(json!({
        ROOM: new_room(vec![member(ALICE, "join", None)], false),
        OTHER: new_room(vec![member(ALICE, "join", None)], false),
    }))
    .await;
    app.server
        .state()
        .tags
        .insert(ROOM.to_owned(), tags(room_tags));
    (app, account)
}

async fn sync_tags(app: &App, room: &str, room_tags: Value) {
    let event = json!({ "type": "m.tag", "content": { "tags": room_tags } });
    let response = json!({ "extensions": { "account_data": { "rooms": { room: [event] } } } });
    app.server.state().room_responses.push_back(response);
}

fn on_server(app: &App, room: &str) -> Vec<String> {
    let state = app.server.state();
    let tags = state.tags.get(room);
    tags.map(|tags| tags.keys().cloned().collect())
        .unwrap_or_default()
}

fn refuse(app: &App, fragment: &'static str) {
    let refused = json!({ "errcode": "M_FORBIDDEN", "error": "refused" });
    let route = Route::with_status("403 Forbidden", refused);
    app.server.state().failures.push((fragment, route));
}

async fn stored(account: &Account, room: &str) -> Tags {
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    match session.rooms.tags_of(parse(room)).await {
        Ok(tags) => tags,
        Err(error) => panic!("reading the tags failed: {error}"),
    }
}

fn parse(room: &str) -> OwnedRoomId {
    match RoomId::parse(room) {
        Ok(room) => room,
        Err(error) => panic!("{error}"),
    }
}

async fn interrupted_of(account: &Account, previous_name: &str) -> Option<Vec<String>> {
    let left = interrupted_room_folder_save(account, previous_name).await;
    match left {
        Ok(left) => left.map(|left| vec![left.name]),
        Err(error) => panic!("{error:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn pinning_makes_a_favourite_and_ends_low_priority() {
    let (app, account) = tagged_room(
        "pinning_makes_a_favourite_and_ends_low_priority",
        json!({"m.lowpriority": {}, "u.Work": {}}),
    )
    .await;

    let pinned = set_room_priority(&account, ROOM, RoomPriorityData::Favourite).await;

    assert_eq!(pinned, Ok(()));
    assert_eq!(on_server(&app, ROOM), ["m.favourite", "u.Work"]);
    assert_eq!(
        Value::Object(stored(&account, ROOM).await),
        json!({"m.favourite": {}, "u.Work": {}}),
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn pinning_a_favourite_again_keeps_its_place_among_them() {
    let (app, account) = tagged_room(
        "pinning_a_favourite_again_keeps_its_place_among_them",
        json!({"m.favourite": {"order": 0.5}}),
    )
    .await;

    let pinned = set_room_priority(&account, ROOM, RoomPriorityData::Favourite).await;

    assert_eq!(pinned, Ok(()));
    assert_eq!(on_server(&app, ROOM), ["m.favourite"]);
    assert_eq!(
        Value::Object(stored(&account, ROOM).await),
        json!({"m.favourite": {"order": 0.5}}),
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn unpinning_shows_before_sync_brings_it_back() {
    let (app, account) = tagged_room(
        "unpinning_shows_before_sync_brings_it_back",
        json!({"m.favourite": {"order": 0.5}}),
    )
    .await;

    let unpinned = set_room_priority(&account, ROOM, RoomPriorityData::Normal).await;

    assert_eq!(unpinned, Ok(()));
    assert!(on_server(&app, ROOM).is_empty());
    assert!(stored(&account, ROOM).await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn low_priority_ends_a_favourite_and_keeps_the_rest() {
    let (app, account) = tagged_room(
        "low_priority_ends_a_favourite_and_keeps_the_rest",
        json!({"m.favourite": {"order": 0.5}, "u.Work": {}}),
    )
    .await;

    let lowered = set_room_priority(&account, ROOM, RoomPriorityData::LowPriority).await;

    assert_eq!(lowered, Ok(()));
    assert_eq!(on_server(&app, ROOM), ["m.lowpriority", "u.Work"]);
    assert_eq!(
        Value::Object(stored(&account, ROOM).await),
        json!({"m.lowpriority": {}, "u.Work": {}}),
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn low_priority_again_keeps_the_fields_of_its_tag() {
    let (app, account) = tagged_room(
        "low_priority_again_keeps_the_fields_of_its_tag",
        json!({"m.lowpriority": {"order": 0.3}}),
    )
    .await;

    let lowered = set_room_priority(&account, ROOM, RoomPriorityData::LowPriority).await;

    assert_eq!(lowered, Ok(()));
    assert_eq!(on_server(&app, ROOM), ["m.lowpriority"]);
    assert_eq!(
        Value::Object(stored(&account, ROOM).await),
        json!({"m.lowpriority": {"order": 0.3}}),
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn normal_priority_takes_off_both_tags() {
    let (app, account) = tagged_room(
        "normal_priority_takes_off_both_tags",
        json!({"m.favourite": {}, "m.lowpriority": {}, "u.Work": {}}),
    )
    .await;

    let normal = set_room_priority(&account, ROOM, RoomPriorityData::Normal).await;

    assert_eq!(normal, Ok(()));
    assert_eq!(on_server(&app, ROOM), ["u.Work"]);
    assert_eq!(
        Value::Object(stored(&account, ROOM).await),
        json!({"u.Work": {}}),
    );
}

/// The new tag goes on first, so a room whose old tag the server refuses to
/// take off is left with both, which reads as a favourite rather than as
/// neither, and writing the priority again finishes it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_priority_change_stopped_half_way_leaves_both_tags() {
    let (app, account) = tagged_room(
        "a_priority_change_stopped_half_way_leaves_both_tags",
        json!({"m.favourite": {"order": 0.5}}),
    )
    .await;
    let refused = json!({ "errcode": "M_FORBIDDEN", "error": "refused" });
    let route = Route::with_status("403 Forbidden", refused);
    app.server.state().failures.push(("DELETE ", route));

    let lowered = set_room_priority(&account, ROOM, RoomPriorityData::LowPriority).await;

    assert_eq!(
        lowered.map_err(|error| error.code),
        Err(ErrorCode::Forbidden)
    );
    assert_eq!(on_server(&app, ROOM), ["m.favourite", "m.lowpriority"]);
    assert_eq!(
        Value::Object(stored(&account, ROOM).await),
        json!({"m.favourite": {"order": 0.5}, "m.lowpriority": {}}),
    );

    app.server.state().failures.clear();
    let again = set_room_priority(&account, ROOM, RoomPriorityData::LowPriority).await;

    assert_eq!(again, Ok(()));
    assert_eq!(on_server(&app, ROOM), ["m.lowpriority"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_tag_write_leaves_the_store_as_it_was() {
    let (app, account) = tagged_room(
        "a_refused_tag_write_leaves_the_store_as_it_was",
        json!({"m.favourite": {}}),
    )
    .await;
    refuse(&app, "/tags/m.favourite");

    let unpinned = set_room_priority(&account, ROOM, RoomPriorityData::Normal).await;

    assert_eq!(
        unpinned.map_err(|error| error.code),
        Err(ErrorCode::Forbidden)
    );
    assert_eq!(stored(&account, ROOM).await.len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reorder_changes_only_the_order_of_favourites() {
    let room_tags = json!({
        "m.favourite": {"order": 0.5, "x.colour": "teal"},
        "m.lowpriority": {"order": 0.3},
        "u.work": {"order": 0.7},
    });
    let (app, account) =
        tagged_room("a_reorder_changes_only_the_order_of_favourites", room_tags).await;
    let orders = [
        FavouriteOrderData {
            room_id: ROOM.to_owned(),
            order: 0.25,
        },
        FavouriteOrderData {
            room_id: OTHER.to_owned(),
            order: 0.75,
        },
    ];

    let reordered = set_room_favourite_orders(&account, &orders).await;

    assert_eq!(reordered, Ok(()));
    assert_eq!(
        Value::Object(stored(&account, ROOM).await),
        json!({
            "m.favourite": {"order": 0.25, "x.colour": "teal"},
            "m.lowpriority": {"order": 0.3},
            "u.work": {"order": 0.7},
        }),
    );
    assert!(on_server(&app, OTHER).is_empty(), "no favourite any more");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_order_out_of_range_writes_nothing() {
    let (app, account) = tagged_room(
        "an_order_out_of_range_writes_nothing",
        json!({"m.favourite": {"order": 0.5}}),
    )
    .await;
    let orders = [
        FavouriteOrderData {
            room_id: ROOM.to_owned(),
            order: 0.25,
        },
        FavouriteOrderData {
            room_id: OTHER.to_owned(),
            order: 1.5,
        },
    ];

    let reordered = set_room_favourite_orders(&account, &orders).await;

    assert!(reordered.is_err());
    let state = app.server.state();
    assert!(
        !state
            .requests
            .iter()
            .any(|(line, _)| line.contains("/tags"))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn taking_a_room_out_right_after_adding_it_reaches_the_server() {
    let (app, account) = tagged_room(
        "taking_a_room_out_right_after_adding_it_reaches_the_server",
        json!({}),
    )
    .await;

    let added = set_room_folders(&account, ROOM, &names(&["Work"]), &[]).await;
    assert_eq!(on_server(&app, ROOM), ["u.Work"]);
    let removed = set_room_folders(&account, ROOM, &[], &names(&["Work"])).await;

    assert_eq!(added, Ok(()));
    assert_eq!(removed, Ok(()));
    assert!(on_server(&app, ROOM).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn folder_edits_go_by_what_the_server_holds() {
    let (app, account) = tagged_room("folder_edits_go_by_what_the_server_holds", json!({})).await;
    let elsewhere = tags(json!({"u.Work": {"order": 0.5}}));
    app.server.state().tags.insert(ROOM.to_owned(), elsewhere);

    let removed = set_room_folders(&account, ROOM, &[], &names(&["Work"])).await;

    assert_eq!(removed, Ok(()));
    assert!(on_server(&app, ROOM).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn renaming_twice_before_sync_echoes_moves_the_tag_both_times() {
    let (app, account) = tagged_room(
        "renaming_twice_before_sync_echoes_moves_the_tag_both_times",
        json!({"u.Work": {"order": 0.5}}),
    )
    .await;

    let first = save_room_folder(&account, save(Some("Work"), "Job", &[], &[])).await;
    let second = save_room_folder(&account, save(Some("Job"), "Gig", &[], &[])).await;

    assert_eq!(first, Ok(()));
    assert_eq!(second, Ok(()));
    assert_eq!(on_server(&app, ROOM), ["u.Gig"]);
    assert_eq!(
        app.server.state().tags[ROOM]["u.Gig"],
        json!({"order": 0.5}),
        "the place in the folder moves along",
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_tag_removed_elsewhere_after_it_was_saved_here_goes() {
    let (app, account) = tagged_room(
        "a_tag_removed_elsewhere_after_it_was_saved_here_goes",
        json!({}),
    )
    .await;
    let rooms = names(&[ROOM]);
    let saved = save_room_folder(&account, save(None, "Work", &rooms, &[])).await;
    assert_eq!(saved, Ok(()));
    app.sync_rooms(json!({})).await;

    sync_tags(&app, ROOM, json!({})).await;
    app.sync_rooms(json!({})).await;

    assert_eq!(stored(&account, ROOM).await, tags(json!({})));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_edit_leaves_the_rooms_it_does_not_name_alone() {
    let (app, account) = tagged_room(
        "a_member_edit_leaves_the_rooms_it_does_not_name_alone",
        json!({"u.Work": {}}),
    )
    .await;

    let saved = save_room_folder(&account, save(Some("Work"), "Work", &[], &[])).await;

    assert_eq!(saved, Ok(()));
    assert_eq!(on_server(&app, ROOM), ["u.Work"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn saving_under_the_name_of_another_folder_writes_nothing() {
    let (app, account) = tagged_room(
        "saving_under_the_name_of_another_folder_writes_nothing",
        json!({"u.Work": {}, "u.Job": {}}),
    )
    .await;

    let saved = save_room_folder(&account, save(Some("Work"), "job", &[], &[])).await;

    assert_eq!(
        saved.map_err(|error| error.code),
        Err(ErrorCode::FolderExists)
    );
    assert_eq!(on_server(&app, ROOM), ["u.Job", "u.Work"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_folder_this_session_just_named_is_taken_before_sync_echoes_it() {
    let (_app, account) = tagged_room(
        "a_folder_this_session_just_named_is_taken_before_sync_echoes_it",
        json!({}),
    )
    .await;
    let rooms = names(&[ROOM]);

    let first = save_room_folder(&account, save(None, "Work", &rooms, &[])).await;
    let second = save_room_folder(&account, save(None, "work", &rooms, &[])).await;

    assert_eq!(first, Ok(()));
    assert_eq!(
        second.map_err(|error| error.code),
        Err(ErrorCode::FolderExists)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_folder_only_a_space_holds_is_no_name_taken() {
    let (app, account) =
        tagged_room("a_folder_only_a_space_holds_is_no_name_taken", json!({})).await;
    let space = "!space:localhost";
    sync_tags(&app, space, json!({"u.Work": {}})).await;
    let create = json!({ "type": "m.space", "room_version": "11" });
    let mut entry = new_room(vec![member(ALICE, "join", None)], false);
    if let Some(state) = entry["required_state"].as_array_mut() {
        let mut content = create;
        content["creator"] = json!(ALICE);
        state.push(state_event("m.room.create", "", content));
    }
    app.sync_rooms(json!({ space: entry })).await;
    let rooms = names(&[ROOM]);

    let saved = save_room_folder(&account, save(None, "work", &rooms, &[])).await;

    assert_eq!(saved, Ok(()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_left_meanwhile_does_not_fail_the_save() {
    let (app, account) =
        tagged_room("a_room_left_meanwhile_does_not_fail_the_save", json!({})).await;
    let rooms = names(&[ROOM, "!left:localhost"]);

    let saved = save_room_folder(&account, save(Some("Work"), "Work", &rooms, &[])).await;

    assert_eq!(saved, Ok(()));
    assert_eq!(on_server(&app, ROOM), ["u.Work"]);
    assert!(on_server(&app, "!left:localhost").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rename_that_failed_everywhere_leaves_nothing_to_carry_on() {
    let (app, account) = tagged_room(
        "a_rename_that_failed_everywhere_leaves_nothing_to_carry_on",
        json!({"u.Work": {}}),
    )
    .await;
    refuse(&app, "/tags/u.Job");

    let saved = save_room_folder(&account, save(Some("Work"), "Job", &[], &[])).await;

    assert!(saved.is_err());
    assert_eq!(interrupted_of(&account, "Work").await, None);
    assert_eq!(on_server(&app, ROOM), ["u.Work"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn saving_again_carries_on_with_an_interrupted_rename() {
    let (app, account) = tagged_room(
        "saving_again_carries_on_with_an_interrupted_rename",
        json!({"u.Work": {}}),
    )
    .await;
    sync_tags(&app, OTHER, json!({"u.Work": {}})).await;
    app.sync_rooms(json!({})).await;
    let other_tags = tags(json!({"u.Work": {}}));
    app.server.state().tags.insert(OTHER.to_owned(), other_tags);
    refuse(&app, "!other:localhost/tags/u.Job");

    let cut_short = save_room_folder(&account, save(Some("Work"), "Job", &[], &[])).await;

    assert!(cut_short.is_err());
    assert_eq!(on_server(&app, ROOM), ["u.Job"]);
    assert_eq!(on_server(&app, OTHER), ["u.Work"]);
    assert_eq!(
        interrupted_of(&account, "Work").await,
        Some(vec!["Job".to_owned()])
    );

    let finished = save_room_folder(&account, save(Some("Work"), "Job", &[], &[])).await;

    assert_eq!(finished, Ok(()));
    assert_eq!(on_server(&app, OTHER), ["u.Job"]);
    assert_eq!(interrupted_of(&account, "Work").await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn deleting_a_folder_ends_its_interrupted_rename() {
    let (app, account) = tagged_room(
        "deleting_a_folder_ends_its_interrupted_rename",
        json!({"u.Work": {}}),
    )
    .await;
    sync_tags(&app, OTHER, json!({"u.Work": {}})).await;
    app.sync_rooms(json!({})).await;
    let other_tags = tags(json!({"u.Work": {}}));
    app.server.state().tags.insert(OTHER.to_owned(), other_tags);
    refuse(&app, "!other:localhost/tags/u.Job");
    let cut_short = save_room_folder(&account, save(Some("Work"), "Job", &[], &[])).await;
    assert!(cut_short.is_err());

    let deleted = delete_room_folder(&account, "Work").await;

    assert_eq!(deleted, Ok(()));
    assert_eq!(interrupted_of(&account, "Work").await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn deleting_a_folder_right_after_saving_it_reaches_the_server() {
    let (app, account) = tagged_room(
        "deleting_a_folder_right_after_saving_it_reaches_the_server",
        json!({}),
    )
    .await;
    let rooms = names(&[ROOM]);

    let saved = save_room_folder(&account, save(None, "Work", &rooms, &[])).await;
    let deleted = delete_room_folder(&account, "Work").await;

    assert_eq!(saved, Ok(()));
    assert_eq!(deleted, Ok(()));
    assert!(on_server(&app, ROOM).is_empty());
}

/// The path of the tags of `room` is what the server fails from now on.
fn keep_failing(app: &App, room: &str) -> String {
    let path = format!("{room}/tags");
    let failing = Route::with_status("503 Service Unavailable", json!({}));
    app.server.state().outages.push((path.clone(), failing));
    path
}

fn stop_failing(app: &App) {
    app.server.state().outages.clear();
}

async fn until_asked(app: &App, path: &str) {
    let is_asked = || {
        let state = app.server.state();
        state.requests.iter().any(|(line, _)| line.contains(path))
    };
    while !is_asked() {
        tokio::task::yield_now().await;
    }
}

fn editing_folders(account: &Arc<Account>, room: &'static str) -> JoinHandle<Result<(), OpError>> {
    let account = account.clone();
    tokio::spawn(async move { set_room_folders(&account, room, &names(&["Work"]), &[]).await })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_the_server_keeps_failing_holds_back_no_edit_of_another() {
    let (app, account) = tagged_room(
        "a_room_the_server_keeps_failing_holds_back_no_edit_of_another",
        json!({}),
    )
    .await;
    let failing = keep_failing(&app, ROOM);
    let stuck = editing_folders(&account, ROOM);
    until_asked(&app, &failing).await;

    let edited = set_room_folders(&account, OTHER, &names(&["Fun"]), &[]).await;
    let rooms = names(&[OTHER]);
    let saved = save_room_folder(&account, save(None, "Gig", &rooms, &[])).await;
    let interrupted = interrupted_of(&account, "Work").await;

    assert_eq!(edited, Ok(()));
    assert_eq!(saved, Ok(()));
    assert_eq!(interrupted, None);
    assert!(!stuck.is_finished());
    stuck.abort();
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_given_up_on_lets_go_of_its_room() {
    let (app, account) = tagged_room("an_edit_given_up_on_lets_go_of_its_room", json!({})).await;
    let failing = keep_failing(&app, ROOM);
    let stuck = editing_folders(&account, ROOM);
    until_asked(&app, &failing).await;
    let queued = editing_folders(&account, ROOM);

    stuck.abort();
    stop_failing(&app);

    assert!(queued.await.is_ok_and(|edited| edited.is_ok()));
    assert_eq!(on_server(&app, ROOM), ["u.Work"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_save_given_up_on_leaves_what_saving_again_carries_on_with() {
    let (app, account) = tagged_room(
        "a_save_given_up_on_leaves_what_saving_again_carries_on_with",
        json!({"u.Work": {}}),
    )
    .await;
    let failing = keep_failing(&app, OTHER);
    let added = names(&[OTHER]);
    let saving = tokio::spawn({
        let (account, added) = (account.clone(), added.clone());
        async move { save_room_folder(&account, save(Some("Work"), "Job", &added, &[])).await }
    });
    until_asked(&app, &failing).await;
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let room = parse(ROOM);
    // The room's lock goes in the poll that counts the room as reached.
    while on_server(&app, ROOM) != ["u.Job"] || session.folders.rooms.of(&room).try_lock().is_err()
    {
        tokio::task::yield_now().await;
    }

    saving.abort();
    assert!(saving.await.is_err_and(|error| error.is_cancelled()));

    assert_eq!(
        interrupted_of(&account, "Work").await,
        Some(vec!["Job".to_owned()])
    );

    stop_failing(&app);
    let finished = save_room_folder(&account, save(Some("Work"), "Job", &added, &[])).await;

    assert_eq!(finished, Ok(()));
    assert_eq!(on_server(&app, OTHER), ["u.Job"]);
    assert_eq!(interrupted_of(&account, "Work").await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_tag_write_outlasts_a_failing_server() {
    let (app, account) = tagged_room(
        "a_tag_write_outlasts_a_failing_server",
        json!({"m.lowpriority": {}}),
    )
    .await;
    let failing = Route::with_status("503 Service Unavailable", json!({}));
    {
        let mut state = app.server.state();
        state.failures.push(("/tags/m.favourite", failing.clone()));
        state.failures.push(("/tags/m.lowpriority", failing));
    }

    let pinned = set_room_priority(&account, ROOM, RoomPriorityData::Favourite).await;

    assert_eq!(pinned, Ok(()));
    assert_eq!(on_server(&app, ROOM), ["m.favourite"]);
}

fn server_tags(app: &App, room: &str) -> Value {
    let state = app.server.state();
    Value::Object(state.tags.get(room).cloned().unwrap_or_default())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_priority_goes_by_the_tags_on_the_server() {
    let (app, account) = tagged_room("a_priority_goes_by_the_tags_on_the_server", json!({})).await;
    let elsewhere = tags(json!({"m.favourite": {"order": 0.5}, "m.lowpriority": {"order": 0.3}}));
    app.server.state().tags.insert(ROOM.to_owned(), elsewhere);

    let lowered = set_room_priority(&account, ROOM, RoomPriorityData::LowPriority).await;

    assert_eq!(lowered, Ok(()));
    assert_eq!(
        server_tags(&app, ROOM),
        json!({"m.lowpriority": {"order": 0.3}})
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn pinning_keeps_the_place_another_device_gave_the_favourite() {
    let (app, account) = tagged_room(
        "pinning_keeps_the_place_another_device_gave_the_favourite",
        json!({}),
    )
    .await;
    let elsewhere = tags(json!({"m.favourite": {"order": 0.5}}));
    app.server.state().tags.insert(ROOM.to_owned(), elsewhere);

    let pinned = set_room_priority(&account, ROOM, RoomPriorityData::Favourite).await;

    assert_eq!(pinned, Ok(()));
    assert_eq!(
        server_tags(&app, ROOM),
        json!({"m.favourite": {"order": 0.5}})
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reorder_leaves_a_favourite_ended_elsewhere_ended() {
    let (app, account) = tagged_room(
        "a_reorder_leaves_a_favourite_ended_elsewhere_ended",
        json!({"m.favourite": {"order": 0.5}}),
    )
    .await;
    app.server.state().tags.insert(ROOM.to_owned(), Tags::new());
    let orders = [FavouriteOrderData {
        room_id: ROOM.to_owned(),
        order: 0.25,
    }];

    let reordered = set_room_favourite_orders(&account, &orders).await;

    assert_eq!(reordered, Ok(()));
    assert_eq!(server_tags(&app, ROOM), json!({}));
}

fn reordering(account: &Arc<Account>, order: f64) -> JoinHandle<Result<(), OpError>> {
    let account = account.clone();
    tokio::spawn(async move {
        let orders = [FavouriteOrderData {
            room_id: ROOM.to_owned(),
            order,
        }];
        set_room_favourite_orders(&account, &orders).await
    })
}

fn lowering(account: &Arc<Account>) -> JoinHandle<Result<(), OpError>> {
    let account = account.clone();
    tokio::spawn(
        async move { set_room_priority(&account, ROOM, RoomPriorityData::LowPriority).await },
    )
}

async fn until_requested(app: &App, wanted: impl Fn(&str, &Value) -> bool) {
    let is_requested = || {
        let state = app.server.state();
        state.requests.iter().any(|(line, body)| wanted(line, body))
    };
    while !is_requested() {
        tokio::task::yield_now().await;
    }
}

/// Until `waiting` waits for the room that another edit holds, or has ended
/// without waiting: one count for the holder, one for the waiter and one for
/// this look at the lock.
async fn until_waiting_for_room(account: &Account, waiting: &JoinHandle<Result<(), OpError>>) {
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let room = session.folders.rooms.of(&parse(ROOM));
    while Arc::strong_count(&room) < 3 && !waiting.is_finished() {
        tokio::task::yield_now().await;
    }
}

/// A reorder whose write the server keeps failing still wants the favourite
/// tag. Lowering the room meanwhile waits for it, so that the reorder can't
/// put the tag back once lowering has taken it off.
#[tokio::test(crate = "crate::testing::scoped")]
async fn lowering_waits_for_a_reorder_under_way() {
    let (app, account) = tagged_room(
        "lowering_waits_for_a_reorder_under_way",
        json!({"m.favourite": {"order": 0.5}}),
    )
    .await;
    let failing = Route::with_status("503 Service Unavailable", json!({}));
    let reorder_body = json!({"order": 0.25}).to_string();
    app.server.state().outages.push((reorder_body, failing));
    let reorder = reordering(&account, 0.25);
    until_requested(&app, |line, body| {
        line.starts_with("PUT ") && *body == json!({"order": 0.25})
    })
    .await;

    let lower = lowering(&account);
    until_waiting_for_room(&account, &lower).await;

    assert!(!lower.is_finished());
    stop_failing(&app);
    assert!(reorder.await.is_ok_and(|reordered| reordered.is_ok()));
    assert!(lower.await.is_ok_and(|lowered| lowered.is_ok()));
    assert_eq!(server_tags(&app, ROOM), json!({"m.lowpriority": {}}));
}

/// Lowering that has put on its tag but not yet taken off the favourite one
/// holds the room, so a reorder waits and then finds no favourite to order.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reorder_waits_for_lowering_under_way() {
    let (app, account) = tagged_room(
        "a_reorder_waits_for_lowering_under_way",
        json!({"m.favourite": {"order": 0.5}}),
    )
    .await;
    let failing = Route::with_status("503 Service Unavailable", json!({}));
    app.server
        .state()
        .outages
        .push(("DELETE ".to_owned(), failing));
    let lower = lowering(&account);
    until_requested(&app, |line, _| line.starts_with("DELETE ")).await;

    let reorder = reordering(&account, 0.25);
    until_waiting_for_room(&account, &reorder).await;

    assert!(!reorder.is_finished());
    stop_failing(&app);
    assert!(lower.await.is_ok_and(|lowered| lowered.is_ok()));
    assert!(reorder.await.is_ok_and(|reordered| reordered.is_ok()));
    assert_eq!(server_tags(&app, ROOM), json!({"m.lowpriority": {}}));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_ending_while_the_tags_are_read_says_that_the_session_ended() {
    let (app, account) = tagged_room("an_account_ending_while_the_tags_are_read", json!({})).await;
    let held = HeldAnswers::default();
    let read = Route::ok(json!({ "tags": {} })).held_by(&held);
    app.server.state().failures.push(("/tags", read));
    let account_ending = async {
        held.until_arrived().await;
        account.tasks().token().cancel();
    };

    let pinning = set_room_priority(&account, ROOM, RoomPriorityData::Favourite);
    let (pinned, ()) = tokio::join!(pinning, account_ending);

    assert_eq!(
        pinned,
        Err(OpError::new(ErrorCode::SessionEnded, "Not logged in"))
    );
    assert!(on_server(&app, ROOM).is_empty());
}
