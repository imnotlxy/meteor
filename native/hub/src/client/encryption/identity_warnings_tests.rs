//! Identity warnings against a homeserver that serves Bob's cross-signing
//! keys as each test sets them, signed with keys the test generates.

use crate::client::session::tasks::SessionTasks;
use crate::client::{
    encryption::identity_warnings::{
        acknowledge_identity_change, follow_while_shown, handled_batches_for_tests,
        is_followed_for_tests, room_identity_warnings, spawn_identity_changes_listener,
        stored_identity_status,
    },
    rooms::members::room_members,
    session::lifecycle::{
        MAIN_SESSION_TESTS, current_session, replace_client_for_tests, replace_session_for_tests,
        run_in_session,
    },
    testing::homeserver::{OWN_USER_ID, Requests, Route, routed_client_with_state},
    timeline::{TimelineTarget, close_timeline, ensure_room_timeline, open_room_timeline},
};
use crate::dto::{IdentityWarningData, IdentityWarningKindData, UserVerificationStatusData};
use crate::error::ErrorCode;
use crate::ffi::events::posted_events_for_tests;
use matrix_sdk::{
    Client, Room,
    config::SyncSettings,
    ruma::{RoomId, UserId, canonical_json::to_canonical_value},
};
use matrix_sdk_crypto::vodozemac::Ed25519SecretKey;
use serde_json::{Value, json};
use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

const ROOM: &str = "!identity-warnings:localhost";
const BOB: &str = "@bob:localhost";
const OTHER_ROOM: &str = "!other-shared-room:localhost";

/// Bob's master and self-signing keys.
struct CrossSigningIdentity {
    master: Ed25519SecretKey,
    self_signing: Ed25519SecretKey,
}

impl CrossSigningIdentity {
    fn new() -> Self {
        Self {
            master: Ed25519SecretKey::new(),
            self_signing: Ed25519SecretKey::new(),
        }
    }

    fn master_public_key(&self) -> String {
        self.master.public_key().to_base64()
    }

    fn master_key(&self) -> Value {
        cross_signing_key("master", &self.master_public_key())
    }

    fn self_signing_key(&self) -> Value {
        let mut key =
            cross_signing_key("self_signing", &self.self_signing.public_key().to_base64());
        let signature = self.master.sign(canonical(&key).as_bytes()).to_base64();
        key["signatures"] = json!({
            BOB: { format!("ed25519:{}", self.master_public_key()): signature },
        });
        key
    }
}

fn cross_signing_key(usage: &str, public_key: &str) -> Value {
    json!({
        "user_id": BOB,
        "usage": [usage],
        "keys": { format!("ed25519:{public_key}"): public_key },
    })
}

fn canonical(value: &Value) -> String {
    match to_canonical_value(value) {
        Ok(value) => value.to_string(),
        Err(error) => panic!("not canonical JSON: {error:?}"),
    }
}

/// Answers `/keys/query` with Bob's current identity, carrying over the
/// signatures the client uploaded for that master key, as a homeserver
/// would once the client verified Bob.
fn keys_query_response(identity: &CrossSigningIdentity, requests: &Requests) -> Value {
    let master_public_key = identity.master_public_key();
    let mut master_key = identity.master_key();
    for upload in requests.json_bodies("/keys/signatures/upload") {
        if let Some(signed) = upload[BOB].get(&master_public_key) {
            master_key["signatures"] = signed["signatures"].clone();
        }
    }
    json!({
        "device_keys": { BOB: {} },
        "master_keys": { BOB: master_key },
        "self_signing_keys": { BOB: identity.self_signing_key() },
        "user_signing_keys": {},
        "failures": {},
    })
}

struct Setup {
    client: Arc<Client>,
    room: Room,
    bob_identity: Arc<Mutex<CrossSigningIdentity>>,
    /// Answers the next `/sync` instead of the homeserver's fixed response.
    next_sync: Arc<Mutex<Option<Value>>>,
}

