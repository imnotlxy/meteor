//! Account operations against a real homeserver, with another real device of
//! the account and a real second user:
//!
//! ```text
//! METEOR_TEST_HOMESERVER=http://127.0.0.1:PORT cargo nextest run -p meteor-matrix \
//!     --run-ignored only -j1 -E 'test(/ops::account_live/)'
//! ```
//!
//! The homeserver needs the accounts `tpl1` and `tpl2`, each with its name and
//! `-pass` as password, as those of `mt-hs` have. The tests share the account
//! data of `tpl1`, which is why they run one at a time, on a new server.

use super::*;
use crate::{
    accounts::{Account, AccountManager, PasswordLogin, SyncPolicy},
    crypto::test_server::restored_net,
    runtime::{
        MatrixRuntime, Session,
        testing::{Heard, Heards, SessionEnder},
    },
    testing::{ScratchDir, scratch_dir},
    timelines::TimelineTarget,
};
use meteor_dto::{
    DeleteDeviceOutcome, ErrorCode, ImagePackData, ImagePackSource, JoinRuleData,
    NewRoomAccessData, PresenceStateData, RoomNotificationModeData,
};
use meteor_net::{AuthFlow, Net, SessionStore};
use ruma::{
    EventId, OwnedDeviceId, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, TransactionId, UserId,
    api::client::{
        config::set_global_account_data,
        device::get_device,
        membership::join_room_by_id,
        message::send_message_event,
        presence::get_presence,
        push::{delete_pushrule, get_pushers, set_pushrule},
        redact::redact_event,
        room::create_room,
        state::send_state_event,
        sync::sync_events,
    },
    events::{
        AnyStateEventContent, AnySyncEphemeralRoomEvent, GlobalAccountDataEventType,
        StateEventType,
        relation::Thread,
        room::message::{Relation, RoomMessageEventContent},
    },
    push::{NewPushRule, NewSimplePushRule, RuleKind},
    serde::Raw,
};
use serde_json::{Value, json};
use std::{env, sync::Arc, time::Duration};
use tokio::sync::broadcast::error::RecvError;

const HOMESERVER: &str = "METEOR_TEST_HOMESERVER";
const ROOM_EMOTES: &str = "im.ponies.room_emotes";

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn homeserver() -> String {
    match env::var(HOMESERVER) {
        Ok(url) => url,
        Err(_) => panic!("set {HOMESERVER} to a private homeserver"),
    }
}

/// A signed-in connection that is no app: another device, or another user.
struct Peer {
    net: Net,
    user_id: OwnedUserId,
    device_id: OwnedDeviceId,
    _dir: ScratchDir,
}

async fn peer(test: &str, user: &str) -> Peer {
    let flow = must(AuthFlow::discover(&homeserver()).await);
    let Ok(login) = flow
        .password_login(user, &format!("{user}-pass"), None)
        .await
    else {
        panic!("logging in failed");
    };
    let dir = scratch_dir(&format!("{test}_{user}"));
    let store = SessionStore::at(dir.to_path_buf());
    must(store.save(&format!("{}/", homeserver()), login.session.clone()));
    let meta = login.session.meta();
    Peer {
        net: restored_net(&dir),
        user_id: meta.user_id.clone(),
        device_id: meta.device_id.clone(),
        _dir: dir,
    }
}

impl Peer {
    async fn put_account_data(&self, event_type: &str, content: Value) {
        let raw = must(Raw::new(&content)).cast_unchecked();
        let request = set_global_account_data::v3::Request::new_raw(
            self.user_id.clone(),
            GlobalAccountDataEventType::from(event_type),
            raw,
        );
        must(self.net.send(request).await);
    }

    async fn put_pack(&self, room_id: &RoomId, state_key: &str, content: Value) -> OwnedEventId {
        let raw = must(Raw::new(&content)).cast_unchecked::<AnyStateEventContent>();
        let request = send_state_event::v3::Request::new_raw(
            room_id.to_owned(),
            StateEventType::from(ROOM_EMOTES),
            state_key.to_owned(),
            raw,
        );
        must(self.net.send(request).await).event_id
    }

