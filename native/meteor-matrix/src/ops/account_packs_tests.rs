use super::super::account_testing::{answer, requests, session, signed_in};
use super::*;
use crate::runtime::{
    MatrixRuntime,
    testing::{App, SessionEnder, member, new_room},
};
use meteor_dto::ErrorCode;
use meteor_net::testing::{HeldAnswers, Route};
use serde_json::json;
use std::sync::Arc;

fn origin() -> PackOrigin {
    PackOrigin {
        id: USER_PACK_ID.to_string(),
        source: ImagePackSource::User,
        room_id: None,
        state_key: None,
        fallback_name: "Fallback".to_string(),
        is_enabled_globally: false,
    }
}

fn image(shortcode: &str, url: &str) -> ImagePackImageData {
    ImagePackImageData {
        shortcode: shortcode.to_owned(),
        url: url.to_owned(),
        body: None,
        width: Some(128),
        height: Some(96),
        mime_type: Some("image/png".to_owned()),
        size: Some(2048),
        is_sticker: true,
        is_emoticon: false,
    }
}

#[test]
fn parses_pack_metadata_and_images() {
    let content = json!({
        "pack": {"display_name": "Cats", "avatar_url": "mxc://example.org/avatar"},
        "images": {
            "wave": {
                "url": "mxc://example.org/wave",
                "body": "A waving cat",
                "info": {"w": 256, "h": 200, "mimetype": "image/webp", "size": 1234}
            },
            "broken": {"url": "https://example.org/not-mxc"},
            "missing": {"body": "no url"}
        }
    });
    let pack = parse_pack(&content, origin());

    assert_eq!(pack.display_name, "Cats");
    assert_eq!(pack.avatar_url.as_deref(), Some("mxc://example.org/avatar"));
    assert_eq!(pack.images.len(), 1);
    let wave = &pack.images[0];
    assert_eq!(wave.shortcode, "wave");
    assert_eq!(wave.body.as_deref(), Some("A waving cat"));
    assert_eq!((wave.width, wave.height), (Some(256), Some(200)));
    assert_eq!(wave.mime_type.as_deref(), Some("image/webp"));
    assert_eq!(wave.size, Some(1234));
    assert!(wave.is_sticker && wave.is_emoticon);
}

#[test]
fn missing_display_name_uses_fallback() {
    let pack = parse_pack(&json!({"pack": {"display_name": "  "}}), origin());
    assert_eq!(pack.display_name, "Fallback");
    assert!(pack.images.is_empty());
}

#[test]
fn image_usage_overrides_pack_usage() {
    let content = json!({
        "pack": {"usage": ["emoticon"]},
        "images": {
            "a": {"url": "mxc://example.org/a"},
            "b": {"url": "mxc://example.org/b", "usage": ["sticker"]},
            "c": {"url": "mxc://example.org/c", "usage": []}
        }
    });
    let pack = parse_pack(&content, origin());
    let usage_of = |shortcode: &str| {
        let image = pack
            .images
            .iter()
            .find(|image| image.shortcode == shortcode)
            .map(|image| (image.is_sticker, image.is_emoticon));
        image.unwrap_or_default()
    };

    assert_eq!(usage_of("a"), (false, true));
    assert_eq!(usage_of("b"), (true, false));
    assert_eq!(usage_of("c"), (false, true));
}

#[test]
fn empty_usage_everywhere_allows_both() {
    assert_eq!(resolve_usage(None, None), (true, true));
    assert_eq!(
        resolve_usage(Some(&json!([])), Some(&json!([]))),
        (true, true)
    );
    assert_eq!(
        resolve_usage(Some(&json!(["unknown"])), None),
        (false, false)
    );
}

#[test]
fn enabling_and_disabling_room_packs_keeps_other_entries() {
    let mut emote_rooms = json!({
        "rooms": {"!other:example.org": {"": {}}},
        "custom": true
    });

    set_room_pack_enabled(&mut emote_rooms, "!room:example.org", "cats", true);
    set_room_pack_enabled(&mut emote_rooms, "!room:example.org", "", true);
    let mut enabled = enabled_room_packs(&emote_rooms);
    enabled.sort();
    assert_eq!(
        enabled,
        vec![
            ("!other:example.org".to_owned(), String::new()),
            ("!room:example.org".to_owned(), String::new()),
            ("!room:example.org".to_owned(), "cats".to_owned()),
        ]
    );

    set_room_pack_enabled(&mut emote_rooms, "!room:example.org", "cats", false);
    set_room_pack_enabled(&mut emote_rooms, "!room:example.org", "", false);
    assert_eq!(
        emote_rooms,
        json!({"rooms": {"!other:example.org": {"": {}}}, "custom": true})
    );
}

