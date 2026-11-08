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

use super::call_livekit_token;
use super::calls_live_tests::{KeyedCall, keyed_call, must};
use meteor_dto::CallIntentData;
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

    let mut every = tokio::time::interval(STATS_EVERY);
    let mut id = 0;
    loop {
        every.tick().await;
        id += 1;
        if decoded_by_peer(&peer.stats(id).await) {
            break;
        }
    }
    loop {
        every.tick().await;
        if decoded_by_element_call(&element_call.stats().await) {
            break;
        }
    }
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
