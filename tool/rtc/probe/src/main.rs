//! A MatrixRTC peer for testing calls: joins the call of a room the way Element
//! Call does in the given mode, publishes a tone and a moving picture, and
//! reports on stdout, as JSON lines, when audio and video arrive from the other
//! members. It leaves when stdin closes or on SIGTERM or SIGINT.
//!
//! With `--media off` it only does the Matrix side: it sends the membership,
//! prints the SFU's URL and a token for it, and leaves the media to whoever
//! uses that token, such as the Flutter peer.

use std::io::Read;
use std::process::ExitCode;
use std::time::Duration;

use futures_util::StreamExt;
use livekit::options::TrackPublishOptions;
use livekit::prelude::*;
use livekit::webrtc::audio_source::native::NativeAudioSource;
use livekit::webrtc::audio_stream::native::NativeAudioStream;
use livekit::webrtc::prelude::{
    AudioFrame, AudioSourceOptions, I420Buffer, RtcAudioSource, RtcVideoSource, VideoFrame,
    VideoResolution, VideoRotation,
};
use livekit::webrtc::video_source::native::NativeVideoSource;
use livekit::webrtc::video_stream::native::NativeVideoStream;
use serde_json::{Value, json};
use tokio::signal::unix::{SignalKind, signal};
use tokio::sync::{mpsc, oneshot};

const SLOT: &str = "m.call#ROOM";
const STICKY_MS: u64 = 3_600_000;
const SAMPLE_RATE: u32 = 48_000;
const WIDTH: u32 = 640;
const HEIGHT: u32 = 360;
// Enough to tell media that flows from a burst at connection time.
const AUDIO_FRAMES_WITH_SOUND: u32 = 50;
const VIDEO_FRAMES: u32 = 15;

const USAGE: &str = "usage: meteor-rtc-probe --homeserver <url> --user <user id> --device <device id> \
--token <access token> --room <room id> --mode <matrix_2_0|compatibility> [--media <on|off>]";

type Error = Box<dyn std::error::Error + Send + Sync>;

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    /// Sticky `org.matrix.msc4143.rtc.member` events.
    Matrix20,
    /// `org.matrix.msc3401.call.member` state events.
    Compatibility,
}

struct Args {
    homeserver: String,
    user: String,
    device: String,
    token: String,
    room: String,
    mode: Mode,
    media: bool,
}

fn args() -> Result<Args, String> {
    let mut values = std::collections::HashMap::new();
    let mut it = std::env::args().skip(1);
    while let Some(flag) = it.next() {
        let value = it.next().ok_or(USAGE)?;
        values.insert(flag, value);
    }
    let media = match values.remove("--media").as_deref() {
        None | Some("on") => true,
        Some("off") => false,
        Some(other) => return Err(format!("unknown --media {other}\n{USAGE}")),
    };
    let mut take = |flag: &str| {
        values
            .remove(flag)
            .ok_or_else(|| format!("missing {flag}\n{USAGE}"))
    };
    let mode = match take("--mode")?.as_str() {
        "matrix_2_0" => Mode::Matrix20,
        "compatibility" => Mode::Compatibility,
        other => return Err(format!("unknown mode {other}\n{USAGE}")),
    };
    Ok(Args {
        homeserver: take("--homeserver")?.trim_end_matches('/').to_owned(),
        user: take("--user")?,
        device: take("--device")?,
        token: take("--token")?,
        room: take("--room")?,
        mode,
        media,
    })
}

fn report(value: Value) {
    println!("{value}");
}

struct Matrix {
    http: reqwest::Client,
    homeserver: String,
    token: String,
}

impl Matrix {
    async fn send(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<&Value>,
    ) -> Result<(reqwest::StatusCode, Value), Error> {
        let mut request = self
            .http
            .request(method, format!("{}{path}", self.homeserver))
            .bearer_auth(&self.token);
        if let Some(body) = body {
            request = request.json(body);
        }
        let response = request.send().await?;
        let status = response.status();
        Ok((status, response.json().await.unwrap_or(Value::Null)))
    }

    async fn ok(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<&Value>,
    ) -> Result<Value, Error> {
        let (status, value) = self.send(method.clone(), path, body).await?;
        if !status.is_success() {
            return Err(format!("{method} {path}: {status} {value}").into());
        }
        Ok(value)
    }
}

fn encode(segment: &str) -> String {
    segment
        .bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                (b as char).to_string()
            }
            _ => format!("%{b:02X}"),
        })
        .collect()
}