#[test]
fn enabling_on_empty_account_data_creates_structure() {
    let mut emote_rooms = Value::Null;
    set_room_pack_enabled(&mut emote_rooms, "!room:example.org", "", true);
    assert_eq!(
        emote_rooms,
        json!({"rooms": {"!room:example.org": {"": {}}}})
    );
}

#[test]
fn inserting_images_preserves_unknown_fields_and_dedups_shortcodes() {
    let mut pack = json!({
        "pack": {"display_name": "Mine", "x.custom": 1},
        "images": {"cat": {"url": "mxc://example.org/old", "x.extra": "keep"}}
    });

    insert_image(
        &mut pack,
        &image(" :cat face: ", "mxc://example.org/new"),
        None,
    )
    .ok();
    assert_eq!(pack["pack"]["x.custom"], json!(1));
    assert_eq!(pack["images"]["cat"]["x.extra"], json!("keep"));
    assert_eq!(
        pack["images"]["cat_face"],
        json!({
            "url": "mxc://example.org/new",
            "body": "cat_face",
            "info": {"w": 128, "h": 96, "mimetype": "image/png", "size": 2048},
            "usage": ["sticker"]
        })
    );

    insert_image(&mut pack, &image("cat", "mxc://example.org/third"), None).ok();
    assert_eq!(
        pack["images"]["cat_2"]["url"],
        json!("mxc://example.org/third")
    );

    let again = insert_image(&mut pack, &image("again", "mxc://example.org/new"), None);
    assert_eq!(again.ok(), Some(PackEdit::Unchanged));
    assert!(pack["images"].get("again").is_none());
    assert!(insert_image(&mut pack, &image(" : ", "mxc://example.org/x"), None).is_err());
}

#[test]
fn removing_an_image_keeps_the_rest() {
    let mut pack = json!({"images": {
        "a": {"url": "mxc://example.org/a"},
        "b": {"url": "mxc://example.org/b"}
    }});
    remove_image(&mut pack, "a");
    remove_image(&mut pack, "missing");
    assert_eq!(
        pack,
        json!({"images": {"b": {"url": "mxc://example.org/b"}}})
    );
}

const ROOM: &str = "!packs:localhost";
const OTHER: &str = "!other:localhost";

fn pack_event(state_key: &str, shortcode: &str) -> Value {
    json!({
        "type": ROOM_EMOTES,
        "state_key": state_key,
        "event_id": format!("${shortcode}"),
        "sender": "@peer:localhost",
        "origin_server_ts": 1,
        "content": {
            "pack": {"display_name": shortcode},
            "images": {shortcode: {"url": format!("mxc://localhost/{shortcode}")}},
        },
    })
}

fn bad_gateway() -> Route {
    Route::with_status("502 Bad Gateway", json!({}))
}

fn answered_with(rooms: Value) -> Route {
    Route::ok(json!({ "pos": "1", "rooms": rooms }))
}

async fn joined(app: &App, rooms: &[&str]) {
    let entries = rooms.iter().map(|room| {
        let joined = new_room(vec![member("@alice:localhost", "join", None)], false);
        (room.to_string(), joined)
    });
    let entries: serde_json::Map<_, _> = entries.collect();
    app.sync_rooms(Value::Object(entries)).await;
}

async fn shortcodes(account: &Account, room: &str) -> Vec<String> {
    let packs = image_packs(account, Some(room)).await;
    let packs = packs.unwrap_or_else(|error| panic!("listing failed: {}", error.message));
    let images = packs.iter().flat_map(|pack| pack.images.iter());
    images.map(|image| image.shortcode.clone()).collect()
}