    async fn room_with(&self, invited: &UserId) -> OwnedRoomId {
        let mut request = create_room::v3::Request::new();
        request.invite = vec![invited.to_owned()];
        must(self.net.send(request).await).room_id
    }

    async fn says(&self, room_id: &RoomId, body: &str) -> OwnedEventId {
        let request = send_message_event::v3::Request::new(
            room_id.to_owned(),
            TransactionId::new(),
            &RoomMessageEventContent::text_plain(body),
        );
        must(self.net.send(must(request)).await).event_id
    }

    async fn replies(&self, room_id: &RoomId, root: &EventId, body: &str) -> OwnedEventId {
        let mut content = RoomMessageEventContent::text_plain(body);
        content.relates_to = Some(Relation::Thread(Thread::plain(
            root.to_owned(),
            root.to_owned(),
        )));
        let request = send_message_event::v3::Request::new(
            room_id.to_owned(),
            TransactionId::new(),
            &content,
        );
        must(self.net.send(must(request)).await).event_id
    }

    /// Listens to sync until `wanted` is among the receipts of `reader` in
    /// `room_id`, as (type, event), and returns all it heard of until then.
    async fn until_receipt(
        &self,
        room_id: &RoomId,
        reader: &UserId,
        wanted: (&str, &EventId),
    ) -> Vec<(String, OwnedEventId)> {
        let mut heard = Vec::new();
        let mut since = None;
        loop {
            let mut request = sync_events::v3::Request::new();
            request.since = since;
            request.timeout = Some(Duration::from_secs(5));
            let answer = must(self.net.send(request).await);
            since = Some(answer.next_batch);
            if let Some(room) = answer.rooms.join.get(room_id) {
                heard.extend(
                    room.ephemeral
                        .events
                        .iter()
                        .flat_map(|event| receipts_of(event, reader)),
                );
            }
            if heard
                .iter()
                .any(|(kind, event)| kind == wanted.0 && event == wanted.1)
            {
                return heard;
            }
        }
    }
}

fn receipts_of(
    event: &Raw<AnySyncEphemeralRoomEvent>,
    reader: &UserId,
) -> Vec<(String, OwnedEventId)> {
    let event = must(event.deserialize_as_unchecked::<Value>());
    if event["type"] != "m.receipt" {
        return Vec::new();
    }
    let mut receipts = Vec::new();
    for (event_id, kinds) in event["content"].as_object().into_iter().flatten() {
        for (kind, users) in kinds.as_object().into_iter().flatten() {
            if users.get(reader.as_str()).is_some() {
                receipts.push((
                    kind.clone(),
                    must(OwnedEventId::try_from(event_id.as_str())),
                ));
            }
        }
    }
    receipts
}

/// `tpl1` as the app runs it.
struct Live {
    manager: Arc<AccountManager>,
    heard: Arc<Heards>,
    account: Arc<Account>,
    session: Arc<Session>,
    _dir: ScratchDir,
}

async fn app(test: &str) -> Live {
    let dir = scratch_dir(test);
    let ender = SessionEnder::default();
    let heard = Arc::new(Heards::default());
    let manager = AccountManager::new(
        heard.clone(),
        Arc::new(MatrixRuntime::new(ender.callback())),
        SyncPolicy::ForegroundOnly,
    );
    manager.configure(dir.to_path_buf()).await;
    let login = PasswordLogin {
        homeserver_url: homeserver(),
        username: "tpl1".to_owned(),
        password: "tpl1-pass".to_owned(),
        device_id: None,
        expected_user_id: None,
    };
    must(manager.password_login(&manager.issue(None), login).await);
    let Some(account) = manager.foreground() else {
        panic!("no account is running");
    };
    let Some(session) = account.session() else {
        panic!("the account has ended");
    };
    Live {
        manager,
        heard,
        account,
        session,
        _dir: dir,
    }
}