/// Where the SFU is and how to get into it, found the way Element Call finds it.
enum Transport {
    /// The homeserver lists the SFU and hands out tokens itself (MSC4143, MSC4195).
    GetToken { livekit_url: String },
    /// Only `.well-known` names a JWT service, which takes an OpenID token at `/sfu/get`.
    SfuGet { service_url: String },
}

impl Transport {
    async fn discover(matrix: &Matrix) -> Result<Self, Error> {
        let (status, transports) = matrix
            .send(
                reqwest::Method::GET,
                "/_matrix/client/unstable/org.matrix.msc4143/rtc/transports",
                None,
            )
            .await?;
        if status.is_success() {
            let url = transports["rtc_transports"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|t| t["type"] == "livekit")
                .and_then(|t| t["url"].as_str());
            if let Some(url) = url {
                return Ok(Transport::GetToken {
                    livekit_url: url.to_owned(),
                });
            }
        }
        let well_known = matrix
            .ok(reqwest::Method::GET, "/.well-known/matrix/client", None)
            .await?;
        let service_url = well_known["org.matrix.msc4143.rtc_foci"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|f| f["type"] == "livekit")
            .and_then(|f| f["livekit_service_url"].as_str())
            .ok_or("the homeserver offers no LiveKit transport")?;
        Ok(Transport::SfuGet {
            service_url: service_url.to_owned(),
        })
    }

    fn describe(&self, room: &str) -> Value {
        match self {
            Transport::GetToken { livekit_url } => json!({"type": "livekit", "url": livekit_url}),
            Transport::SfuGet { service_url } => {
                json!({"type": "livekit", "livekit_service_url": service_url, "livekit_alias": room})
            }
        }
    }

    /// The SFU's URL and a token for it.
    async fn token(
        &self,
        matrix: &Matrix,
        args: &Args,
        member_id: &str,
    ) -> Result<(String, String), Error> {
        match self {
            Transport::GetToken { livekit_url } => {
                let body = json!({"url": livekit_url, "room_id": args.room, "slot_id": SLOT, "member_id": member_id});
                let reply = matrix
                    .ok(
                        reqwest::Method::POST,
                        "/_matrix/client/unstable/io.element.msc4195/rtc/livekit/get_token",
                        Some(&body),
                    )
                    .await?;
                let jwt = reply["jwt"].as_str().ok_or("get_token returned no jwt")?;
                Ok((livekit_url.clone(), jwt.to_owned()))
            }
            Transport::SfuGet { service_url } => {
                let openid = matrix
                    .ok(
                        reqwest::Method::POST,
                        &format!(
                            "/_matrix/client/v3/user/{}/openid/request_token",
                            encode(&args.user)
                        ),
                        Some(&json!({})),
                    )
                    .await?;
                let body =
                    json!({"room": args.room, "openid_token": openid, "device_id": args.device});
                let response = matrix
                    .http
                    .post(format!("{service_url}/sfu/get"))
                    .json(&body)
                    .send()
                    .await?;
                let status = response.status();
                let reply: Value = response.json().await.unwrap_or(Value::Null);
                if !status.is_success() {
                    return Err(format!("/sfu/get: {status} {reply}").into());
                }
                let url = reply["url"].as_str().ok_or("/sfu/get returned no url")?;
                let jwt = reply["jwt"].as_str().ok_or("/sfu/get returned no jwt")?;
                Ok((url.to_owned(), jwt.to_owned()))
            }
        }
    }
}

/// The call membership, in the shape Element Call v0.28 sends for each mode.
struct Membership<'a> {
    args: &'a Args,
    id: String,
    transport: Value,
}

