# Call testing

`tool/rtc/` is a throwaway MatrixRTC environment for working on calls. It listens on 127.0.0.1 only (unless one of the opt-ins below lets guests of this host in) and never talks to a public server.

```sh
just rtc up             # start it, or report that it is already up
just rtc env            # the URLs and PULSE_SERVER, as shell exports
just rtc check          # Element Call and the probe call each other in every setup
just rtc flutter-check  # Meteor's call media against Element Call
just rtc live-tests [filter]  # the Rust live tests of calls
just rtc down           # remove the containers and everything under RTC_WORK
```

Requirements: podman, `openssl`, `ss`, `curl`, `pactl`, Node, Cargo, and Playwright's Chromium (`npx playwright-core install chromium` in `tool/rtc` if `~/.cache/ms-playwright` lacks the build `playwright-core` expects; `CHROMIUM` names another one). `flutter-check` and `live-tests` also need `sway`, `dbus-daemon` and `flock`. `up` and `down` can run any number of times; all state is under `RTC_WORK` (default `/tmp/meteor-rtc-<base port>`), so `down` leaves nothing behind.

## Services

| Service | Port (base 28700) | Role |
|---|---|---|
| Synapse "rtc", `localhost:28700` | 28700 | MatrixRTC features, transports at `/rtc/transports`, `get_token` proxied to lk-jwt-service |
| Synapse "legacy", `localhost:28702` | 28701 client, 28702 federation over TLS | No MatrixRTC features; `.well-known` names lk-jwt-service |
| LiveKit | 28703, RTC on 28705 UDP | The SFU |
| lk-jwt-service | 28706 | Tokens for LiveKit. AGPL-3.0, so only pulled as an image, never vendored |
| Element Call | 28707, 28708, 28709 | The three setups below |
| coturn, with `RTC_TURN_TCP` | 28710, relays on 28711–28718 UDP | TURN over TCP for a machine behind an ssh tunnel |
| `flutter-check` | 28719 | Where a peer on another machine connects to the check |
| PulseAudio | `$RTC_WORK/pulse/native` | A null sink `speaker` and a 440 Hz tone as the default source `microphone`: `PULSE_SERVER=unix:$RTC_WORK/pulse/native` |

`RTC_PORT_BASE` moves all ports; everything else in `tool/rtc/env.sh` can be overridden too. The ports stay below the kernel's ephemeral range and clear of 8008 and 8100–8199. `up` stops if a port is taken.

## Setups

Meteor has to work with each way Element Call can be in a call:

