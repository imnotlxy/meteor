//! Meteor's call media against Element Call's in an encrypted room, with the
//! media keys Meteor exchanged over Olm: the Flutter peer of
//! `tool/rtc/flutter_peer.dart`, the app's call media pieces, joins the SFU
//! with Meteor's token and puts in the keys as the hub tells of them, and
//! each side has to decrypt the other's audio and video. Needs the peer
//! built and a display for it, which `just rtc live-tests` sees to:
//!
//! ```text
//! just rtc up && just rtc live-tests
//! ```

use super::calls_live_tests::{
    ElementCall, ElementCallUser, KeyedCall, Meteor, element_call_user, homeserver_of, keyed_call,
    meteor, must,
};
use super::{
    call_livekit_token, call_media_connected, call_media_keys, call_session, invite_user_to_room,
    join_call, leave_call, open_call_slot,
};
use meteor_dto::CallIntentData;
use ruma::RoomId;
use serde_json::{Value, json};
use std::{
    env,
    fs::{File, OpenOptions},
    io::{BufRead, BufReader, Write},
    process::{Child, ChildStdin, Command, Stdio},
    time::{Duration, Instant},
};
use tokio::sync::mpsc;

/// Both sides need a stream, not a burst at connection time, as in
/// `tool/rtc/flutter-check.mjs`.
const FRAMES: f64 = 30.0;
/// How often decoding is looked at: stats only tell when asked.
const STATS_EVERY: Duration = Duration::from_millis(250);

/// The Flutter peer, until dropped.
struct FlutterPeer {
    process: Child,
    /// Held until the peer is gone, as `Drop` waits for it before the fields
    /// go, by a peer that may capture from the camera.
    _camera: Option<File>,
    stdin: Option<ChildStdin>,
    events: mpsc::UnboundedReceiver<Value>,
    /// The controller's state as it last told of it.
    media: Option<Value>,
}

impl FlutterPeer {
    fn start() -> Self {
        Self::launch(Some(camera_lock()))
    }

    /// A peer that never captures from the camera, so leaves it to others.
    fn start_without_camera() -> Self {
        Self::launch(None)
    }

    fn launch(camera: Option<File>) -> Self {
        let binary = match env::var("RTC_FLUTTER_PEER") {
            Ok(binary) => binary,
            Err(_) => panic!("set RTC_FLUTTER_PEER, as `just rtc live-tests` does"),
        };
        // On the user's session bus the peer would hand itself over to any
        // other Meteor there, such as another worktree's peer, and quit.
        let bus = match env::var("RTC_PEER_BUS") {
            Ok(bus) => bus,
            Err(_) => panic!("set RTC_PEER_BUS, as `just rtc live-tests` does"),
        };
        let mut process = must(
            Command::new(binary)
                .env("DBUS_SESSION_BUS_ADDRESS", bus)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn(),
        );
        let stdin = process.stdin.take();
        let Some(stdout) = process.stdout.take() else {
            panic!("the peer has no stdout");
        };
        let (told, events) = mpsc::unbounded_channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                // Anything but JSON lines is the peer's own logging.
                let Ok(event) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                if told.send(event).is_err() {
                    break;
                }
            }
        });
        Self {
            process,
            _camera: camera,
            stdin,
            events,
            media: None,
        }
    }

    fn send(&mut self, command: Value) {
        let Some(stdin) = &mut self.stdin else {
            panic!("the peer is closing");
        };
        must(writeln!(stdin, "{command}"));
    }

    /// The next event `wanted` takes. An error the peer reports fails the
    /// test.
    async fn next(&mut self, wanted: impl Fn(&Value) -> bool) -> Value {
        loop {
            let Some(event) = self.events.recv().await else {
                panic!("the peer ended");
            };
            assert_ne!(event["event"], "error", "{event}");
            if event["event"] == "media" {
                self.media = Some(event.clone());
            }
            if wanted(&event) {
                return event;
            }
        }
    }

    /// The controller's state once `wanted` takes it, which it may already.
    async fn until_media(&mut self, wanted: impl Fn(&Value) -> bool) -> Value {
        if let Some(media) = self.media.as_ref().filter(|media| wanted(media)) {
            return media.clone();
        }
        self.next(|event| event["event"] == "media" && wanted(event))
            .await
    }

    async fn stats(&mut self, id: u64) -> Vec<Value> {
        self.send(json!({ "op": "stats", "id": id }));
        let stats = self
            .next(|event| event["event"] == "stats" && event["id"] == id)
            .await;
        stats["tracks"].as_array().cloned().unwrap_or_default()
    }
}