/// Once the server answered, a failed request still lists its packs, while a
/// successful one without them clears them.
#[tokio::test(crate = "crate::testing::scoped")]
async fn packs_fetched_once_stay_while_the_server_fails() {
    let (app, account) = signed_in("packs_offline").await;
    joined(&app, &[ROOM]).await;
    app.server.state().pack_responses.extend([
        answered_with(json!({ ROOM: {"required_state": [pack_event("cats", "cat")]} })),
        bad_gateway(),
        answered_with(json!({})),
        bad_gateway(),
    ]);

    assert_eq!(shortcodes(&account, ROOM).await, ["cat"]);
    let kept = shortcodes(&account, ROOM).await;
    assert_eq!(kept, ["cat"], "kept while the server fails");
    assert!(
        shortcodes(&account, ROOM).await.is_empty(),
        "cleared by the server"
    );
    let cleared = shortcodes(&account, ROOM).await;
    assert!(cleared.is_empty(), "still cleared while it fails");
}

/// The next run of the app has only what the last one stored to go by.
#[tokio::test(crate = "crate::testing::scoped")]
async fn packs_fetched_before_show_on_an_offline_start() {
    let (app, account) = signed_in("packs_cold_start").await;
    joined(&app, &[ROOM]).await;
    let rooms = json!({ ROOM: {"required_state": [pack_event("cats", "cat")]} });
    app.server
        .state()
        .pack_responses
        .push_back(answered_with(rooms));
    assert_eq!(shortcodes(&account, ROOM).await, ["cat"]);
    let (server, dir) = app.stop().await;
    server.state().pack_responses.push_back(bad_gateway());

    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;

    assert_eq!(shortcodes(&app.foreground(), ROOM).await, ["cat"]);
}

async fn restarted_offline(app: App) -> App {
    let (server, dir) = app.stop().await;
    server.state().pack_responses.push_back(bad_gateway());
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    App::on(server, dir, runtime, ender).await
}

async fn with_packs_fetched(test: &str, packs: Vec<Value>) -> (App, Arc<Account>) {
    let (app, account) = signed_in(test).await;
    joined(&app, &[ROOM]).await;
    let rooms = json!({ ROOM: {"required_state": packs} });
    app.server
        .state()
        .pack_responses
        .push_back(answered_with(rooms));
    shortcodes(&account, ROOM).await;
    (app, account)
}

/// What comes after a sync's rows shows once the next sync is through.
async fn sync_committed(app: &App, rooms: Value) {
    app.sync_rooms(rooms).await;
    app.sync_rooms(json!({})).await;
}

fn timeline(events: Vec<Value>) -> Value {
    json!({ ROOM: { "required_state": [], "timeline": events } })
}

fn redaction_of(event_id: &str) -> Value {
    json!({
        "type": "m.room.redaction",
        "event_id": format!("$redacting{event_id}"),
        "redacts": event_id,
        "sender": "@peer:localhost",
        "origin_server_ts": 1,
        "content": {},
    })
}