| Setup | Homeserver | Membership | Token |
|---|---|---|---|
| `matrix_2_0` | rtc | sticky `org.matrix.msc4143.rtc.member` events | `get_token` from the homeserver |
| `compatibility` (Element Call's default) | rtc | `org.matrix.msc3401.call.member` state events | `get_token` from the homeserver |
| `legacy` | legacy | `org.matrix.msc3401.call.member` state events | `/sfu/get` with an OpenID token |

`just rtc check [setup...]` and `just rtc flutter-check [setup...]` take setups to limit the run to.

## Rust live tests

They are ignored unless asked for, and need the environment's exports:

```sh
just rtc up && eval "$(just rtc env)"
cargo nextest run -p meteor-matrix --run-ignored only -E 'test(/rtc::livekit_live_tests/)'
cargo nextest run -p meteor-matrix --run-ignored only -E 'test(/ops::calls_live_tests::/)'
```

`just rtc live-tests [filter]` runs all of them, including `ops::calls_media_live_tests`, which build the Flutter peer (as `flutter-check` does) and the probe and need a display; the script starts a headless sway and a session bus of their own (`RTC_PEER_BUS`). The app is single-instance, so these run one at a time.

The host's camera can only be captured by one peer at a time, so local peers hold the lock file `RTC_CAMERA_LOCK` (`/tmp/meteor-rtc-camera.lock`) while they live, and the next one waits.

## Calls with other machines

Every service listens on 127.0.0.1 only: Linux takes a packet for any of its addresses in by any interface, so an address on a bridge to VMs would be reachable from the LAN too. Other machines get in through tunnels, for checking call media on Windows, Android and macOS.

- `RTC_TURN_TCP=1` is for a machine that reaches this host only through an ssh tunnel. It is off by default; `up` restarts the environment when it changes. It adds coturn on 127.0.0.1 at base + 10, TCP-only for clients and relaying only to 127.0.0.1. Forward base + 3 and base + 10 to the machine's own 127.0.0.1.

`just rtc flutter-check` runs the peer elsewhere when `RTC_PEER_LAUNCH` is set: a shell command that starts the peer there and lasts as long as it does. Build that peer with `--dart-define=RTC_PEER_CONTROL=127.0.0.1:<base + 19>`.

- Android: `adb reverse` base + 3 and base + 19.
- A VM, Windows included: `ssh -R` base + 3, base + 10 and base + 19 to its own 127.0.0.1, with `RTC_TURN_TCP=1`.
- `RTC_PEER_VIDEO=none` publishes only audio, for a machine without a camera.

## Phone audio

On Android the call belongs to Telecom (`packages/meteor_telecom`), on iOS to `AppleCallSystem`. Both tell `CallCenter` the routes through `CallSystem.actions`, and it is the only place that decides: a voice call starts at the earpiece, one with the camera at the speaker, a headset wins over both.

To check Android without hearing anything, in a call:

- `adb shell dumpsys telecom`: the call is `ACTIVE`, also one answered after it rang.
- `adb shell dumpsys audio`: the mode is `MODE_IN_COMMUNICATION`, and `adb shell input keyevent KEYCODE_VOLUME_UP` moves `streamVolume` of `STREAM_VOICE_CALL`, not of `STREAM_MUSIC`.
- `adb shell dumpsys power | grep PROXIMITY_SCREEN_OFF_WAKE_LOCK` lists `meteor:call` while the call plays at the earpiece.

Sharing the screen on Android is the call's service too (`MediaProjectionShares`). The system asks what to share each time, the whole screen or one app; only once the user agreed can the service take the `mediaProjection` type, and only with that type may the capture start, so a share goes through these in that order. While it lasts the call's notification says so and has a button to stop it, and the proximity sensor is left alone. flutter_webrtc captures and follows the rotation, but tells nobody when the system ends the capture, which it does when the user stops it there or closes the one app shared. So the plugin watches the capture's display (`CaptureWatch`), which it knows by the name flutter_webrtc gives it: Android switches it off for good then. It is off as well whenever the screen is, which nothing tells apart, so turning the screen off ends a share on every Android version. A call that ends drops the share with its service. flutter_webrtc also neither asks nor answers when the activity is not there to ask on, and does not answer when it goes away, so the plugin tells from the activity when a question is over (`ScreenConsent`). The notification's stop button names the share it was made for (`ShareRounds`), and stops no later one.

- `adb shell dumpsys activity services cc.lxy.meteor`: the call's service has `types=0x000000A4` while sharing (phone call, microphone, media projection), `0x00000084` otherwise.
- `adb shell dumpsys media_projection` names the app while it captures, and `null` after every way a share ends.

On iOS LiveKit would choose the session's category by whether the microphone is captured, and a call that only listens (microphone denied, or muted) would lose the earpiece. So `AppleCallSystem` has LiveKit apply one play-and-record configuration when the call begins, which also stops LiveKit from configuring the session by itself, and turns between the earpiece, the speaker and a headset on `AVAudioSession` directly (`CallAudioRoutes` in `ios/Runner/AppDelegate.swift`). Once the call ended and LiveKit's audio engine is silent, the session is deactivated and LiveKit configures it again. LiveKit applies no second configuration during a call: WebRTC counts each as an activation, and the one deactivation at the end would not balance them. A route that is gone when chosen is left to the next list of routes; one the session refuses shows as a banner in the call.

Emulators and the iOS simulator have no earpiece, so the route button and the proximity sensor need a device.

## Building blocks

- `tool/rtc/probe`: a MatrixRTC peer written with the Rust `livekit` crate. `just rtc probe --homeserver <url> --user <id> --device <id> --token <token> --room <id> --mode <matrix_2_0|compatibility> [--media off]`. It has its own `[workspace]` and builds into `build/rtc-probe`, outside the app's workspace.
- `tool/rtc/element-call.mjs`: drives Element Call in headless Chromium with a fake camera and microphone: `node tool/rtc/element-call.mjs <setup> <user id> <device id> <token> <room id>`.
- `tool/rtc/ring.mjs`: Element Call starting a call that rings the others, as Element Web has it do: `node tool/rtc/ring.mjs <setup> <ring|notification> <user id> <password> <room id> [device id]`. It signs in a device of its own for each call, or the device given, and signs it out once the call ended or stdin closed. Element Call opened on a device whose call membership just ended still reads that membership as its own: it then sends no notification or one that references the ended membership.
- `tool/rtc/matrix.mjs`: lists the setups, registers users and creates rooms.
- `tool/rtc/flutter_peer.dart`: a LiveKit participant made of the app's call media pieces, driven by JSON lines; its header lists the commands.

## Linux capture

On Linux the app bundles a libwebrtc built from source with the patches in `tool/libwebrtc/patches` ([libwebrtc.md](libwebrtc.md)) in place of the one flutter_webrtc downloads. It has the same interface, so the plugin is unchanged, and adds two kinds of capture that the app asks for through exported `meteor_*` functions (`CameraPortal`, `ScreenCastPortal`):

- Screens on Wayland. The app opens a ScreenCast portal share before it asks WebRTC for the screen. The share asks for monitors and windows, as far as the desktop's portal has them, and the portal's picker lets the user choose. The desktop device then lists only the shares the user picked, and WebRTC's own PipeWire capturer reads them, following a window as it changes its size. Each share has one portal session, which closes when the share or its capture stops. A user who says no at any step of the portal cancels the share, which the call shows nothing for; any other refusal, and a session the portal closes before the share was ready, fails it. A session closed later, as when a shared window is closed, ends the share. A share is sent as screen content, a frame only when the screen changed. A call opens one share for each time the user shares the screen (`RoomScreenShare`), publishes it once the user picked, and closes it when the share stops, the call ends or its connection is lost, at once also while it is still being captured or published; the next one asks again. On X11 the library lists screens and windows as before, and the app shows them in a picker of its own.
- Cameras in a Flatpak sandbox. The call asks the Camera portal when the camera is turned on, outside of its queue. Once the user allows and the portal's PipeWire remote showed its cameras, the video device lists them as they come and go and opens the one chosen by its node, so that two cameras of one name stay apart. The library tells `CameraPortal.changes` of each camera that came or went, which `WebRtcDeviceCatalog` merges into the changes flutter_webrtc tells of, as those are of audio devices only. The remote serves every later request until it is lost; turning the camera on then opens another, which asks the user no more. Turning the camera off or hanging up while the portal asks leaves its dialog to the user, as xdg-desktop-portal stores any answer but "allow" as a denial for good; the answer is then dropped, and a request made before it gets it. For the same reason quitting while the portal asks only hides the window (`CameraQuestionExit`): the app ends once the user answered, and stays when its window is brought back before that. A process that is killed or terminated by a signal while the portal asks is still stored as denied, which the app has no part in. A request fails, and the next one starts anew, when the portal or the session bus goes away before it is answered. Outside a sandbox V4L2 is used as before.

A build without the patched library (see the warning of `flutter build linux`) has neither: both classes find no `meteor_*` functions. Cameras are then left to what flutter_webrtc does by itself. Screens are not shared on Wayland at all, as flutter_webrtc's own list of screens opens a portal session that lasts as long as the app; the call has no button for it (`ScreenSharePlatform`). On X11 sharing works as with the patched library.

## macOS capture

On macOS the screen is shared through the system's picker (`SCContentSharingPicker`), which `packages/meteor_screen_share` presents: what the user picks there is theirs to share, so the app is never asked for the screen recording permission. flutter_webrtc has no way to take such a pick. Its `getDisplayMedia` lists screens and windows itself, which needs that permission, and tells nothing when the system ends a capture. So the plugin captures the pick with an `SCStream` of its own and feeds the frames into a video track it registers with flutter_webrtc's plugin through that plugin's public Objective-C interface. Dart wraps the track as a local stream (`SystemScreenPicker`), and the call publishes it like any other share (`RoomScreenShare`).

A picker the user closes cancels the share, which the call shows nothing for. The system has no way to put its picker away, so one that is open when the call ends stays until the user closes it, and a pick made there captures nothing.

A capture is starting, running, stopping or stopped (`CaptureLifecycle`). It keeps its stream until the system confirms that it stopped: a stop asked for while it starts is done when it has started, stops asked for together wait for one answer, and a stop the system fails is tried again with every later stop rather than taken for done. The system ending the capture, as when the app of the shared window quits, its display goes away or the user stops sharing from the menu bar, ends the share, and so does a stream the system reports inactive. How it ended is told by the error's domain and code (`ShareEnd`): the user stopping it and its source going away are a plain end, a refusal to record the screen shows the banner that leads to System Settings, and anything else the banner of a failed share.

A shared window the user closes while its app runs on, or minimizes, only suspends the capture: the system keeps the window for the stream, sends no frames, calls neither delegate method and still shows it as shared in the menu bar, so the share stays on until the user stops it. A window that changes its size is followed. System audio is not shared.

macOS does not tell a plugin that its engine goes away. What is captured ends when the plugin is released, when the app terminates, and when a Dart side starts (`MeteorScreenShare.attach` at startup), which covers a hot restart that left a capture nobody can stop.

The plugin's logic that needs no Flutter has checks in `packages/meteor_screen_share/macos/checks/main.swift`; its header says how to run them.

## Windows capture

On Windows the share is captured by flutter_webrtc's `getDisplayMedia` with the source the user picks in the app's own picker (`ScreenSharePicker.app`), which lists flutter_webrtc's desktop sources with their thumbnails, as on X11. A screen is captured with DXGI desktop duplication, falling back to GDI, and a window with GDI; the shared window is brought to the front when the share starts. Windows' own `GraphicsCapturePicker` is not used: what it picks names no window or monitor flutter_webrtc could capture, and flutter_webrtc offers no way to publish frames captured elsewhere.

flutter_webrtc tells Dart nothing when its capture stops. So `packages/meteor_screen_share` watches the picked source (`ScreenSourceWatch`) and the call ends the share when it goes away (`RoomScreenShare.sources`): a window once it is closed, its process exits, or it is minimized, hidden or cloaked (as on another virtual desktop), and a screen once its display device is no longer active. WebRTC captures a window it cannot see as a 1x1 frame, which flutter_webrtc's pipeline fails on and never sends anything again, so ending the share there is the only way the call does not go on showing a frozen frame. The watches of a Dart side a hot restart replaced are dropped when the new one starts.

The app bundles a libwebrtc.dll built from source with the patches in `tool/libwebrtc/patches` ([libwebrtc.md](libwebrtc.md#windows)), as on Linux. Of them `0006` and `0007` change what Windows runs: the capturer tells flutter_webrtc of a capture error without waiting for it, so a window that closes while its share is being stopped no longer ends the app, and a thumbnail request is answered with the picture its capture took. A capture that took none, as when DXGI and GDI both failed for a moment, answers with no picture, and the picker asks again a second later for as long as it is open and the source has none. The picker asks the plugin's `getDesktopSourceThumbnail` itself (`WebRtcScreenShareSources.takeThumbnail`): flutter_webrtc's `getThumbnail` fails on every picture it gets.

`systemAudio` is on: sharing a screen also captures what other apps play, sharing a window what the window's app plays, and never the call's own sound (process loopback, Windows 10 2004 or later). If the system refuses the loopback, the share has no sound.

Stopping a share also stops the transceivers its tracks were sent on (`LiveKitCallMediaRoom`). livekit_client only takes a track off its sender when unpublishing and adds a new transceiver for the next one, so each share would otherwise keep its encoder queues and, in an encrypted call, its frame cryptor's transformer for the rest of the call, on every platform.

The MSIX package declares no capability for any of this.