/// The host's one camera, which every environment's peer captures from and
/// only one can at a time, locked as `tool/rtc/env.sh` names it.
fn camera_lock() -> File {
    let path = match env::var("RTC_CAMERA_LOCK") {
        Ok(path) => path,
        Err(_) => panic!("set RTC_CAMERA_LOCK, as `just rtc live-tests` does"),
    };
    let lock = must(OpenOptions::new().create(true).append(true).open(path));
    must(lock.lock());
    lock
}

impl Drop for FlutterPeer {
    fn drop(&mut self) {
        drop(self.stdin.take());
        let _ = self.process.wait();
    }
}

fn number(value: &Value) -> f64 {
    value.as_f64().unwrap_or_default()
}

fn decoded_by_peer(tracks: &[Value]) -> bool {
    let video = tracks
        .iter()
        .any(|track| track["kind"] == "video" && number(&track["framesDecoded"]) >= FRAMES);
    let audio = tracks
        .iter()
        .any(|track| track["kind"] == "audio" && number(&track["totalAudioEnergy"]) > 0.0);
    video && audio
}

fn decoded_by_element_call(stats: &Value) -> bool {
    number(&stats["videoFramesDecoded"]) >= FRAMES && number(&stats["audioEnergy"]) > 0.0
}

/// Waits until the peer and Element Call decode each other's audio and
/// video.
async fn until_decoded_both_ways(peer: &mut FlutterPeer, element_call: &mut ElementCall) {
    until_decoded_by_peer(peer).await;
    let mut every = tokio::time::interval(STATS_EVERY);
    loop {
        every.tick().await;
        if decoded_by_element_call(&element_call.stats().await) {
            break;
        }
    }
}

/// Waits until Element Call decoded more audio and video than it had by
/// `before`.
async fn until_decoded_since(element_call: &mut ElementCall, before: &Value) {
    let mut every = tokio::time::interval(STATS_EVERY);
    loop {
        every.tick().await;
        let now = element_call.stats().await;
        let frames = number(&now["videoFramesDecoded"]) - number(&before["videoFramesDecoded"]);
        let energy = number(&now["audioEnergy"]) - number(&before["audioEnergy"]);
        if frames >= FRAMES && energy > 0.0 {
            return;
        }
    }
}

async fn until_decoded_by_peer(peer: &mut FlutterPeer) {
    let mut every = tokio::time::interval(STATS_EVERY);
    let mut id = 0;
    loop {
        every.tick().await;
        id += 1;
        if decoded_by_peer(&peer.stats(id).await) {
            break;
        }
    }
}

/// What Element Call could not decrypt of the media of `identity` so far.
async fn undecryptable(element_call: &mut ElementCall, identity: &str) -> Vec<Value> {
    let errors = element_call.e2ee_errors().await.into_iter();
    errors
        .filter(|error| error["participant"] == identity)
        .collect()
}

/// Waits for Element Call to decode the media of `identity`, failing on any
/// frame of it Element Call could not decrypt. Element Call has the key
/// before the media starts, so such a frame is one that left unencrypted.
async fn until_decrypted_by_element_call(element_call: &mut ElementCall, identity: &str) {
    let mut every = tokio::time::interval(STATS_EVERY);
    loop {
        every.tick().await;
        assert_eq!(
            undecryptable(element_call, identity).await,
            Vec::<Value>::new()
        );
        if decoded_by_element_call(&element_call.stats().await) {
            break;
        }
    }
}