/// Nobody asks for the packs again after the edit, so sync alone has to leave
/// the store as the next run needs it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_pack_edit_sync_brought_shows_on_an_offline_start() {
    let (app, _account) =
        with_packs_fetched("packs_edit_cold", vec![pack_event("cats", "cat")]).await;

    sync_committed(&app, timeline(vec![pack_event("cats", "lion")])).await;
    let asked = app.server.state().pack_requests.len();
    assert_eq!(asked, 1, "sync alone took the edit in");
    let app = restarted_offline(app).await;

    assert_eq!(shortcodes(&app.foreground(), ROOM).await, ["lion"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_pack_redaction_sync_brought_shows_on_an_offline_start() {
    let packs = vec![pack_event("cats", "cat"), pack_event("dogs", "dog")];
    let (app, _account) = with_packs_fetched("packs_redaction_cold", packs).await;

    sync_committed(&app, timeline(vec![redaction_of("$cat")])).await;
    let app = restarted_offline(app).await;

    assert_eq!(shortcodes(&app.foreground(), ROOM).await, ["dog"]);
}

/// The memory of what the server said goes along with the store.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_reload_after_a_sync_change_shows_the_change() {
    let (app, account) =
        with_packs_fetched("packs_edit_warm", vec![pack_event("cats", "cat")]).await;

    sync_committed(&app, timeline(vec![pack_event("cats", "lion")])).await;
    app.server.state().pack_responses.push_back(bad_gateway());

    assert_eq!(shortcodes(&account, ROOM).await, ["lion"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_after_a_restart_still_tells_the_pickers() {
    let (app, _account) =
        with_packs_fetched("packs_redaction_told", vec![pack_event("cats", "cat")]).await;
    let app = restarted_offline(app).await;

    sync_committed(&app, timeline(vec![redaction_of("$cat")])).await;

    assert_eq!(app.heard.named("image_packs_changed"), [json!(ROOM)]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_tells_the_pickers_only_of_packs_fetched() {
    let (app, _account) = with_packs_fetched("packs_gap", vec![pack_event("cats", "cat")]).await;
    joined(&app, &[OTHER]).await;
    let gap = json!({ "required_state": [], "timeline": [], "limited": true, "prev_batch": "t" });

    sync_committed(&app, json!({ ROOM: gap, OTHER: gap })).await;

    assert_eq!(app.heard.named("image_packs_changed"), [json!(ROOM)]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_room_pack_state_changes_the_packs() {
    let (app, _account) =
        with_packs_fetched("packs_other_events", vec![pack_event("cats", "cat")]).await;
    let mut no_state_key = pack_event("cats", "lion");
    no_state_key
        .as_object_mut()
        .map(|event| event.remove("state_key"));
    let name = json!({
        "type": "m.room.name",
        "state_key": "",
        "event_id": "$name",
        "sender": "@peer:localhost",
        "origin_server_ts": 1,
        "content": {"name": "Packs"},
    });

    sync_committed(
        &app,
        timeline(vec![no_state_key, name, redaction_of("$unrelated")]),
    )
    .await;

    assert!(app.heard.named("image_packs_changed").is_empty());
}

/// An answer on its way when sync took a change in was true before it: it must
/// not bring back what the change took away, even for a room whose packs nobody
/// fetched before, and whoever shows them asks anew.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_overtaken_by_sync_leaves_the_store_alone() {
    let (app, account) = signed_in("packs_overtaken").await;
    joined(&app, &[ROOM]).await;
    let held = HeldAnswers::default();
    let mut old_answer =
        answered_with(json!({ ROOM: {"required_state": [pack_event("cats", "cat")]} }));
    old_answer.held = Some(held.clone());
    app.server.state().pack_responses.push_back(old_answer);
    let asking = account.clone();
    let shown = tokio::spawn(async move { shortcodes(&asking, ROOM).await });
    held.until_arrived().await;

    sync_committed(&app, timeline(vec![redaction_of("$cat")])).await;
    held.release();

    let shown = shown.await.unwrap_or_else(|error| panic!("{error:?}"));
    assert!(shown.is_empty(), "{shown:?}");
    assert_eq!(app.heard.named("image_packs_changed"), [json!(ROOM)]);
    let app = restarted_offline(app).await;
    assert!(shortcodes(&app.foreground(), ROOM).await.is_empty());
}

/// The packs come from one sliding sync request of their own that asks for
/// nothing but pack state: every pack of the open room, and only the enabled
/// pack of another room.
#[tokio::test(crate = "crate::testing::scoped")]
async fn room_packs_are_asked_for_on_a_connection_of_their_own() -> Result<(), HubError> {
    let (app, account) = signed_in("packs_connection").await;
    joined(&app, &[ROOM, OTHER]).await;
    let emote_rooms = json!({"rooms": { ROOM: {"cats": {}}, OTHER: {"dogs": {}} }});
    let rooms = json!({
        ROOM: {"required_state": [pack_event("cats", "cat"), pack_event("", "empty")]},
        OTHER: {"required_state": [pack_event("dogs", "dog"), pack_event("mice", "mouse")]},
    });
    app.server
        .state()
        .pack_responses
        .push_back(answered_with(rooms));

    let packs = collect_image_packs(
        &account,
        &session(&account),
        Some(ROOM),
        &Value::Null,
        &emote_rooms,
    )
    .await?;

    let body = app.server.state().pack_requests.first().cloned();
    let Some(body) = body else {
        panic!("no pack request was sent");
    };
    assert_eq!(body["conn_id"], json!(PACK_CONNECTION_ID));
    assert!(body.get("lists").is_none(), "{body}");
    assert_eq!(
        body["room_subscriptions"],
        json!({
            ROOM: {"required_state": [[ROOM_EMOTES, "*"]], "timeline_limit": 0},
            OTHER: {"required_state": [[ROOM_EMOTES, "dogs"]], "timeline_limit": 0},
        })
    );
    let listed: Vec<(ImagePackSource, &str, bool)> = packs
        .iter()
        .map(|pack| {
            (
                pack.source,
                pack.state_key.as_deref().unwrap_or_default(),
                pack.is_enabled_globally,
            )
        })
        .collect();
    assert_eq!(
        listed,
        [
            (ImagePackSource::User, "", false),
            (ImagePackSource::Room, "", false),
            (ImagePackSource::Room, "cats", true),
            (ImagePackSource::Global, "dogs", true),
        ]
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_uploaded_image_without_a_type_is_saved_as_what_it_was_uploaded_as()
-> Result<(), HubError> {
    let (app, account) = signed_in("packs_upload_type").await;
    answer(
        &app,
        "/media/v3/upload",
        Route::ok(json!({"content_uri": "mxc://localhost/wave"})),
    );
    let untyped = ImagePackImageData {
        mime_type: None,
        ..image("wave", "")
    };

    upload_image_to_user_pack(&account, untyped, vec![1], None).await?;

    let saved = app.server.state().account_data.get(USER_EMOTES).cloned();
    let Some(pack) = saved else {
        panic!("the pack was not saved");
    };
    assert_eq!(pack["images"]["wave"]["info"]["mimetype"], "image/png");
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_image_without_a_shortcode_is_refused_before_it_is_uploaded() {
    let (app, account) = signed_in("packs_no_shortcode").await;

    let uploaded = upload_image_to_user_pack(&account, image("  ", ""), vec![1, 2, 3], None).await;

    assert_eq!(
        uploaded.err().map(|error| error.code),
        Some(ErrorCode::Invalid)
    );
    assert!(requests(&app, "/media/v3/upload").is_empty());
}

fn plain(id: &str) -> MediaSource {
    MediaSource::Plain(format!("mxc://localhost/{id}").into())
}

fn picture() -> Vec<u8> {
    let pixels = image::RgbImage::from_pixel(8, 6, image::Rgb([200, 30, 30]));
    let mut bytes = std::io::Cursor::new(Vec::new());
    if let Err(error) = pixels.write_to(&mut bytes, image::ImageFormat::Png) {
        panic!("{error}");
    }
    bytes.into_inner()
}

/// Has the server hold `picture` encrypted, as a message of an encrypted
/// room brings it.
fn served_encrypted(app: &App, id: &str, picture: &[u8]) -> MediaSource {
    use std::io::Read;
    let mut reader = picture;
    let mut encryptor = matrix_sdk_crypto::AttachmentEncryptor::new(&mut reader);
    let mut ciphertext = Vec::new();
    if let Err(error) = encryptor.read_to_end(&mut ciphertext) {
        panic!("{error}");
    }
    let keys = encryptor.finish();
    let held = (format!("/download/localhost/{id}"), Route::file(ciphertext));
    app.server.state().outages.push(held);
    let uri = format!("mxc://localhost/{id}").into();
    let file = ruma::events::room::EncryptedFile::new(uri, keys.encryption_info, keys.hashes);
    MediaSource::Encrypted(Box::new(file))
}

fn saved_pack(app: &App) -> Value {
    let saved = app.server.state().account_data.get(USER_EMOTES).cloned();
    match saved {
        Some(pack) => pack,
        None => panic!("the pack was not saved"),
    }
}

fn pack_saves(app: &App) -> usize {
    let state = app.server.state();
    let saves = state
        .requests
        .iter()
        .filter(|(line, _)| line.starts_with("PUT") && line.contains(USER_EMOTES));
    saves.count()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_picture_goes_into_the_pack_as_a_readable_copy() -> Result<(), HubError> {
    let (app, account) = signed_in("packs_encrypted_copy").await;
    let source = served_encrypted(&app, "secret", &picture());
    let described = ImagePackImageData {
        mime_type: Some("image/jpeg".to_owned()),
        ..image("cat", "")
    };

    let packs = add_message_image_to_user_pack(&account, source, described, None).await?;

    assert_eq!(app.server.state().uploads, [picture()]);
    let pack = saved_pack(&app);
    let cat = &pack["images"]["cat"];
    assert_eq!(cat["url"], "mxc://localhost/upload1");
    assert_eq!(cat[COPY_OF], "mxc://localhost/secret");
    assert_eq!(
        cat["info"],
        json!({"w": 8, "h": 6, "mimetype": "image/png", "size": picture().len()})
    );
    assert_eq!(packs[0].images[0].url, "mxc://localhost/upload1");
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_picture_added_again_is_not_uploaded_again() -> Result<(), HubError> {
    let (app, account) = signed_in("packs_encrypted_twice").await;
    let source = served_encrypted(&app, "secret", &picture());
    add_message_image_to_user_pack(&account, source.clone(), image("cat", ""), None).await?;
    let stored = json!({ "type": USER_EMOTES, "content": saved_pack(&app) });
    super::super::account_testing::account_data_arrives(&app, vec![stored]).await;

    let packs = add_message_image_to_user_pack(&account, source, image("again", ""), None).await?;

    assert_eq!(app.server.state().uploads.len(), 1);
    assert_eq!(pack_saves(&app), 1);
    let shortcodes: Vec<&str> = packs[0]
        .images
        .iter()
        .map(|image| image.shortcode.as_str())
        .collect();
    assert_eq!(shortcodes, ["cat"]);
    Ok(())
}

/// What sync has not brought yet is still found before the pack is saved.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_copy_made_elsewhere_meanwhile_is_not_added_twice() -> Result<(), HubError> {
    let (app, account) = signed_in("packs_encrypted_elsewhere").await;
    let source = served_encrypted(&app, "secret", &picture());
    let elsewhere = json!({"images": {"cat": {
        "url": "mxc://localhost/other-copy",
        COPY_OF: "mxc://localhost/secret",
    }}});
    app.server
        .state()
        .account_data
        .insert(USER_EMOTES.to_owned(), elsewhere.clone());

    add_message_image_to_user_pack(&account, source, image("again", ""), None).await?;

    assert!(requests(&app, "/download/").is_empty());
    assert!(app.server.state().uploads.is_empty());
    assert_eq!(pack_saves(&app), 0);
    assert_eq!(saved_pack(&app), elsewhere);
    Ok(())
}

/// Sync has not brought the pack the first one saved.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_picture_added_again_right_away_is_not_uploaded_again() -> Result<(), HubError> {
    let (app, account) = signed_in("packs_encrypted_unsynced").await;
    let source = served_encrypted(&app, "secret", &picture());

    add_message_image_to_user_pack(&account, source.clone(), image("cat", ""), None).await?;
    let packs = add_message_image_to_user_pack(&account, source, image("again", ""), None).await?;

    assert_eq!(app.server.state().uploads.len(), 1);
    assert_eq!(pack_saves(&app), 1);
    assert_eq!(packs[0].images.len(), 1);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_picture_added_twice_at_once_is_uploaded_once() -> Result<(), HubError> {
    let (app, account) = signed_in("packs_encrypted_at_once").await;
    let source = served_encrypted(&app, "secret", &picture());

    let (first, second) = tokio::join!(
        add_message_image_to_user_pack(&account, source.clone(), image("cat", ""), None),
        add_message_image_to_user_pack(&account, source, image("again", ""), None),
    );

    first?;
    second?;
    assert_eq!(app.server.state().uploads.len(), 1);
    assert_eq!(pack_saves(&app), 1);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_picture_that_cannot_be_told_free_of_metadata_is_not_uploaded() {
    let (app, account) = signed_in("packs_encrypted_unreadable").await;
    let source = served_encrypted(&app, "secret", b"no picture this app can read");

    let added = add_message_image_to_user_pack(&account, source, image("cat", ""), None).await;

    let refusal = added.err().map(|error| error.code);
    assert_eq!(refusal, Some(ErrorCode::MetadataNotRemovable));
    assert!(app.server.state().uploads.is_empty());
    assert_eq!(pack_saves(&app), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_readable_picture_is_added_as_it_is_and_only_once() -> Result<(), HubError> {
    let (app, account) = signed_in("packs_plain_once").await;

    add_message_image_to_user_pack(&account, plain("wave"), image("wave", ""), None).await?;
    add_message_image_to_user_pack(&account, plain("wave"), image("hello", ""), None).await?;

    assert!(app.server.state().uploads.is_empty());
    assert_eq!(pack_saves(&app), 1);
    let pack = saved_pack(&app);
    assert_eq!(pack["images"]["wave"]["url"], "mxc://localhost/wave");
    assert!(pack["images"]["wave"].get(COPY_OF).is_none());
    assert!(pack["images"].get("hello").is_none());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_picture_named_like_another_gets_a_shortcode_of_its_own() -> Result<(), HubError> {
    let (app, account) = signed_in("packs_shortcode_taken").await;

    for id in ["first", "second", "third"] {
        add_message_image_to_user_pack(&account, plain(id), image("cat", ""), None).await?;
    }

    let pack = saved_pack(&app);
    assert_eq!(pack["images"]["cat"]["url"], "mxc://localhost/first");
    assert_eq!(pack["images"]["cat_2"]["url"], "mxc://localhost/second");
    assert_eq!(pack["images"]["cat_3"]["url"], "mxc://localhost/third");
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_picture_without_a_shortcode_is_refused_before_it_is_fetched() {
    let (app, account) = signed_in("packs_message_no_shortcode").await;
    let source = served_encrypted(&app, "secret", &picture());

    let added = add_message_image_to_user_pack(&account, source, image(" ", ""), None).await;

    assert_eq!(
        added.err().map(|error| error.code),
        Some(ErrorCode::Invalid)
    );
    assert!(requests(&app, "/download/").is_empty());
    assert!(app.server.state().uploads.is_empty());
}

/// The acceptance of the account pack listener: what another device does to
/// the account's own pack, or to which room packs count everywhere, reloads
/// every picker.
#[tokio::test(crate = "crate::testing::scoped")]
async fn another_devices_pack_change_shows_without_a_restart() {
    use super::super::account_testing::account_data_arrives;
    let (app, _account) = signed_in("packs_account_live").await;
    let pack = json!({ "type": USER_EMOTES, "content": {"images": {}} });
    let rooms = json!({ "type": EMOTE_ROOMS, "content": {"rooms": {}} });

    account_data_arrives(&app, vec![pack]).await;
    account_data_arrives(&app, vec![rooms]).await;

    let heard = app.heard.named("image_packs_changed");
    assert_eq!(heard, [Value::Null, Value::Null]);
}

/// The acceptance of the room pack listener, end to end: a pack that arrives
/// in a room's timeline tells that room, and the reload asks the server anew
/// rather than answering from what it asked before.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_pack_edit_shows_without_a_restart() {
    let (app, account) = signed_in("packs_room_live").await;
    joined(&app, &[ROOM]).await;
    let rooms = json!({ ROOM: {"required_state": [pack_event("cats", "cat")]} });
    app.server
        .state()
        .pack_responses
        .push_back(answered_with(rooms));
    assert_eq!(shortcodes(&account, ROOM).await, ["cat"]);

    let mut update = json!({ "timeline": [pack_event("cats", "lion")] });
    update["required_state"] = json!([]);
    sync_committed(&app, json!({ ROOM: update })).await;
    let edited = json!({ ROOM: {"required_state": [pack_event("cats", "lion")]} });
    app.server
        .state()
        .pack_responses
        .push_back(answered_with(edited));

    assert_eq!(app.heard.named("image_packs_changed"), [json!(ROOM)]);
    assert_eq!(shortcodes(&account, ROOM).await, ["lion"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_pack_edit_keeps_what_the_server_had() -> Result<(), HubError> {
    let (app, account) = signed_in("packs_edit_keeps").await;
    let content = json!({"images": {"old": {"url": "mxc://localhost/old"}}, "other": 1});
    app.server
        .state()
        .account_data
        .insert(USER_EMOTES.to_owned(), content);

    add_message_image_to_user_pack(&account, plain("wave"), image("wave", ""), None).await?;
    remove_image_from_user_pack(&account, "old", None).await?;

    let saved = app.server.state().account_data.get(USER_EMOTES).cloned();
    let Some(pack) = saved else {
        panic!("the pack was not saved");
    };
    assert_eq!(pack["other"], 1);
    assert!(pack["images"].get("old").is_none());
    assert_eq!(pack["images"]["wave"]["url"], "mxc://localhost/wave");
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn enabling_a_room_pack_keeps_the_others() -> Result<(), HubError> {
    let (app, account) = signed_in("packs_enable").await;
    joined(&app, &[ROOM]).await;
    let content = json!({"rooms": { OTHER: {"dogs": {}} }});
    app.server
        .state()
        .account_data
        .insert(EMOTE_ROOMS.to_owned(), content);

    set_image_pack_enabled_globally(&account, ROOM, "cats", true, None).await?;

    let saved = app.server.state().account_data.get(EMOTE_ROOMS).cloned();
    assert_eq!(
        saved,
        Some(json!({"rooms": { OTHER: {"dogs": {}}, ROOM: {"cats": {}} }}))
    );
    Ok(())
}