impl Live {
    fn user_id(&self) -> OwnedUserId {
        match self.session.net.meta() {
            Some(meta) => meta.user_id.clone(),
            None => panic!("not signed in"),
        }
    }

    fn device_id(&self) -> OwnedDeviceId {
        match self.session.net.meta() {
            Some(meta) => meta.device_id.clone(),
            None => panic!("not signed in"),
        }
    }

    /// Joins `room_id`, to which it was invited, once sync told of the invite.
    async fn joins(&self, room_id: &RoomId) {
        self.heard.until_listed(room_id.as_str()).await;
        let request = join_room_by_id::v3::Request::new(room_id.to_owned());
        must(self.session.net.send(request).await);
        self.until_row(room_id, |row| row.get("isInvite") != Some(&json!(true)))
            .await;
    }

    async fn until_row(&self, room_id: &RoomId, wanted: impl Fn(&Value) -> bool) {
        let mut changes = self.session.rooms.subscribe();
        loop {
            let snapshot = self.session.rooms.snapshot();
            let row = snapshot
                .rows
                .iter()
                .find(|row| row.room_id == room_id.as_str());
            let row = row.and_then(|row| serde_json::from_slice::<Value>(&row.encoded).ok());
            if row.as_ref().is_some_and(&wanted) {
                return;
            }
            match changes.recv().await {
                Ok(_) | Err(RecvError::Lagged(_)) => {}
                Err(RecvError::Closed) => panic!("the rooms went away"),
            }
        }
    }

    /// Waits for one more `image_packs_changed` of `room_id` than `before`.
    async fn until_told_of_packs(&self, room_id: &RoomId, before: usize) {
        let room = json!(room_id.as_str());
        let told = move |heard: &[Heard]| {
            let told = heard
                .iter()
                .filter(|heard| heard.name == "image_packs_changed" && heard.data == room);
            told.count() > before
        };
        self.heard.until(told).await;
    }

    fn times_told_of_packs(&self, room_id: &RoomId) -> usize {
        let heard = self.heard.named("image_packs_changed");
        let room = json!(room_id.as_str());
        heard.iter().filter(|told| **told == room).count()
    }

    async fn room_packs(&self, room_id: &RoomId) -> Vec<ImagePackData> {
        let packs = must(image_packs(&self.account, Some(room_id.as_str())).await);
        let is_of_room = |pack: &ImagePackData| pack.source == ImagePackSource::Room;
        packs.into_iter().filter(is_of_room).collect()
    }

    async fn stops(self) {
        self.manager.shutdown().await;
    }
}

fn pack(display_name: &str, shortcodes: &[&str]) -> Value {
    let images = shortcodes.iter().map(|shortcode| {
        let image = json!({ "url": format!("mxc://localhost/{shortcode}") });
        ((*shortcode).to_owned(), image)
    });
    let images: serde_json::Map<String, Value> = images.collect();
    json!({ "pack": { "display_name": display_name }, "images": images })
}