impl Membership<'_> {
    async fn join(&self, matrix: &Matrix) -> Result<(), Error> {
        let args = self.args;
        match args.mode {
            Mode::Matrix20 => {
                self.send_sticky(matrix, json!({
                    "application": {"type": "m.call"},
                    "member": {"device_id": args.device, "id": self.id, "membership": "join", "user_id": args.user},
                    "msc4354_sticky_key": self.id,
                    "slot_id": SLOT,
                    "transports": {"can_subscribe": ["livekit"], "published": [self.transport]},
                }))
                .await
            }
            Mode::Compatibility => {
                self.put_state(matrix, json!({
                    "application": "m.call",
                    "call_id": "",
                    "device_id": args.device,
                    "expires": 14_400_000,
                    "foci_preferred": [self.transport],
                    "focus_active": {"type": "livekit", "focus_selection": "multi_sfu"},
                    "membershipID": self.id,
                    "scope": "m.room",
                }))
                .await
            }
        }
    }

    async fn leave(&self, matrix: &Matrix) -> Result<(), Error> {
        match self.args.mode {
            Mode::Matrix20 => {
                self.send_sticky(
                    matrix,
                    json!({
                        "member": {"id": self.id, "membership": "leave"},
                        "msc4354_sticky_key": self.id,
                        "slot_id": SLOT,
                    }),
                )
                .await
            }
            Mode::Compatibility => self.put_state(matrix, json!({})).await,
        }
    }

    async fn send_sticky(&self, matrix: &Matrix, content: Value) -> Result<(), Error> {
        let path = format!(
            "/_matrix/client/v3/rooms/{}/send/org.matrix.msc4143.rtc.member/{}?org.matrix.msc4354.sticky_duration_ms={STICKY_MS}",
            encode(&self.args.room),
            uuid::Uuid::new_v4().simple(),
        );
        matrix
            .ok(reqwest::Method::PUT, &path, Some(&content))
            .await
            .map(drop)
    }

    async fn put_state(&self, matrix: &Matrix, content: Value) -> Result<(), Error> {
        let state_key = format!("_{}_{}_m.call", self.args.user, self.args.device);
        let path = format!(
            "/_matrix/client/v3/rooms/{}/state/org.matrix.msc3401.call.member/{}",
            encode(&self.args.room),
            encode(&state_key),
        );
        matrix
            .ok(reqwest::Method::PUT, &path, Some(&content))
            .await
            .map(drop)
    }
}

async fn publish(room: &Room) -> Result<(), Error> {
    let audio = NativeAudioSource::new(AudioSourceOptions::default(), SAMPLE_RATE, 1, 100);
    let track = LocalAudioTrack::create_audio_track(
        "probe-microphone",
        RtcAudioSource::Native(audio.clone()),
    );
    room.local_participant()
        .publish_track(
            LocalTrack::Audio(track),
            TrackPublishOptions {
                source: TrackSource::Microphone,
                ..Default::default()
            },
        )
        .await?;
    tokio::spawn(async move {
        let samples_per_frame = SAMPLE_RATE / 100;
        let mut phase = 0f32;
        let step = 2.0 * std::f32::consts::PI * 660.0 / SAMPLE_RATE as f32;
        loop {
            let data: Vec<i16> = (0..samples_per_frame)
                .map(|_| {
                    phase = (phase + step) % (2.0 * std::f32::consts::PI);
                    (phase.sin() * 8000.0) as i16
                })
                .collect();
            let frame = AudioFrame {
                data: data.into(),
                sample_rate: SAMPLE_RATE,
                num_channels: 1,
                samples_per_channel: samples_per_frame,
            };
            // The source's queue makes this wait for real time.
            if audio.capture_frame(&frame).await.is_err() {
                break;
            }
        }
    });

    let video = NativeVideoSource::new(
        VideoResolution {
            width: WIDTH,
            height: HEIGHT,
        },
        false,
    );
    let track =
        LocalVideoTrack::create_video_track("probe-camera", RtcVideoSource::Native(video.clone()));
    room.local_participant()
        .publish_track(
            LocalTrack::Video(track),
            TrackPublishOptions {
                source: TrackSource::Camera,
                ..Default::default()
            },
        )
        .await?;
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_millis(1000 / 15));
        let started = std::time::Instant::now();
        let mut n = 0u32;
        loop {
            tick.tick().await;
            n = n.wrapping_add(1);
            let mut buffer = I420Buffer::new(WIDTH, HEIGHT);
            let (stride_y, _, _) = buffer.strides();
            let (y, u, v) = buffer.data_mut();
            for row in 0..HEIGHT {
                for col in 0..WIDTH {
                    y[(row * stride_y + col) as usize] = ((col + n * 4) % 256) as u8;
                }
            }
            u.fill(90);
            v.fill(200);
            let mut frame = VideoFrame::new(VideoRotation::VideoRotation0, buffer);
            frame.timestamp_us = started.elapsed().as_micros() as i64;
            video.capture_frame(&frame);
        }
    });
    Ok(())
}