impl Setup {
    /// Joins an encrypted room with Bob in it and installs the client as
    /// the main one.
    async fn new() -> Self {
        let bob_identity = Arc::new(Mutex::new(CrossSigningIdentity::new()));
        let next_sync = Arc::new(Mutex::new(None::<Value>));
        let requests = Requests::default();
        let served_identity = bob_identity.clone();
        let served_requests = requests.clone();
        let served_sync = next_sync.clone();
        let state = vec![member_event(BOB, "join", "$bob"), encryption_event()];
        let client = routed_client_with_state(ROOM, state, requests, move |line| {
            if line.contains("/keys/query") {
                let identity = lock(&served_identity);
                Some(Route::ok(keys_query_response(&identity, &served_requests)))
            } else if line.contains("/keys/upload") {
                Some(Route::ok(
                    json!({ "one_time_key_counts": { "signed_curve25519": 50 } }),
                ))
            } else if line.contains("/keys/device_signing/upload") {
                Some(Route::ok(json!({})))
            } else if line.contains("/keys/signatures/upload") {
                Some(Route::ok(json!({ "failures": {} })))
            } else if line.contains("/sync") {
                lock(&served_sync).take().map(Route::ok)
            } else {
                None
            }
        })
        .await;
        let client = Arc::new(client);
        replace_client_for_tests(Some(client.clone())).await;
        let room = room_of(&client, ROOM);
        Self {
            client,
            room,
            bob_identity,
            next_sync,
        }
    }

    /// Bob replaces his identity, as with "reset encryption identity", and
    /// the client fetches it.
    async fn bob_resets_identity(&self) {
        *lock(&self.bob_identity) = CrossSigningIdentity::new();
        self.fetch_bob_identity().await;
    }

    async fn fetch_bob_identity(&self) -> matrix_sdk::encryption::identities::UserIdentity {
        match self.client.encryption().request_user_identity(bob()).await {
            Ok(Some(identity)) => identity,
            other => panic!("Bob's identity did not load: {other:?}"),
        }
    }

    async fn verify_bob(&self) {
        if let Err(error) = self.client.encryption().bootstrap_cross_signing(None).await {
            panic!("bootstrapping cross-signing failed: {error:?}");
        }
        self.verify_bob_again().await;
    }

    /// Verifies Bob's current identity with the user's existing
    /// cross-signing keys.
    async fn verify_bob_again(&self) {
        if let Err(error) = self.fetch_bob_identity().await.verify().await {
            panic!("verifying Bob failed: {error:?}");
        }
        // The signature only counts once the homeserver serves it back.
        self.fetch_bob_identity().await;
        assert_eq!(
            self.bob_status().await,
            UserVerificationStatusData::Verified
        );
    }

    async fn bob_status(&self) -> UserVerificationStatusData {
        stored_identity_status(&self.room, bob()).await
    }

    /// Syncs the joined rooms in `rooms` (room id to its sync entry).
    async fn sync_rooms(&self, rooms: Value) {
        static BATCHES: AtomicU64 = AtomicU64::new(1);
        let batch = BATCHES.fetch_add(1, Ordering::Relaxed);
        *lock(&self.next_sync) = Some(json!({
            "next_batch": format!("identity-warnings-{batch}"),
            "rooms": { "join": rooms },
        }));
        if let Err(error) = self.client.sync_once(SyncSettings::new()).await {
            panic!("syncing failed: {error:?}");
        }
    }

    /// Bob's membership in `room_id` becomes `membership`.
    async fn bob_membership(&self, room_id: &str, membership: &str) {
        static EVENTS: AtomicU64 = AtomicU64::new(1);
        let event_id = format!("$bob-{}", EVENTS.fetch_add(1, Ordering::Relaxed));
        self.sync_rooms(json!({ room_id: {
            "timeline": { "events": [member_event(BOB, membership, &event_id)] },
        } }))
        .await;
    }

    /// Joins an encrypted room that Bob is in as well.
    async fn join_other_room_with_bob(&self) -> Room {
        self.sync_rooms(json!({ OTHER_ROOM: {
            "state": { "events": [
                {
                    "type": "m.room.create",
                    "state_key": "",
                    "sender": OWN_USER_ID,
                    "event_id": "$other-create",
                    "origin_server_ts": 1,
                    "content": { "creator": OWN_USER_ID, "room_version": "10" },
                },
                member_event(OWN_USER_ID, "join", "$other-me"),
                member_event(BOB, "join", "$other-bob"),
                encryption_event(),
            ] },
        } }))
        .await;
        room_of(&self.client, OTHER_ROOM)
    }
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn member_event(user_id: &str, membership: &str, event_id: &str) -> Value {
    json!({
        "type": "m.room.member",
        "state_key": user_id,
        "sender": user_id,
        "event_id": event_id,
        "origin_server_ts": 3,
        "content": { "membership": membership, "displayname": "Bob" },
    })
}

fn encryption_event() -> Value {
    json!({
        "type": "m.room.encryption",
        "state_key": "",
        "sender": OWN_USER_ID,
        "event_id": "$encryption",
        "origin_server_ts": 4,
        "content": { "algorithm": "m.megolm.v1.aes-sha2" },
    })
}

fn room_of(client: &Client, room_id: &str) -> Room {
    let room_id = match RoomId::parse(room_id) {
        Ok(room_id) => room_id,
        Err(error) => panic!("invalid room id: {error:?}"),
    };
    match client.get_room(&room_id) {
        Some(room) => room,
        None => panic!("the synced room {room_id} is missing"),
    }
}

fn bob() -> &'static UserId {
    match <&UserId>::try_from(BOB) {
        Ok(user_id) => user_id,
        Err(error) => panic!("invalid user id: {error:?}"),
    }
}