fn shortcodes(pack: &ImagePackData) -> Vec<&str> {
    let mut shortcodes: Vec<&str> = pack
        .images
        .iter()
        .map(|image| image.shortcode.as_str())
        .collect();
    shortcodes.sort_unstable();
    shortcodes
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_private_receipt_reaches_only_own_devices() {
    const TEST: &str = "live_private_receipt";
    let app = app(TEST).await;
    let own_device = peer(TEST, "tpl1").await;
    let writer = peer(TEST, "tpl2").await;
    let reader = app.user_id();
    let room_id = writer.room_with(&reader).await;
    app.joins(&room_id).await;
    let unread = |count: u32| move |row: &Value| row.get("unreadCount") == Some(&json!(count));

    let first = writer.says(&room_id, "read privately").await;
    app.until_row(&room_id, unread(1)).await;
    app.account.settings().set_send_read_receipts(false);
    must(mark_room_as_read(&app.account, room_id.as_str()).await);
    let own = own_device
        .until_receipt(&room_id, &reader, ("m.read.private", &first))
        .await;
    assert!(own.iter().all(|(kind, _)| kind != "m.read"), "{own:?}");

    let second = writer.says(&room_id, "read publicly").await;
    app.until_row(&room_id, unread(1)).await;
    app.account.settings().set_send_read_receipts(true);
    must(mark_room_as_read(&app.account, room_id.as_str()).await);
    let heard = writer
        .until_receipt(&room_id, &reader, ("m.read", &second))
        .await;

    // Receipts arrive in order, so one for the first message would have come
    // before the public one.
    assert!(
        heard.iter().all(|(_, event_id)| *event_id != first),
        "the writer saw {heard:?}"
    );
    assert!(
        heard.iter().all(|(kind, _)| kind != "m.read.private"),
        "the writer saw {heard:?}"
    );
    app.stops().await;
}

/// The count the room's timeline shows on `root`.
fn replies_shown(app: &Live, target: &TimelineTarget, root: &EventId) -> Option<u64> {
    let snapshot = app.account.timelines().current(&target.key())?;
    snapshot.items.iter().find_map(|item| {
        let message: Value = serde_json::from_slice(&item.encoded).ok()?;
        (message["eventId"] == root.as_str())
            .then(|| message["threadSummary"]["numReplies"].as_u64())
            .flatten()
    })
}

/// Far enough back for the root to come from `/messages`, with the summary of
/// the server, and not from sync.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_thread_paged_in_counts_what_comes_and_goes_after_it() {
    const TEST: &str = "live_thread_count";
    let app = app(TEST).await;
    let writer = peer(TEST, "tpl2").await;
    let room_id = writer.room_with(&app.user_id()).await;
    let root = writer.says(&room_id, "root").await;
    let first = writer.replies(&room_id, &root, "first").await;
    writer.replies(&room_id, &root, "second").await;
    writer.replies(&room_id, &root, "third").await;
    for number in 0..40 {
        writer.says(&room_id, &format!("filler {number}")).await;
    }
    app.joins(&room_id).await;

    let target = TimelineTarget::room(&room_id);
    must(app.session.timelines.open(&target).await);
    while replies_shown(&app, &target, &root).is_none() {
        must(app.session.timelines.load_previous(&target, 20).await);
    }
    let shows = |count: u64| {
        let (app, target, root) = (&app, &target, &root);
        move |_: &[Heard]| replies_shown(app, target, root) == Some(count)
    };
    app.heard.until(shows(3)).await;

    writer.replies(&room_id, &root, "fourth").await;
    app.heard.until(shows(4)).await;

    let transaction = TransactionId::new();
    let request = redact_event::v3::Request::new(room_id.clone(), first, transaction);
    must(writer.net.send(request).await);
    app.heard.until(shows(3)).await;
    app.stops().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn another_devices_account_data_shows_without_a_restart() {
    const TEST: &str = "live_account_data";
    let app = app(TEST).await;
    let other_device = peer(TEST, "tpl1").await;

    // Written first, so that the emoji showing proves the pack committed: a pack
    // event alone may be of the settings earlier tests left on this account.
    other_device
        .put_account_data("im.ponies.user_emotes", pack("Mine", &["mine"]))
        .await;
    let ignored = json!({ "ignored_users": { "@someone:localhost": {} } });
    other_device
        .put_account_data("m.ignored_user_list", ignored)
        .await;
    let emoji = json!({ "recent_emoji": [{ "emoji": "🦄", "total": 3 }] });
    other_device.put_account_data("m.recent_emoji", emoji).await;

    let told = |name: &'static str, data: Value| {
        move |heard: &[Heard]| {
            heard
                .iter()
                .any(|heard| heard.name == name && heard.data == data)
        }
    };
    app.heard
        .until(told("ignored_users", json!(["@someone:localhost"])))
        .await;
    app.heard.until(told("recent_emoji", json!(["🦄"]))).await;
    app.heard
        .until(told("image_packs_changed", Value::Null))
        .await;
    let packs = must(image_packs(&app.account, None).await);
    assert_eq!(shortcodes(&packs[0]), ["mine"]);
    app.stops().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn ignoring_reaches_the_server_and_comes_back_through_sync() {
    let app = app("live_ignore").await;
    let ghost = "@ghost:localhost";

    must(set_user_ignored(&app.account, ghost, true).await);

    let ghost_told = |heard: &[Heard]| {
        let mut lists = heard.iter().filter(|heard| heard.name == "ignored_users");
        lists
            .next_back()
            .is_some_and(|list| list.data.to_string().contains("@ghost:localhost"))
    };
    app.heard.until(ghost_told).await;
    assert!(must(ignored_users(&app.account).await).contains(&ghost.to_owned()));

    must(set_user_ignored(&app.account, ghost, false).await);

    let ghost_gone = |heard: &[Heard]| {
        let mut lists = heard.iter().filter(|heard| heard.name == "ignored_users");
        lists
            .next_back()
            .is_some_and(|list| !list.data.to_string().contains("@ghost:localhost"))
    };
    app.heard.until(ghost_gone).await;
    app.stops().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_room_pack_and_its_edits_reach_the_picker() {
    const TEST: &str = "live_room_pack";
    let app = app(TEST).await;
    let owner = peer(TEST, "tpl2").await;
    let room_id = owner.room_with(&app.user_id()).await;
    app.joins(&room_id).await;

    let before = app.times_told_of_packs(&room_id);
    owner
        .put_pack(&room_id, "cats", pack("Cats", &["cat"]))
        .await;
    app.until_told_of_packs(&room_id, before).await;
    let packs = app.room_packs(&room_id).await;
    assert_eq!(packs.len(), 1, "{packs:?}");
    assert_eq!(packs[0].display_name, "Cats");
    assert_eq!(packs[0].source, ImagePackSource::Room);
    assert_eq!(packs[0].state_key.as_deref(), Some("cats"));
    assert_eq!(shortcodes(&packs[0]), ["cat"]);

    let before = app.times_told_of_packs(&room_id);
    owner
        .put_pack(&room_id, "cats", pack("Cats", &["cat", "kitten"]))
        .await;
    app.until_told_of_packs(&room_id, before).await;
    let packs = app.room_packs(&room_id).await;
    assert_eq!(packs.len(), 1, "{packs:?}");
    assert_eq!(shortcodes(&packs[0]), ["cat", "kitten"]);

    // Element removes a pack by emptying its state.
    owner.put_pack(&room_id, "cats", json!({})).await;
    assert!(app.room_packs(&room_id).await.is_empty());
    app.stops().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_pack_enabled_everywhere_is_offered_in_other_rooms() {
    const TEST: &str = "live_global_pack";
    let app = app(TEST).await;
    let owner = peer(TEST, "tpl2").await;
    let pack_room = owner.room_with(&app.user_id()).await;
    let other_room = owner.room_with(&app.user_id()).await;
    app.joins(&pack_room).await;
    app.joins(&other_room).await;
    owner.put_pack(&pack_room, "", pack("Dogs", &["dog"])).await;
    owner
        .put_pack(&pack_room, "unused", pack("Unused", &["mouse"]))
        .await;

    let packs = set_image_pack_enabled_globally(
        &app.account,
        pack_room.as_str(),
        "",
        true,
        Some(other_room.as_str()),
    )
    .await;

    let packs = must(packs);
    let global: Vec<&ImagePackData> = packs
        .iter()
        .filter(|pack| pack.source == ImagePackSource::Global)
        .collect();
    assert_eq!(global.len(), 1, "{packs:?}");
    assert_eq!(global[0].display_name, "Dogs");
    assert_eq!(shortcodes(global[0]), ["dog"]);
    app.stops().await;
}

/// A redaction names only the event it removes, so that it is a pack's shows
/// from the pack events fetched.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_redacted_pack_leaves_the_picker() {
    const TEST: &str = "live_redacted_pack";
    let app = app(TEST).await;
    let owner = peer(TEST, "tpl2").await;
    let room_id = owner.room_with(&app.user_id()).await;
    app.joins(&room_id).await;
    // Each pack told of on its own, so that no late news of one stands in for
    // the redaction's.
    let before = app.times_told_of_packs(&room_id);
    owner
        .put_pack(&room_id, "dogs", pack("Dogs", &["dog"]))
        .await;
    app.until_told_of_packs(&room_id, before).await;
    let before = app.times_told_of_packs(&room_id);
    let cats = owner
        .put_pack(&room_id, "cats", pack("Cats", &["cat"]))
        .await;
    app.until_told_of_packs(&room_id, before).await;
    let names = |packs: Vec<ImagePackData>| {
        let mut names: Vec<String> = packs.into_iter().map(|pack| pack.display_name).collect();
        names.sort_unstable();
        names
    };
    assert_eq!(names(app.room_packs(&room_id).await), ["Cats", "Dogs"]);

    let before = app.times_told_of_packs(&room_id);
    let transaction = TransactionId::new();
    let request = redact_event::v3::Request::new(room_id.clone(), cats, transaction);
    must(owner.net.send(request).await);
    app.until_told_of_packs(&room_id, before).await;

    assert_eq!(names(app.room_packs(&room_id).await), ["Dogs"]);
    app.stops().await;
}

/// The acceptance of the own presence: another user sees what the app says,
/// and the batch worker brings theirs.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn others_see_the_own_presence_and_the_app_sees_theirs() {
    const TEST: &str = "live_presence";
    let app = app(TEST).await;
    let other = peer(TEST, "tpl2").await;
    let room_id = other.room_with(&app.user_id()).await;
    app.joins(&room_id).await;

    must(set_own_presence(&app.account, "online".to_owned()).await);

    let request = get_presence::v3::Request::new(app.user_id());
    let seen = must(other.net.send(request).await);
    assert_eq!(seen.presence.as_str(), "online");

    let request = ruma::api::client::presence::set_presence::v3::Request::new(
        other.user_id.clone(),
        ruma::presence::PresenceState::Online,
    );
    must(other.net.send(request).await);
    let user_id = other.user_id.to_string();
    let at_once = must(user_presences(&app.account, vec![user_id.clone()]));
    assert_eq!(at_once[0].presence, PresenceStateData::Unknown);
    let wanted = user_id.clone();
    let told = move |heard: &[Heard]| {
        let batches = heard
            .iter()
            .filter(|heard| heard.name == "presence_changed");
        let mut users =
            batches.flat_map(|heard| heard.data.as_array().cloned().unwrap_or_default());
        users.any(|user| user["userId"] == wanted.as_str() && user["presence"] == "online")
    };
    app.heard.until(told).await;
    app.stops().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn devices_are_listed_renamed_and_signed_out_with_the_password() {
    const TEST: &str = "live_devices";
    let app = app(TEST).await;
    let other_device = peer(TEST, "tpl1").await;
    let other_id = other_device.device_id.to_string();

    let devices = must(list_devices(&app.account).await);
    let own = devices
        .iter()
        .find(|device| device.device_id == app.device_id().as_str());
    assert!(own.is_some_and(|device| device.is_current_device));
    assert!(devices.iter().any(|device| device.device_id == other_id));

    must(rename_device(&app.account, &other_id, " Phone ").await);
    let request = get_device::v3::Request::new(other_device.device_id.clone());
    let device = must(app.session.net.send(request).await).device;
    assert_eq!(device.display_name.as_deref(), Some("Phone"));

    let asked = must(delete_device(&app.account, &other_id, None).await);
    assert!(
        matches!(asked, DeleteDeviceOutcome::PasswordRequired),
        "{asked:?}"
    );
    let wrong = delete_device(&app.account, &other_id, Some("wrong".to_owned())).await;
    assert_eq!(
        wrong.err().map(|error| error.code),
        Some(ErrorCode::IncorrectPassword)
    );
    let password = Some("tpl1-pass".to_owned());
    let deleted = must(delete_device(&app.account, &other_id, password).await);
    assert!(
        matches!(deleted, DeleteDeviceOutcome::Deleted),
        "{deleted:?}"
    );

    let devices = must(list_devices(&app.account).await);
    assert!(!devices.iter().any(|device| device.device_id == other_id));
    app.stops().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_mode_set_here_or_on_another_device_shows_in_the_room_list() {
    const TEST: &str = "live_mode";
    let app = app(TEST).await;
    let other_device = peer(TEST, "tpl1").await;
    let new = NewRoom {
        name: "Modes".to_owned(),
        topic: None,
        alias: None,
        invitees: Vec::new(),
        access: NewRoomAccessData {
            join_rule: JoinRuleData::Invite,
            publish_in_directory: false,
        },
        is_encrypted: false,
        parent_space: None,
    };
    let created = must(create_room(&app.account, new).await);
    let room_id = must(RoomId::parse(created.room_id));
    let shows = |mode: &'static str| move |row: &Value| row["notificationMode"] == mode;

    let mode = RoomNotificationModeData::Mute;
    must(set_room_notification_mode(&app.account, room_id.as_str(), mode).await);
    app.until_row(&room_id, shows("mute")).await;
    let mode = RoomNotificationModeData::AllMessages;
    must(set_room_notification_mode(&app.account, room_id.as_str(), mode).await);
    app.until_row(&room_id, shows("allMessages")).await;

    let request = delete_pushrule::v3::Request::new(RuleKind::Room, room_id.to_string());
    must(other_device.net.send(request).await);
    let rule = NewSimplePushRule::new(room_id.clone(), Vec::new());
    let request = set_pushrule::v3::Request::new(NewPushRule::Room(rule));
    must(other_device.net.send(request).await);

    app.until_row(&room_id, shows("mentionsOnly")).await;
    app.stops().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn the_profile_changes_on_the_server() {
    let app = app("live_profile").await;

    let info = update_account_profile(
        &app.account,
        Some("Tee".to_owned()),
        AvatarChange::Replace {
            content_type: Some("image/png".to_owned()),
            data: vec![0x89, b'P', b'N', b'G'],
        },
    )
    .await;

    let info = must(info);
    assert_eq!(info.display_name, "Tee");
    let Some(avatar_url) = info.avatar_url else {
        panic!("the avatar was not set");
    };
    let bytes = must(account_avatar(&app.account, &avatar_url, 32, 32).await);
    assert!(bytes.is_some());

    let info = must(update_account_profile(&app.account, None, AvatarChange::Remove).await);
    assert_eq!(info.display_name, "Tee");
    assert_eq!(info.avatar_url, None);
    app.stops().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_pusher_is_registered_and_deleted() {
    let app = app("live_pusher").await;
    let pusher = NewPusher {
        pushkey: "live-key".to_owned(),
        app_id: "cc.lxy.meteor.test".to_owned(),
        gateway_url: "https://push.example.org/_matrix/push/v1/notify".to_owned(),
        data_message: None,
        device_display_name: None,
        lang: "en".to_owned(),
    };

    must(set_pusher(&app.account, pusher).await);

    let listed = must(app.session.net.send(get_pushers::v3::Request::new()).await);
    assert!(
        listed
            .pushers
            .iter()
            .any(|pusher| pusher.ids.pushkey == "live-key")
    );

    let (key, id) = ("live-key".to_owned(), "cc.lxy.meteor.test".to_owned());
    must(delete_pusher(&app.account, key, id).await);

    let listed = must(app.session.net.send(get_pushers::v3::Request::new()).await);
    assert!(
        !listed
            .pushers
            .iter()
            .any(|pusher| pusher.ids.pushkey == "live-key")
    );
    app.stops().await;
}