/// Counts what arrives on a remote track and says once when it is real media.
fn watch(track: RemoteTrack, from: String, done: mpsc::UnboundedSender<Value>) {
    match track {
        RemoteTrack::Audio(track) => {
            tokio::spawn(async move {
                let mut stream = NativeAudioStream::new(track.rtc_track(), SAMPLE_RATE as i32, 1);
                let mut with_sound = 0;
                while let Some(frame) = stream.next().await {
                    if frame.data.iter().any(|&s| s != 0) {
                        with_sound += 1;
                        if with_sound == AUDIO_FRAMES_WITH_SOUND {
                            let _ = done
                                .send(json!({"event": "receiving", "kind": "audio", "from": from}));
                        }
                    }
                }
            });
        }
        RemoteTrack::Video(track) => {
            tokio::spawn(async move {
                let mut stream = NativeVideoStream::new(track.rtc_track());
                let mut frames = 0;
                while let Some(frame) = stream.next().await {
                    if frame.buffer.width() > 0 {
                        frames += 1;
                        if frames == VIDEO_FRAMES {
                            let _ = done.send(json!({
                                "event": "receiving", "kind": "video", "from": from,
                                "width": frame.buffer.width(), "height": frame.buffer.height(),
                            }));
                        }
                    }
                }
            });
        }
    }
}

async fn stopped() {
    let mut term = match signal(SignalKind::terminate()) {
        Ok(term) => term,
        Err(_) => return std::future::pending().await,
    };
    tokio::select! {
        _ = term.recv() => {}
        _ = tokio::signal::ctrl_c() => {}
        _ = stdin_closed() => {}
    }
}

/// Resolves when stdin closes. The read blocks on a thread of its own, as
/// Tokio's runtime waits for its blocking reads to return before it shuts down
/// and so would keep a probe that was told to stop alive while stdin is open.
fn stdin_closed() -> oneshot::Receiver<()> {
    let (closed, receiver) = oneshot::channel();
    std::thread::spawn(move || {
        let mut stdin = std::io::stdin().lock();
        let mut buf = [0u8; 256];
        while matches!(stdin.read(&mut buf), Ok(n) if n > 0) {}
        let _ = closed.send(());
    });
    receiver
}

async fn run(args: Args) -> Result<(), Error> {
    let matrix = Matrix {
        http: reqwest::Client::new(),
        homeserver: args.homeserver.clone(),
        token: args.token.clone(),
    };
    let transport = Transport::discover(&matrix).await?;
    let member_id = match args.mode {
        Mode::Matrix20 => uuid::Uuid::new_v4().to_string(),
        Mode::Compatibility => format!("{}:{}", args.user, args.device),
    };
    let (url, jwt) = transport.token(&matrix, &args, &member_id).await?;
    let membership = Membership {
        args: &args,
        id: member_id,
        transport: transport.describe(&args.room),
    };
    membership.join(&matrix).await?;

    if !args.media {
        report(json!({
            "event": "token",
            "url": url,
            "jwt": jwt,
            "member_id": membership.id,
            "transport": membership.transport,
        }));
        stopped().await;
        membership.leave(&matrix).await?;
        report(json!({"event": "left"}));
        return Ok(());
    }

    let (room, mut events) = Room::connect(&url, &jwt, RoomOptions::default()).await?;
    report(json!({
        "event": "connected",
        "transport": membership.transport,
        "identity": room.local_participant().identity().to_string(),
        "remote": room.remote_participants().len(),
    }));
    publish(&room).await?;
    report(json!({"event": "publishing"}));

    let (done, mut received) = mpsc::unbounded_channel();
    let stop = stopped();
    tokio::pin!(stop);
    loop {
        tokio::select! {
            _ = &mut stop => break,
            Some(line) = received.recv() => report(line),
            event = events.recv() => match event {
                Some(RoomEvent::TrackSubscribed { track, participant, .. }) => {
                    let from = participant.identity().to_string();
                    report(json!({"event": "subscribed", "kind": format!("{:?}", track.kind()).to_lowercase(), "from": from}));
                    watch(track, from, done.clone());
                }
                Some(RoomEvent::Disconnected { reason }) => return Err(format!("disconnected: {reason:?}").into()),
                Some(_) => {}
                None => return Err("the room's events ended".into()),
            },
        }
    }
    membership.leave(&matrix).await?;
    room.close().await?;
    report(json!({"event": "left"}));
    Ok(())
}

#[tokio::main]
async fn main() -> ExitCode {
    let args = match args() {
        Ok(args) => args,
        Err(usage) => {
            eprintln!("{usage}");
            return ExitCode::from(64);
        }
    };
    match run(args).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("meteor-rtc-probe: {error}");
            ExitCode::FAILURE
        }
    }
}