async fn media_decrypts(setup: &str) {
    let KeyedCall {
        meteor,
        room_id,
        mut element_call,
        own_key,
        element_call_key,
        ..
    } = keyed_call(setup, "calls-live-media", CallIntentData::Video).await;
    let token = must(call_livekit_token(&meteor.account, room_id.as_str()).await);

    let mut peer = FlutterPeer::start();
    peer.send(json!({ "op": "start" }));
    let started = peer.next(|event| event["event"] == "started").await;
    assert!(started["problem"].is_null(), "{started}");
    peer.send(json!({
        "op": "connect",
        "url": token.url,
        "jwt": token.jwt,
        "key": own_key["key"],
        "keyIndex": own_key["index"],
        "audio": true,
        "video": true,
    }));
    let connected = peer.next(|event| event["event"] == "connected").await;
    assert_eq!(connected["identity"], token.identity.as_str());
    for key in [&own_key, &element_call_key] {
        peer.send(json!({
            "op": "mediaKey",
            "participantIdentity": key["participantIdentity"],
            "index": key["index"],
            "key": key["key"],
        }));
        peer.next(|event| event["event"] == "mediaKey").await;
    }

    until_decoded_both_ways(&mut peer, &mut element_call).await;
    peer.send(json!({ "op": "leave" }));
    peer.next(|event| event["event"] == "left").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn element_call_in_matrix_2_0_mode_and_meteor_decrypt_each_others_media() {
    media_decrypts("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn element_call_in_compatibility_mode_and_meteor_decrypt_each_others_media() {
    media_decrypts("compatibility").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn element_call_on_a_homeserver_without_matrix_rtc_and_meteor_decrypt_each_others_media() {
    media_decrypts("legacy").await;
}

/// The tile of `name` among those Element Call shows.
fn tile<'a>(tiles: &'a [Value], name: &str) -> Option<&'a Value> {
    tiles.iter().find(|tile| {
        tile["name"]
            .as_str()
            .is_some_and(|shown| shown.contains(name))
    })
}

/// The participant of the peer's controller whose membership is `user_id`'s.
fn participant<'a>(media: &'a Value, user_id: &str) -> Option<&'a Value> {
    media["participants"]
        .as_array()?
        .iter()
        .find(|participant| participant["userId"] == user_id)
}

/// Leaves as the app does: nothing more is captured, the hub takes the
/// membership back, and only then does the media leave the SFU, which sends
/// the leave the JWT service holds. Meteor's device, once gone from the
/// call, never comes back, as it would if the SFU heard of the leave first.
async fn leave_through_the_controller(
    meteor: &Meteor,
    room_id: &RoomId,
    peer: &mut FlutterPeer,
    element_call: &mut ElementCall,
) {
    let before = meteor.call_sessions(room_id).len();
    peer.send(json!({ "op": "leaveCall" }));
    peer.next(|event| event["event"] == "leaveCall").await;
    must(leave_call(&meteor.account, room_id.as_str()).await);
    peer.send(json!({ "op": "leftCall" }));
    peer.next(|event| event["event"] == "done" && event["op"] == "leaveCall")
        .await;
    element_call.until_shown(&meteor.name, false).await;
    let in_call: Vec<bool> = meteor.call_sessions(room_id)[before..]
        .iter()
        .map(|call| {
            let participants = call["participants"].as_array().into_iter().flatten();
            participants
                .into_iter()
                .any(|participant| participant["isOwnDevice"] == true)
        })
        .collect();
    let back = in_call.iter().skip_while(|own| **own).any(|own| *own);
    assert!(!back, "the membership came back while leaving: {in_call:?}");
}