fn bob_warning(kind: IdentityWarningKindData) -> Vec<IdentityWarningData> {
    vec![IdentityWarningData {
        user_id: BOB.to_owned(),
        display_name: "Bob".to_owned(),
        kind,
    }]
}

fn follow(room: &Room) {
    follow_while_shown(room.room_id().as_str(), Some(room), || true);
}

fn unfollow(room_id: &str) {
    follow_while_shown(room_id, None, || false);
}

fn warnings_of(room_id: &str) -> Vec<IdentityWarningData> {
    match room_identity_warnings(room_id) {
        Ok(warnings) => warnings.warnings,
        Err(error) => panic!("reading the warnings failed: {error:?}"),
    }
}

/// Waits until the follower of `room_id` has published `expected`.
async fn wait_for_warnings_in(room_id: &str, expected: Vec<IdentityWarningData>) {
    let mut handled = handled_batches_for_tests(room_id);
    while warnings_of(room_id) != expected {
        if handled.changed().await.is_err() {
            panic!("the follower stopped with {:?}", warnings_of(room_id));
        }
    }
}

async fn wait_for_warnings(expected: Vec<IdentityWarningData>) {
    wait_for_warnings_in(ROOM, expected).await;
}

async fn member_status(room: &Room, user_id: &str) -> UserVerificationStatusData {
    let members = match room_members(room).await {
        Ok(members) => members.members,
        Err(error) => panic!("loading the members failed: {error:?}"),
    };
    match members.into_iter().find(|member| member.user_id == user_id) {
        Some(member) => member.verification,
        None => panic!("{user_id} is not listed"),
    }
}

async fn acknowledge_bob() {
    if let Err(error) = acknowledge_identity_change(BOB).await {
        panic!("accepting Bob's identity failed: {error:?}");
    }
}

#[tokio::test]
async fn an_opened_room_lists_a_change_that_happened_before_and_pinning_clears_it() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let setup = Setup::new().await;
    setup.fetch_bob_identity().await;
    assert_eq!(
        setup.bob_status().await,
        UserVerificationStatusData::Unverified
    );
    setup.bob_resets_identity().await;
    assert_eq!(
        setup.bob_status().await,
        UserVerificationStatusData::PinViolation
    );

    assert_eq!(
        member_status(&setup.room, BOB).await,
        UserVerificationStatusData::PinViolation
    );
    assert_eq!(
        member_status(&setup.room, OWN_USER_ID).await,
        UserVerificationStatusData::Unknown
    );

    follow(&setup.room);
    wait_for_warnings(bob_warning(IdentityWarningKindData::PinViolation)).await;

    acknowledge_bob().await;
    wait_for_warnings(Vec::new()).await;
    assert_eq!(
        setup.bob_status().await,
        UserVerificationStatusData::Unverified
    );
    unfollow(ROOM);
    replace_client_for_tests(None).await;
}

#[tokio::test]
async fn a_verified_contact_resetting_warns_until_the_verification_is_withdrawn() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let setup = Setup::new().await;
    setup.verify_bob().await;
    follow(&setup.room);

    setup.bob_resets_identity().await;
    wait_for_warnings(bob_warning(IdentityWarningKindData::VerificationViolation)).await;
    assert_eq!(
        setup.bob_status().await,
        UserVerificationStatusData::VerificationViolation
    );

    acknowledge_bob().await;
    wait_for_warnings(Vec::new()).await;
    assert_eq!(
        setup.bob_status().await,
        UserVerificationStatusData::Unverified
    );
    unfollow(ROOM);
    replace_client_for_tests(None).await;
}

#[tokio::test]
async fn verifying_the_changed_identity_again_clears_the_warning() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let setup = Setup::new().await;
    setup.verify_bob().await;
    follow(&setup.room);
    setup.bob_resets_identity().await;
    wait_for_warnings(bob_warning(IdentityWarningKindData::VerificationViolation)).await;

    setup.verify_bob_again().await;
    wait_for_warnings(Vec::new()).await;
    unfollow(ROOM);
    replace_client_for_tests(None).await;
}

