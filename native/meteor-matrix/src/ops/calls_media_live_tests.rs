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
    ElementCall, KeyedCall, Meteor, element_call_user, homeserver_of, keyed_call, meteor, must,
};
use super::{
    call_livekit_token, call_media_connected, call_media_keys, call_session, join_call, leave_call,
    open_call_slot,
};
use meteor_dto::CallIntentData;
use ruma::RoomId;
use serde_json::{Value, json};
use std::{
    env,
    fs::{File, OpenOptions},
    io::{BufRead, BufReader, Write},
    process::{Child, ChildStdin, Command, Stdio},
    time::Duration,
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
    /// go.
    _camera: File,
    stdin: Option<ChildStdin>,
    events: mpsc::UnboundedReceiver<Value>,
}

impl FlutterPeer {
    fn start() -> Self {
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
        let camera = camera_lock();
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
            if wanted(&event) {
                return event;
            }
        }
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

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn element_call_in_matrix_2_0_mode_and_meteor_decrypt_each_others_media() {
    media_decrypts("matrix_2_0").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn element_call_in_compatibility_mode_and_meteor_decrypt_each_others_media() {
    media_decrypts("compatibility").await;
}

#[tokio::test(flavor = "multi_thread")]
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
        let mut every = tokio::time::interval(STATS_EVERY);
        loop {
            every.tick().await;
            let now = element_call.stats().await;
            let frames = number(&now["videoFramesDecoded"]) - number(&before["videoFramesDecoded"]);
            let energy = number(&now["audioEnergy"]) - number(&before["audioEnergy"]);
            if frames >= FRAMES && energy > 0.0 {
                break;
            }
        }
    }

    until_decrypted_by_element_call(&mut element_call, &token.identity).await;

    leave_through_the_controller(&meteor, &room_id, &mut peer, &mut element_call).await;
    peer.send(json!({ "op": "leave" }));
    peer.next(|event| event["event"] == "left").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_and_element_call_in_matrix_2_0_mode_see_each_others_media() {
    controller_follows_the_session("matrix_2_0").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_and_element_call_in_compatibility_mode_see_each_others_media() {
    controller_follows_the_session("compatibility").await;
}

#[tokio::test(flavor = "multi_thread")]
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

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_starts_a_call_in_an_encrypted_direct_chat_for_element_call_in_matrix_2_0_mode()
 {
    controller_starts_a_call_in_an_encrypted_direct_chat("matrix_2_0").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_starts_a_call_in_an_encrypted_direct_chat_for_element_call_in_compatibility_mode()
 {
    controller_starts_a_call_in_an_encrypted_direct_chat("compatibility").await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the call environment of tool/rtc and the Flutter peer"]
async fn the_call_media_controller_starts_a_call_in_an_encrypted_direct_chat_for_element_call_without_matrix_rtc()
 {
    controller_starts_a_call_in_an_encrypted_direct_chat("legacy").await;
}