/// The app's call media, `CallMediaController`, given what Meteor's call
/// session yields: it joins the SFU with Meteor's token, puts in the keys
/// Meteor got over Olm, finds Element Call's media under Element Call's
/// membership, both sides decode each other, and turning the microphone and
/// camera off and on shows on the other side, both ways.
async fn controller_follows_the_session(setup: &str) {
    let KeyedCall {
        meteor,
        room_id,
        mut element_call,
        element_call_user_id,
        element_call_key,
        ..
    } = keyed_call(setup, "calls-live-controller", CallIntentData::Video).await;
    let room = room_id.as_str();
    let session = must(call_session(&meteor.account, room).await);
    let token = must(call_livekit_token(&meteor.account, room).await);
    let keys = must(call_media_keys(&meteor.account, room).await);

    let mut peer = FlutterPeer::start();
    peer.send(json!({
        "op": "follow",
        "session": session,
        "token": token,
        "keys": keys,
        "microphone": true,
        "camera": true,
    }));
    let identity = element_call_key["participantIdentity"].clone();
    let media = peer
        .next(|event| {
            event["event"] == "media"
                && event["phase"] == "connected"
                && participant(event, &element_call_user_id).is_some_and(|participant| {
                    participant["identity"] == identity
                        && participant["unverifiedDevice"] == true
                        && participant["audioPublished"] == true
                        && participant["videoPublished"] == true
                })
        })
        .await;
    assert_eq!(media["encrypted"], true, "{media}");
    assert_eq!(media["microphoneOn"], true, "{media}");
    assert_eq!(media["cameraOn"], true, "{media}");
    assert!(
        media["videoInputs"]
            .as_array()
            .is_some_and(|inputs| !inputs.is_empty()),
        "{media}"
    );
    peer.next(|event| event["event"] == "mediaConnected").await;
    must(call_media_connected(&meteor.account, room).await);
    until_decrypted_by_element_call(&mut element_call, &token.identity).await;
    until_decoded_by_peer(&mut peer).await;

    let name = meteor.name.clone();
    let shows = |microphone: bool, camera: bool| {
        let name = name.clone();
        move |tiles: &[Value]| {
            tile(tiles, &name)
                .is_some_and(|tile| tile["muted"] == !microphone && tile["video"] == camera)
        }
    };
    element_call.until_media(shows(true, true)).await;
    for (op, microphone, camera) in [
        ("microphone", false, true),
        ("camera", false, false),
        ("microphone", true, false),
        ("camera", true, true),
    ] {
        let enabled = if op == "microphone" {
            microphone
        } else {
            camera
        };
        peer.send(json!({ "op": op, "enabled": enabled }));
        peer.next(|event| event["event"] == "done" && event["op"] == op)
            .await;
        element_call.until_media(shows(microphone, camera)).await;
    }

    for (device, muted) in [("microphone", "audioMuted"), ("camera", "videoMuted")] {
        for state in [true, false] {
            element_call.toggle(device);
            peer.next(|event| {
                event["event"] == "media"
                    && participant(event, &element_call_user_id)
                        .is_some_and(|participant| participant[muted] == state)
            })
            .await;
        }
    }

    // The vivid camera is the only one there is, so switching to it still
    // restarts the capture through LiveKit's own switch; the sine source
    // is there as itself and as the default.
    for (kind, list) in [
        ("audioInput", "audioInputs"),
        ("audioOutput", "audioOutputs"),
        ("videoInput", "videoInputs"),
    ] {
        let Some(device) = media[list].as_array().and_then(|list| list.last()).cloned() else {
            panic!("no {list} in {media}");
        };
        let before = element_call.stats().await;
        peer.send(json!({ "op": "useDevice", "deviceId": device }));
        peer.next(|event| event["event"] == "media" && event["chosen"][kind] == device)
            .await;
        peer.next(|event| event["event"] == "done" && event["op"] == "useDevice")
            .await;
        until_decoded_since(&mut element_call, &before).await;
    }

    until_decrypted_by_element_call(&mut element_call, &token.identity).await;

    leave_through_the_controller(&meteor, &room_id, &mut peer, &mut element_call).await;
    peer.send(json!({ "op": "leave" }));
    peer.next(|event| event["event"] == "left").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_and_element_call_in_matrix_2_0_mode_see_each_others_media() {
    controller_follows_the_session("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_and_element_call_in_compatibility_mode_see_each_others_media() {
    controller_follows_the_session("compatibility").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_and_element_call_without_matrix_rtc_see_each_others_media() {
    controller_follows_the_session("legacy").await;
}

/// A call started the way the app starts one: a direct chat as Meteor creates
/// it, encrypted, its slot opened as the call button opens it, and the
/// controller joining through the session. Element Call comes later, with a
/// device that didn't exist when Meteor's membership went out, and still has
/// to see Meteor, get its key and decrypt its media, as Meteor has to its.
async fn controller_starts_a_call_in_an_encrypted_direct_chat(setup: &str) {
    let homeserver = homeserver_of(setup);
    let meteor = meteor(&format!("calls-live-first-{setup}"), &homeserver).await;
    let other = element_call_user(&homeserver).await;
    let room_id = meteor.direct_chat_with(&other).await;
    let room = room_id.as_str();
    must(open_call_slot(&meteor.account, room).await);
    let session = must(call_session(&meteor.account, room).await);
    assert!(session.media_encrypted, "{session:?}");

    let mut peer = FlutterPeer::start();
    peer.send(json!({ "op": "follow", "session": session }));
    peer.next(|event| event["event"] == "done" && event["op"] == "follow")
        .await;
    peer.send(json!({ "op": "join", "intent": "video", "camera": true }));
    let asked = peer.next(|event| event["event"] == "joinCall").await;
    assert_eq!(asked["intent"], "video");
    must(join_call(&meteor.account, room, CallIntentData::Video).await);
    meteor
        .until_media_key(&room_id, |key| key["participantIdentity"].is_null())
        .await;
    let token = must(call_livekit_token(&meteor.account, room).await);
    let keys = must(call_media_keys(&meteor.account, room).await);
    peer.send(json!({ "op": "token", "token": token, "keys": keys }));
    let session = must(call_session(&meteor.account, room).await);
    peer.send(json!({ "op": "session", "session": session }));
    peer.next(|event| event["event"] == "mediaConnected").await;
    must(call_media_connected(&meteor.account, room).await);

    let mut element_call = ElementCall::joins(setup, &other, &room_id);
    element_call.until_shown(&meteor.name, true).await;
    meteor.until_in_call(&room_id, &other.user_id, true).await;
    let element_call_key = meteor
        .until_media_key(&room_id, |key| !key["participantIdentity"].is_null())
        .await;
    peer.send(json!({ "op": "callMediaKey", "key": element_call_key }));
    let session = must(call_session(&meteor.account, room).await);
    peer.send(json!({ "op": "session", "session": session }));
    let identity = element_call_key["participantIdentity"].clone();
    let media = peer
        .next(|event| {
            event["event"] == "media"
                && event["phase"] == "connected"
                && participant(event, &other.user_id).is_some_and(|participant| {
                    participant["identity"] == identity
                        && participant["audioPublished"] == true
                        && participant["videoPublished"] == true
                })
        })
        .await;
    assert_eq!(media["encrypted"], true, "{media}");
    // Element Call joining the SFU gets Meteor's media before Meteor's key,
    // which only follows Element Call's membership; once it decodes, nothing
    // of Meteor's may fail to decrypt any more.
    let mut every = tokio::time::interval(STATS_EVERY);
    while !decoded_by_element_call(&element_call.stats().await) {
        every.tick().await;
    }
    let before_the_key = undecryptable(&mut element_call, &token.identity).await;
    until_decoded_by_peer(&mut peer).await;
    assert_eq!(
        undecryptable(&mut element_call, &token.identity).await,
        before_the_key
    );

    leave_through_the_controller(&meteor, &room_id, &mut peer, &mut element_call).await;
    peer.send(json!({ "op": "leave" }));
    peer.next(|event| event["event"] == "left").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_starts_a_call_in_an_encrypted_direct_chat_for_element_call_in_matrix_2_0_mode()
 {
    controller_starts_a_call_in_an_encrypted_direct_chat("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_starts_a_call_in_an_encrypted_direct_chat_for_element_call_in_compatibility_mode()
 {
    controller_starts_a_call_in_an_encrypted_direct_chat("compatibility").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_starts_a_call_in_an_encrypted_direct_chat_for_element_call_without_matrix_rtc()
 {
    controller_starts_a_call_in_an_encrypted_direct_chat("legacy").await;
}

/// The probe of `tool/rtc/probe` in the call of a room, publishing a tone
/// and a moving picture without encrypting them and with no media key handed
/// to anyone, until dropped.
struct PlaintextProbe {
    process: Child,
    stdin: Option<ChildStdin>,
}

impl PlaintextProbe {
    fn joins(setup: &str, user: &ElementCallUser, room_id: &RoomId) -> Self {
        let binary = match env::var("RTC_PROBE") {
            Ok(binary) => binary,
            Err(_) => panic!("set RTC_PROBE, as `just rtc live-tests` does"),
        };
        let mut process = must(
            Command::new(binary)
                .args([
                    "--homeserver",
                    &user.homeserver,
                    "--user",
                    &user.user_id,
                    "--device",
                    &user.device_id,
                    "--token",
                    &user.access_token,
                    "--room",
                    room_id.as_str(),
                    "--mode",
                    setup,
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn(),
        );
        let stdin = process.stdin.take();
        Self { process, stdin }
    }
}

impl Drop for PlaintextProbe {
    fn drop(&mut self) {
        // The probe leaves once its stdin closes.
        drop(self.stdin.take());
        let _ = self.process.wait();
    }
}

/// What the peer received of `identity`'s tracks: packets of audio and of
/// video, video frames decoded, and audio energy played.
fn received_of(tracks: &[Value], identity: &str) -> (f64, f64, f64, f64) {
    let of = |kind: &str, field: &str| {
        tracks
            .iter()
            .filter(|track| track["from"] == identity && track["kind"] == kind)
            .map(|track| number(&track[field]))
            .sum::<f64>()
    };
    (
        of("audio", "packetsReceived"),
        of("video", "packetsReceived"),
        of("video", "framesDecoded"),
        of("audio", "totalAudioEnergy"),
    )
}

/// Enough packets of each kind for any of them to have been decoded and
/// played, had they been let through.
const PACKETS: f64 = 200.0;

/// When the member sending unencrypted media joins the call.
#[derive(Clone, Copy, PartialEq)]
enum ProbeJoins {
    /// Before the app's call media connects, so that its tracks come with
    /// the first negotiation.
    First,
    /// Once the app's call media decodes Element Call's, so that its tracks
    /// come with a renegotiation over the transport already up.
    Later,
}

/// A member who sends unencrypted media into an encrypted call, and has
/// handed nobody a key: the app's call media decodes and plays none of it
/// from the first packet on, says it cannot decrypt it, and goes on
/// decrypting Element Call's.
async fn plaintext_media_is_not_played(setup: &str, joins: ProbeJoins) {
    let KeyedCall {
        meteor,
        room_id,
        element_call: _element_call,
        ..
    } = keyed_call(setup, "calls-live-plaintext", CallIntentData::Audio).await;
    let room = room_id.as_str();
    let intruder = element_call_user(&homeserver_of(setup)).await;
    must(invite_user_to_room(&meteor.account, room, &intruder.user_id).await);
    intruder.joins(&room_id).await;
    let mut probe = None;
    if joins == ProbeJoins::First {
        probe = Some(PlaintextProbe::joins(setup, &intruder, &room_id));
        meteor
            .until_in_call(&room_id, &intruder.user_id, true)
            .await;
    }
    let session = must(call_session(&meteor.account, room).await);
    let token = must(call_livekit_token(&meteor.account, room).await);
    let keys = must(call_media_keys(&meteor.account, room).await);

    let mut peer = FlutterPeer::start_without_camera();
    peer.send(json!({
        "op": "follow",
        "session": session,
        "token": token,
        "keys": keys,
        "microphone": true,
        "camera": false,
    }));
    if joins == ProbeJoins::Later {
        until_decoded_by_peer(&mut peer).await;
        probe = Some(PlaintextProbe::joins(setup, &intruder, &room_id));
        meteor
            .until_in_call(&room_id, &intruder.user_id, true)
            .await;
        let session = must(call_session(&meteor.account, room).await);
        peer.send(json!({ "op": "session", "session": session }));
    }
    let _probe = probe;
    let published = |event: &Value| {
        event["event"] == "media"
            && participant(event, &intruder.user_id).is_some_and(|participant| {
                participant["audioPublished"] == true && participant["videoPublished"] == true
            })
    };
    let media = peer.next(published).await;
    assert_eq!(media["encrypted"], true, "{media}");
    let Some(identity) = participant(&media, &intruder.user_id)
        .and_then(|participant| participant["identity"].as_str())
        .map(str::to_owned)
    else {
        panic!("no identity for the probe in {media}");
    };

    // The counts are those of the tracks' whole lives, so a frame decoded
    // or a sound played before the app got to the track counts as well.
    let mut every = tokio::time::interval(STATS_EVERY);
    let mut id = 1_000;
    loop {
        every.tick().await;
        id += 1;
        let (audio, video, decoded, energy) = received_of(&peer.stats(id).await, &identity);
        assert_eq!(decoded, 0.0, "video of the probe was decoded");
        assert_eq!(energy, 0.0, "audio of the probe was played");
        if audio >= PACKETS && video >= PACKETS {
            break;
        }
    }
    peer.until_media(|media| {
        participant(media, &intruder.user_id)
            .is_some_and(|participant| participant["undecryptable"] == true)
    })
    .await;
    // Element Call's media is decrypted all along.
    until_decoded_by_peer(&mut peer).await;
    let (.., decoded, energy) = received_of(&peer.stats(id + 1).await, &identity);
    assert_eq!(decoded, 0.0, "video of the probe was decoded");
    assert_eq!(energy, 0.0, "audio of the probe was played");

    peer.send(json!({ "op": "leave" }));
    peer.next(|event| event["event"] == "left").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn unencrypted_media_of_a_member_without_a_key_is_not_played_in_matrix_2_0_mode() {
    plaintext_media_is_not_played("matrix_2_0", ProbeJoins::First).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn unencrypted_media_of_a_member_without_a_key_is_not_played_in_compatibility_mode() {
    plaintext_media_is_not_played("compatibility", ProbeJoins::First).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn unencrypted_media_of_a_member_joining_later_without_a_key_is_not_played_in_matrix_2_0_mode()
 {
    plaintext_media_is_not_played("matrix_2_0", ProbeJoins::Later).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn unencrypted_media_of_a_member_joining_later_without_a_key_is_not_played_in_compatibility_mode()
 {
    plaintext_media_is_not_played("compatibility", ProbeJoins::Later).await;
}

/// Element Call's key reaches the app's call media only after its media
/// does: the media cannot be decrypted until then, and plays as soon as the
/// key is in, with nothing waited for but the key.
async fn media_plays_once_a_late_key_arrives(setup: &str) {
    let KeyedCall {
        meteor,
        room_id,
        element_call: _element_call,
        element_call_user_id,
        element_call_key,
        ..
    } = keyed_call(setup, "calls-live-late-key", CallIntentData::Audio).await;
    let room = room_id.as_str();
    let session = must(call_session(&meteor.account, room).await);
    let token = must(call_livekit_token(&meteor.account, room).await);
    let identity = element_call_key["participantIdentity"].clone();
    let keys: Vec<_> = must(call_media_keys(&meteor.account, room).await)
        .into_iter()
        .filter(|key| must(serde_json::to_value(key))["participantIdentity"] != identity)
        .collect();

    let mut peer = FlutterPeer::start_without_camera();
    peer.send(json!({
        "op": "follow",
        "session": session,
        "token": token,
        "keys": keys,
        "microphone": true,
        "camera": false,
    }));
    let undecryptable = |state: bool| {
        let user_id = element_call_user_id.clone();
        move |event: &Value| {
            event["event"] == "media"
                && participant(event, &user_id)
                    .is_some_and(|participant| participant["undecryptable"] == state)
        }
    };
    peer.until_media(undecryptable(true)).await;
    let Some(identity) = identity.as_str() else {
        panic!("no identity in {element_call_key}");
    };
    let (_, _, _, energy) = received_of(&peer.stats(1).await, identity);
    assert_eq!(energy, 0.0, "audio played without its key");

    peer.send(json!({ "op": "callMediaKey", "key": element_call_key }));
    peer.until_media(undecryptable(false)).await;
    until_decoded_by_peer(&mut peer).await;

    peer.send(json!({ "op": "leave" }));
    peer.next(|event| event["event"] == "left").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn media_of_element_call_in_matrix_2_0_mode_plays_once_its_late_key_arrives() {
    media_plays_once_a_late_key_arrives("matrix_2_0").await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn media_of_element_call_in_compatibility_mode_plays_once_its_late_key_arrives() {
    media_plays_once_a_late_key_arrives("compatibility").await;
}

/// Well short of when livekit_client gives up rejoining with the token it
/// has: its waits between tries alone add up to 44 s.
const LIVEKIT_GIVES_UP: Duration = Duration::from_secs(30);

/// What happens to the SFU under a call.
#[derive(Clone, Copy, PartialEq)]
enum SfuOutage {
    /// It restarts at once, forgetting its rooms.
    Restart,
    /// It stops, and starts again only once the app said it cannot reach it.
    Stop,
}

fn podman(args: &[&str]) {
    let status = Command::new("podman")
        .args(args)
        .stdout(Stdio::null())
        .status();
    assert!(must(status).success(), "podman {args:?} failed");
}

/// An SFU that restarts under a call forgets its room, which only the JWT
/// service makes, when it hands out a token. The app's call media joins
/// again with a new token, asking for one for as long as the SFU is not
/// back without ever giving up, sends the microphone and camera as the user
/// left them, and someone joining then sees them.
async fn connected_again_after(outage: SfuOutage) {
    let setup = "matrix_2_0";
    let KeyedCall {
        meteor, room_id, ..
    } = keyed_call(setup, "calls-live-sfu-outage", CallIntentData::Video).await;
    let room = room_id.as_str();
    let session = must(call_session(&meteor.account, room).await);
    let token = must(call_livekit_token(&meteor.account, room).await);
    let keys = must(call_media_keys(&meteor.account, room).await);
    let mut peer = FlutterPeer::start();
    peer.send(json!({
        "op": "follow", "session": session, "token": token, "keys": keys,
        "microphone": true, "camera": true,
    }));
    peer.until_media(|media| media["phase"] == "connected")
        .await;
    peer.next(|event| event["event"] == "mediaConnected").await;

    let container = match env::var("RTC_SFU_CONTAINER") {
        Ok(container) => container,
        Err(_) => panic!("set RTC_SFU_CONTAINER, as `just rtc live-tests` does"),
    };
    let outage_began = Instant::now();
    match outage {
        SfuOutage::Restart => podman(&["restart", "--time", "0", &container]),
        SfuOutage::Stop => podman(&["stop", "--time", "0", &container]),
    }
    peer.until_media(|media| media["phase"] != "connected")
        .await;
    let mut identity = token.identity;
    let mut down = outage == SfuOutage::Stop;
    let media = loop {
        let event = peer
            .next(|event| event["event"] == "tokenWanted" || event["event"] == "media")
            .await;
        if event["event"] == "media" {
            // Neither given up nor started over: still in the call.
            assert_ne!(event["phase"], "failed", "{event}");
            assert_ne!(event["phase"], "connecting", "{event}");
            if event["phase"] == "connected" {
                break event;
            }
            if down && event["failure"] == "sfuUnreachable" {
                assert_eq!(event["phase"], "reconnecting", "{event}");
                podman(&["start", &container]);
                down = false;
            }
            continue;
        }
        match call_livekit_token(&meteor.account, room).await {
            Ok(token) => {
                identity.clone_from(&token.identity);
                let keys = must(call_media_keys(&meteor.account, room).await);
                peer.send(json!({ "op": "token", "token": token, "keys": keys }));
            }
            Err(error) => {
                peer.send(json!({ "op": "tokenFailed", "code": error.code.wire_name() }));
            }
        }
    };
    assert!(!down, "connected while the SFU was stopped");
    let outage_took = outage_began.elapsed();
    assert!(
        outage_took < LIVEKIT_GIVES_UP,
        "connected again only after {outage_took:?}, as if after LiveKit's own tries"
    );
    assert_eq!(media["microphoneOn"], true, "{media}");
    assert_eq!(media["cameraOn"], true, "{media}");

    // Element Call in the call before gets no further than the old token
    // either, so someone else joins to look.
    let witness = element_call_user(&homeserver_of(setup)).await;
    must(invite_user_to_room(&meteor.account, room, &witness.user_id).await);
    witness.joins(&room_id).await;
    let mut element_call = ElementCall::joins(setup, &witness, &room_id);
    let name = meteor.name.clone();
    element_call
        .until_media(|tiles| {
            tile(tiles, &name).is_some_and(|tile| tile["muted"] == false && tile["video"] == true)
        })
        .await;
    // The tiles show the same for media under a key that does not go with
    // the identity it came from, which Element Call drops undecrypted. The
    // frames that come before the key reaches someone joining late fail
    // too, but none after.
    let mut every = tokio::time::interval(STATS_EVERY);
    loop {
        every.tick().await;
        if decoded_by_element_call(&element_call.stats().await) {
            break;
        }
    }
    let failed_before = undecryptable(&mut element_call, &identity).await.len();
    let decoded = element_call.stats().await;
    until_decoded_since(&mut element_call, &decoded).await;
    let failed = undecryptable(&mut element_call, &identity).await;
    assert_eq!(failed.len(), failed_before, "{failed:?}");
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_connects_again_to_a_restarted_sfu() {
    connected_again_after(SfuOutage::Restart).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_connects_again_once_a_stopped_sfu_is_back() {
    connected_again_after(SfuOutage::Stop).await;
}