#[tokio::test]
async fn a_new_follower_drops_the_list_a_previous_one_left() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let setup = Setup::new().await;
    setup.fetch_bob_identity().await;
    setup.bob_resets_identity().await;
    follow(&setup.room);
    wait_for_warnings(bob_warning(IdentityWarningKindData::PinViolation)).await;
    unfollow(ROOM);

    acknowledge_bob().await;
    follow(&setup.room);
    assert!(warnings_of(ROOM).is_empty());
    unfollow(ROOM);
    replace_client_for_tests(None).await;
}

/// The SDK still counts a member who left as one, so a change of their
/// identity, noticed through another room they share with the user, would
/// otherwise warn about them again in the room they left.
#[tokio::test]
async fn a_member_who_left_is_not_warned_about_until_they_rejoin() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let setup = Setup::new().await;
    setup.fetch_bob_identity().await;
    let other_room = setup.join_other_room_with_bob().await;
    follow(&setup.room);
    follow(&other_room);
    setup.bob_membership(ROOM, "leave").await;

    let mut handled = handled_batches_for_tests(ROOM);
    handled.borrow_and_update();
    setup.bob_resets_identity().await;
    wait_for_warnings_in(
        OTHER_ROOM,
        bob_warning(IdentityWarningKindData::PinViolation),
    )
    .await;
    if handled.changed().await.is_err() {
        panic!("the follower stopped");
    }
    assert!(warnings_of(ROOM).is_empty());

    setup.bob_membership(ROOM, "join").await;
    wait_for_warnings(bob_warning(IdentityWarningKindData::PinViolation)).await;
    unfollow(ROOM);
    unfollow(OTHER_ROOM);
    replace_client_for_tests(None).await;
}

#[tokio::test]
async fn only_chat_views_follow_a_room_and_the_last_one_closing_stops_it() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let _setup = Setup::new().await;
    let target = TimelineTarget::room(ROOM);

    assert!(ensure_room_timeline(ROOM).await.is_ok());
    assert!(!is_followed_for_tests(ROOM));

    for _ in 0..2 {
        if let Err(error) = open_room_timeline(target).await {
            panic!("opening the timeline failed: {error:?}");
        }
    }
    assert!(is_followed_for_tests(ROOM));
    close_timeline(target).await;
    assert!(is_followed_for_tests(ROOM));
    close_timeline(target).await;
    assert!(!is_followed_for_tests(ROOM));
    // The main timeline itself stays cached for the room list.
    assert!(ensure_room_timeline(ROOM).await.is_ok());
    assert!(!is_followed_for_tests(ROOM));
    replace_client_for_tests(None).await;
}

#[tokio::test]
async fn a_query_queued_by_an_ended_session_reads_nothing_of_the_next_one() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let setup = Setup::new().await;
    setup.fetch_bob_identity().await;
    setup.bob_resets_identity().await;
    follow(&setup.room);
    wait_for_warnings(bob_warning(IdentityWarningKindData::PinViolation)).await;

    let ended = current_session();
    replace_session_for_tests();
    match run_in_session(ended, async { room_identity_warnings(ROOM) }).await {
        Err(error) => assert_eq!(error.code, ErrorCode::SessionEnded),
        Ok(warnings) => panic!("an ended session read {warnings:?}"),
    }
    let next = current_session();
    match run_in_session(next, async { room_identity_warnings(ROOM) }).await {
        Ok(warnings) => assert!(warnings.warnings.is_empty()),
        Err(error) => panic!("reading the warnings failed: {error:?}"),
    }
    unfollow(ROOM);
    replace_client_for_tests(None).await;
}

/// Verifying an unverified member warns about nobody before or after, so
/// pages showing their status need to hear about it separately.
#[tokio::test]
async fn verifying_a_member_reports_their_identity_as_changed() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let setup = Setup::new().await;
    setup.fetch_bob_identity().await;
    let tasks = SessionTasks::new();
    spawn_identity_changes_listener(setup.client.clone(), &tasks);
    let reported = || {
        posted_events_for_tests("user_identities_changed")
            .iter()
            .filter(|changes| {
                changes["userIds"]
                    .as_array()
                    .is_some_and(|user_ids| user_ids.iter().any(|user_id| user_id == BOB))
            })
            .count()
    };
    let before = reported();

    setup.verify_bob().await;
    while reported() == before {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    tasks.end().await;
    replace_client_for_tests(None).await;
}
