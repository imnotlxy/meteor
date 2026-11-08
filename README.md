# Meteor

## Building the Rust library

The app's Rust code (the crates in `native`, linked into `native/hub`) and the GStreamer plugin's (`packages/meteor_gstreamer/rust`) are built by Dart build hooks (`hook/build.dart` of each package, using `packages/meteor_cargo`) whenever Flutter builds the app: `flutter run` and `flutter build` invoke cargo themselves, and the libraries are bundled as native assets. Only [rustup](https://rustup.rs) (or another Rust toolchain on `PATH`) is needed, plus the standard library of every target the app is built for:

| Platform | Targets |
| --- | --- |
| Android | `aarch64-linux-android`, `armv7-linux-androideabi`, `x86_64-linux-android` (only the ABIs passed to `--target-platform`) |
| iOS | `aarch64-apple-ios`, and for the simulator `aarch64-apple-ios-sim` and `x86_64-apple-ios` |
| macOS | `aarch64-apple-darwin`, `x86_64-apple-darwin` |
| Linux | the host's target, installed with the toolchain |

```sh
rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android
```

Targets are not installed automatically; a build missing one fails with the `rustup target add` command to run.

Flutter runs build hooks with only a few environment variables, such as `PATH` and `HOME`, so variables like `CARGO_HOME`, `PKG_CONFIG_PATH`, `PKG_CONFIG_LIBDIR` or `SCCACHE_*` exported in the shell do not reach cargo. Set them in the `[env]` table of a [Cargo configuration file](https://doc.rust-lang.org/cargo/reference/config.html) instead, e.g. `~/.cargo/config.toml` or a `.cargo/config.toml` in a directory above the checkout:

```toml
[build]
rustc-wrapper = "sccache"

[env]
# GStreamer development files outside the default pkg-config search path.
PKG_CONFIG_PATH = "/opt/gstreamer/lib/pkgconfig"
SCCACHE_DIR = "/var/cache/sccache"
```

The build hooks depend on every configuration file cargo reads, including ones that do not exist yet, so editing `[env]`, rustflags or the linker rebuilds the library on the next Flutter build. `[env]` only reaches the processes cargo starts, so cargo's own settings such as `CARGO_HOME` cannot be set this way; cargo then uses `$HOME/.cargo`.

## Running the tests

Run the Rust tests with [nextest](https://nexte.st), from the repository root:

```sh
cargo nextest run --workspace
```

Never use plain `cargo test` for them. `hub` keeps process-wide state (see #377), and tests are only isolated from each other when each runs in its own process, as under nextest. On a shared process they can fail or hang. Nextest skips doctests, so those are the one exception: `cargo test --workspace --doc`.

The tests of the command protocol that need a homeserver are ignored by default and have their own command, see "Testing" in `native/headless/PROTOCOL.md`.

Results by test name are in `target/nextest/default/junit.xml`. Failures are never retried, so a flaky test shows up by name. To chase down a test that turned out flaky, `just stress` repeats the ones matching a [filter](https://nexte.st/docs/filtersets/) under full CPU load (it needs cargo-nextest 0.9.103 or newer for `--stress-count`):

```sh
just stress 'test(reconnect)' 50
```

A workspace build turns on the features any crate asks for in every crate, so a crate can build there and still fail on its own. Before merging a change to a manifest or to what a crate uses of a dependency, `just crates-check` checks each crate alone, with its tests, without its default features and with all of them.

## Building for iOS / macOS

The Apple Developer Team ID is not committed. Before opening the Xcode project, create a `Local.xcconfig` for each platform from the example file and fill in your own Team ID:

```sh
cp ios/Flutter/Local.xcconfig.example ios/Flutter/Local.xcconfig
cp macos/Runner/Configs/Local.xcconfig.example macos/Runner/Configs/Local.xcconfig
```

`Local.xcconfig` is git-ignored.

## Single instance

Two Meteor processes for the same user would share one data directory and crypto store, so a second launch hands over to the running instance and exits:

- **Linux**: the app owns the D-Bus name `cc.lxy.meteor` on the session bus. A second launch forwards its command line to the running instance over D-Bus, which raises its window, and exits with status 0. The check is per D-Bus session and independent of `XDG_DATA_HOME`. If the session bus forbids owning the name (e.g. a restrictive sandbox policy), Meteor starts without the guard instead of failing.
- **macOS**: Finder, the Dock and `open` already reuse a running instance. `open -n` and running `Meteor.app/Contents/MacOS/meteor` directly activate the running instance and exit before Flutter starts. Debug and release builds share the bundle identifier and data container, so they exclude each other too.
- **Windows**: the first process holds an exclusive lock on `instance.lock` in the app's directory under `%APPDATA%`, next to the data directory. The system releases it when the process exits or crashes, and it excludes every process of the user, including ones in other logon sessions (e.g. a second Remote Desktop session). A later launch in the same logon session (Explorer, Start, the command line) forwards its arguments to the running instance's window with `WM_COPYDATA` and exits with status 0 before Flutter starts; the running instance restores its window if minimized and brings it to the front. A launch in another logon session cannot reach that window, so it shows a message box and exits. If the lock file cannot be opened, Meteor reports it and does not start. Debug and release builds share the data directory, so they exclude each other too.

During development this means the app started by `flutter run` exits right away while another Meteor is running in the same session; quit that one first. To run a separate instance on Linux, e.g. a second account side by side, give it its own data directory and session bus:

```sh
XDG_DATA_HOME=/tmp/meteor-second dbus-run-session -- flutter run -d linux
```

The same works for a built bundle: `XDG_DATA_HOME=/tmp/meteor-second dbus-run-session -- build/linux/arm64/debug/bundle/meteor` (the architecture directory is `x64` on x86-64). On macOS a second instance would need a different bundle identifier, since it also determines the sandbox container. On Windows the guard covers all sessions of a user, matching the data directory under `%APPDATA%`, so a second instance needs another Windows account.

## Opening Matrix links from the system

Meteor opens `matrix:` links (`matrix:r/room:example.org`, `matrix:u/user:example.org`, ...) handed to it by the system, and matrix.to links where the platform routes them to Meteor. Each runner keeps the latest link until Dart listens on the `cc.lxy.meteor/system_links` channel and then passes later ones on; Dart hands them to the same router as links tapped in messages, which holds a link until the session is restored or the user signs in, keeping only the latest.

- **Linux**: the desktop file declares `x-scheme-handler/matrix` and passes the link as `%u`. A launch while Meteor is running forwards it over D-Bus (see "Single instance"). matrix.to is not registered: `https` links belong to the browser.
- **Android**: `MainActivity` handles `matrix:` links, at launch and through `onNewIntent`. matrix.to is declared as an unverified link, since matrix.to can't list Meteor in its `assetlinks.json`; it opens in the browser unless the user adds it under Meteor's "Open by default" settings.
- **iOS and macOS**: `Info.plist` registers the `matrix` URL scheme. Universal links for matrix.to would need the domain's cooperation.
- **Windows**: the plain executable registers nothing; the MSIX package declares `matrix:` in its manifest, and the activation hands the link to Meteor on the command line. A launch while Meteor is running forwards it (see "Single instance").

## Push notifications and Firebase

Meteor delivers pushes while it is not running through Firebase Cloud Messaging (FCM) on Android, iOS and macOS. Firebase is proprietary, has no ARM64 Windows libraries and is useless on Windows and Linux, so the committed tree does not depend on it: the FCM transport lives in `packages/meteor_fcm`, outside the app's dependencies, and the app only knows the `PushProvider` interface (`packages/meteor_push`). Without FCM the push setting offers only "Disabled", and notifications appear while the app is running.

Which builds need FCM:

| Build | FCM |
| --- | --- |
| Android for the Play Store, iOS, macOS release | enable first |
| Windows, Linux, Flatpak, a future F-Droid build | build as is |

Enable it with [just](https://github.com/casey/just) (or `tool/fcm.sh enable`), then build as usual:

```sh
just fcm                      # adds meteor_fcm to pubspec.yaml and wires it into lib/services/push/fcm_registration.dart
flutter build appbundle
just fcm-build ipa --release  # the same in one step
just fcm-off                  # back to the build without Firebase (tool/fcm.sh disable)
```

Both directions are idempotent, and if `flutter pub` fails, the script puts `pubspec.yaml`, `pubspec.lock` and the registration file back as they were. Enabling edits tracked files on purpose, so `git status` then shows `pubspec.yaml`, `pubspec.lock`, `lib/services/push/fcm_registration.dart` and the generated plugin registrants (`macos/Flutter/GeneratedPluginRegistrant.swift`, `windows/flutter/`) as modified. Don't commit them; `just fcm-off` restores them. Don't build Windows with FCM enabled: `firebase_core` registers a Windows plugin that fails to link on ARM64.

Builds with FCM are pinned like the default build. `packages/meteor_fcm/app.pubspec.lock` is the app's complete lockfile with FCM, and enabling resolves against it, so the Firebase plugins stay at the recorded versions. The Firebase Swift packages are the only remote ones in the Apple builds, so their pins live in `packages/meteor_fcm/apple/Package.resolved`; enabling copies it into the four Xcode workspaces (`ios/` and `macos/`, where it is git-ignored) and disabling removes it. If a plugin without FCM ever brings a remote Swift package, this no longer holds and the default build needs committed pins of its own.

When the app's dependencies change, `just fcm` warns that the recorded lockfile is stale. To refresh it, or after upgrading `firebase_core` or `firebase_messaging` (`flutter pub upgrade` with FCM enabled), let Xcode resolve once with FCM enabled, then run `just fcm-lock` and commit both files.

On Android the google-services Gradle plugin is applied only when `firebase_core` is among the resolved Flutter plugins, so it follows `just fcm` without a separate switch, and an APK built without FCM contains no Firebase or Google Play services classes. The Apple projects keep `GoogleService-Info.plist`, the push entitlements and the notification service extension in both modes; they only take effect once the Firebase plugins are linked.

CI and release builds for the Play Store, the App Store and macOS must run `tool/fcm.sh enable` before `flutter build`. The FCM package is analyzed and tested on its own: `cd packages/meteor_fcm && flutter analyze && flutter test`.

## End-to-end tests

The scenarios in `integration_test/` run the real app, with the real Rust hub, against a throwaway homeserver on Linux:

```sh
just e2e            # every scenario
just e2e search     # the scenarios whose file name contains "search"
```

Besides the Flutter Linux toolchain, this needs `bwrap`, `flock`, `sway`, `dbus-run-session`, `dbus-monitor` and `curl` (on Debian and Ubuntu the packages `bubblewrap`, `util-linux`, `sway`, `dbus` and `curl`), and no root or containers, but unprivileged user namespaces must be allowed. The first run downloads the pinned continuwuity into `~/.cache/meteor-e2e/`, verified against the SHA-256 in `tool/e2e/homeservers/continuwuity.sh`.

`tool/e2e/run.sh` first does what needs the network: the download, `flutter pub get` and a build. The scenarios then run in bubblewrap sandboxes (headless sway, their own D-Bus), each with its own PID and network namespaces and a private `/tmp`, and only loopback. When a sandbox ends or the runner dies, even by SIGKILL, the kernel kills everything in it and frees its `/tmp`, so nothing keeps running and no display is needed.

Several sandboxes run at once, `E2E_JOBS` of them (`E2E_JOBS=4 just e2e`). The default is two for every five cores, capped at one for every 4 GiB of free memory and at the number of scenarios: on 20 cores, 43 scenarios took 18 minutes one at a time, 6 with 4 sandboxes, 3 to 4 with 8, and hardly less with 12, which kept all the cores busy. A sandbox used about 2 GiB at its peak. `flutter test -d linux` builds the app anew for every scenario, so each sandbox sees the checkout through an overlay of its own (`--tmp-overlay`, bubblewrap 0.11 or later): same paths, so the build caches stay valid, while its writes stay private and vanish with it. With one sandbox, or an older bubblewrap, scenarios run one at a time directly in the checkout, showing their output on the terminal; with several, the terminal only shows what started and how it ended, and the output is in `app.log`.

Sandboxes take the next scenario as they become free, longest first by the times of earlier runs in `build/e2e/durations.tsv`, or by file name without a record. A sandbox that loses its display ends and leaves the rest to the others; the run then names the scenario it was on as unfinished, and fails like it does for a failed scenario.

A checkout runs one `just e2e` at a time, since runs share `.dart_tool` and the build directory: a second one fails at once instead of waiting. Runs in different checkouts do not affect each other. Flutter's own SDK lock still applies, so a run waits while another checkout holds it; if that takes long, find out what holds it.

Each run collects into a new `build/e2e/<time>.<random>/` (or `E2E_OUT`), with the build output in `build.log`, each sandbox's logs in `session-<n>/` and, per scenario: `app.log`, `homeserver.log`, `requests.jsonl`, the screenshots, and on failure `failure.png` and `failure-widgets.txt`.

A scenario is one `integration_test/<name>_test.dart` with one `scenario(...)`, because a process holds one running hub. Each file gets its own server:

```dart
void main() {
  scenario('two users exchange messages', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Launch window', invite: [me]);
    await me.join(room);

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Launch window'));
    await friend.sendText(room, 'Copy that');
    await app.waitFor(find.textContaining('Copy that', findRichText: true));
    await app.shot('conversation');

    expect(
      scenario.homeserver.requests.fromApp(pathEnding: '/search'),
      isEmpty,
    );
  });
}
```

- `Actor` (`support/actor.dart`) is anyone but the app: it seeds rooms and history over the client-server API and plays the other side. Add a method when a scenario needs a new action.
- `HeadlessDevice` (`support/headless_device.dart`) is another device of an actor's account with real encryption keys, for verification and key sharing. It runs `meteor-headless`, or the build `METEOR_E2E_HEADLESS` names; add a process command in `native/headless` when a scenario needs a new action.
- `MeteorApp` (`support/meteor_app.dart`) drives the app by text, tooltip, Key or semantics label. `waitFor` and `waitUntil` pump frames until the condition holds. Never add sleeps, and do not use `pumpAndSettle`, which never returns while a progress indicator spins. The limit in `MeteorApp.scenarioLimit` only guards against hangs.
- `homeserver.requests` is the log of the proxy in front of the server. To assert that a request did not happen, first wait for something in the app that proves the moment for it has passed.

The scenarios run on continuwuity only: the sandbox has no network and no container runtime, and Synapse comes as a container. What has to hold on Synapse too is covered by the Rust tests that are ignored unless a homeserver is given. They run the app's own stack, from sign-in through sync to the timeline Dart reads, against any server with the accounts `tpl1` to `tpl3` (password: the name and `-pass`), as `mt-hs` makes them:

```sh
METEOR_TEST_HOMESERVER=http://127.0.0.1:PORT \
    cargo nextest run -p meteor-matrix --run-ignored only \
    -E 'test(/^(rooms|timelines|send)::live_tests::/)'
```

For Synapse, start the Complement image the way `tool/stack-diff/harness/homeservers.py` does and register the three accounts. Among these tests, `timelines::live_tests` scrolls back through an encrypted room and reads every message, `rooms::live_tests` checks what the server answers when an opened room asks for more state than the room list did, and `send::live_tests` covers sending. The Complement image turns rate limits off, so `send::live_tests::live_a_backlog_of_reactions_in_one_room_arrives_once_each` only meets `429` answers on a Synapse with its default `rc_message`, where it takes about a minute and a half. `ops::account_live_tests` share an account's data, so they run apart with `-j1` on a new server; the call tests need `just rtc env`, see below.

## Call testing

`tool/rtc/` is a throwaway MatrixRTC environment for working on calls: everything listens on 127.0.0.1 only, unless the opt-ins below let in guests of this host, and nothing in it talks to a public server.

```sh
just rtc up       # start it, or report that it is already up
just rtc env      # the URLs and PULSE_SERVER, as shell exports
just rtc check    # Element Call and the probe call each other in every setup
just rtc flutter-check  # Meteor's call media against Element Call, encrypted, and without a sound server
just rtc live-tests [filter]  # the Rust live tests of calls, see below
just rtc down     # remove the containers and everything under RTC_WORK
```

It needs podman, `openssl`, `ss`, `curl`, `pactl`, Node, Cargo, and Playwright's Chromium: `npx playwright-core install chromium` in `tool/rtc` if `~/.cache/ms-playwright` lacks the build `playwright-core` 1.56.1 expects (`CHROMIUM` names another one). The first `up` pulls the images and builds a small PulseAudio image on Alpine. Both `up` and `down` can run any number of times. `down` leaves no containers, processes or files behind, since `RTC_WORK` (by default `/tmp/meteor-rtc-<base port>`) holds all their state.

| Service | Port (base 28700) | Role |
|---|---|---|
| Synapse "rtc", `localhost:28700` | 28700 | MatrixRTC experimental features, transports at `/rtc/transports`, `get_token` proxied to lk-jwt-service as an application service |
| Synapse "legacy", `localhost:28702` | 28701 client, 28702 federation over TLS | No MatrixRTC features; `.well-known` names lk-jwt-service, whose `/sfu/get` checks OpenID tokens through the federation listener |
| LiveKit | 28703, RTC on 28705 UDP | The SFU. Without ICE over TCP, whose listener LiveKit cannot keep to 127.0.0.1 |
| lk-jwt-service | 28706 | Tokens for LiveKit. AGPL-3.0, so it is only pulled as an image, never vendored |
| Element Call | 28707, 28708, 28709 | The three setups below |
| coturn, with `RTC_TURN_TCP` | 28710, relays on 28711–28718 UDP | TURN over TCP for a machine behind an ssh tunnel |
| `flutter-check` | 28719 | Where a peer on another machine connects to the check |
| PulseAudio | `$RTC_WORK/pulse/native` | A null sink `speaker` and a 440 Hz tone as the default source `microphone`, for processes on the host: `PULSE_SERVER=unix:$RTC_WORK/pulse/native` |

`RTC_PORT_BASE` moves all ports, and the rest of `tool/rtc/env.sh` can be overridden as well. The ports stay below the kernel's ephemeral range and clear of 8008 and the 8100–8199 range of the template homeservers. `up` stops if one of them is taken, and a start that fails or is interrupted removes what it started.

Two opt-ins let other machines into calls, for checking the call media on Windows, Android and macOS. Both are off by default, and `up` starts the environment anew when they change:

- `RTC_GUEST_BRIDGES=virbr0,podman0` is for VMs and containers on this host. LiveKit's UDP media and its signalling port (base + 3) also listen on the IPv4 addresses of those interfaces, and LiveKit offers them as ICE candidates; with them it runs as ICE lite, because a node IP in its configuration would replace the address of every candidate, and without one it would ask public STUN servers for its own. Everything else stays on 127.0.0.1. `up` refuses an interface that is not a bridge or is itself a port, that has any port but a VM's tap or a veth whose other end is in another network namespace (so a bridge the LAN is on fails, and so does one with a VLAN, bond or other device stacked on a NIC), that a default route in any IPv4 or IPv6 routing table leaves by (or when the routes cannot be read), or that has an IPv4 address outside 10/8, 172.16/12 and 192.168/16 or an IPv6 address beyond its link. `ss -lntup` then shows those addresses next to 127.0.0.1 and nothing else.
- `RTC_TURN_TCP=1` is for a machine that only reaches this host through an ssh tunnel. It adds a TURN server (coturn) on 127.0.0.1, base + 10, which takes clients over TCP only, relays UDP only, from 127.0.0.1 ports base + 11 to base + 18 and only to 127.0.0.1, where LiveKit's candidate is, and is handed to clients by LiveKit. coturn has no rule for peer ports, so a client could also reach other UDP ports of 127.0.0.1, as any process of this host can. Forward base + 3 and base + 10 to the machine's own 127.0.0.1, and its media goes through the tunnel to LiveKit's loopback candidate.

`just rtc flutter-check` runs the peer elsewhere with `RTC_PEER_LAUNCH`, a shell command that starts it there and lasts as long as it, with its exit status. Such a peer is built with `--dart-define=RTC_PEER_CONTROL=127.0.0.1:<base + 19>` and connects to the check on that port of its own 127.0.0.1. On Android, `adb reverse` forwards base + 3 and base + 19. A VM on a guest bridge forwards them to the bridge address instead, and the check takes `RTC_PEER_CONTROL_HOST=<bridge address>` to listen there; it listens on no other address than 127.0.0.1 or a guest bridge's, since the peer is handed tokens and media keys. A peer that never connects has its launcher stopped, with its whole process group. Windows' own `sshd` crashes forwarding with `ssh -R`, so on Windows that is `netsh interface portproxy add v4tov4 listenaddress=127.0.0.1 listenport=<port> connectaddress=<bridge address> connectport=<port>`. The checks that stop this host's sound server are skipped for such a peer. With `RTC_PEER_VIDEO=none` it publishes only audio, for a machine without a camera.

The setups are the ways Element Call v0.28 can be in a call, and Meteor has to work with each of them:

| Setup | Homeserver | Membership | Token |
|---|---|---|---|
| `matrix_2_0` | rtc | sticky `org.matrix.msc4143.rtc.member` events | `get_token` from the homeserver |
| `compatibility` (Element Call's default) | rtc | `org.matrix.msc3401.call.member` state events | `get_token` from the homeserver |
| `legacy` | legacy | `org.matrix.msc3401.call.member` state events | `/sfu/get` with an OpenID token |

`just rtc check [setup...]` registers two users per setup, puts them into a new unencrypted room, joins one through Element Call and the other through the probe, and checks that each side receives the other's audio and video and that Element Call shows the probe as a member. Media flows over LiveKit whether or not the membership event is right, so only the last check shows that the probe's membership is understood. The test rooms let every member send call state events, as rooms Element Call creates do.

`just rtc flutter-check [setup...]` checks the media layer the app uses for calls: `livekit_client` behind `CallMediaEngine` with the key provider of `lib/services/call/`, built as `tool/rtc/flutter_peer.dart` into the app's debug bundle, which it replaces, and run in a headless sway and on a session bus of its own, so that it neither hands itself over to another Meteor nor takes over one. It checks that, with the sound server unreachable, WebRTC refuses to start and the process lives on; that a call goes on when the environment's sound server is stopped in the middle of it, the next call is refused, and calls work again once it is back; that the engine coming after a hot restart, which the peer stands in for with a new engine that never gave its lease back, closes the peer connection its predecessor kept the audio device open with, seen by the peer's connections to the sound server; for each setup in a new encrypted room, that the peer and Element Call decrypt each other's audio and video, the peer sending under key index 255; and that the peer's calls work before and after hanging up and after a hot restart that kept a lease, with the peer's resident memory after each. Each side is handed the other's media key directly: Element Call's from what it posts to LiveKit's E2EE worker, the peer's through a `setKey` message to that worker. Handing them out over to-device messages is not part of this check; `just rtc live-tests` covers that. Decryption shows in the stats: with a key that does not fit, packets arrive but no frame decodes and the audio energy stays 0. It also needs `sway`, `dbus-daemon` and `flock`.

The building blocks can also be used on their own:

- `tool/rtc/probe` is a MatrixRTC peer written with the Rust `livekit` crate (`just rtc probe --homeserver <url> --user <id> --device <id> --token <token> --room <id> --mode <matrix_2_0|compatibility> [--media off]`). It finds the transport the way Element Call does, sends the membership of the mode, publishes a tone and a moving picture, prints JSON lines as audio and video arrive, and leaves when stdin closes or on SIGTERM. With `--media off` it prints the SFU's URL and a token instead and leaves the media to whoever uses them. It has its own `[workspace]` and builds into `build/rtc-probe`, so neither the app nor `cargo nextest run --workspace` builds or links it.
- `tool/rtc/element-call.mjs` drives Element Call in headless Chromium with fake camera and microphone: `joinCall` and `stats` for scripts, or `node tool/rtc/element-call.mjs <setup> <user id> <device id> <token> <room id>`, which prints the RTP packets it sent and received once a second until it is stopped.
- `tool/rtc/matrix.mjs` lists the setups and registers users and makes rooms, encrypted if asked, on their homeservers.
- `tool/rtc/flutter_peer.dart` is a LiveKit participant made of the app's call media pieces, driven by JSON lines on stdin and stdout, or, built with `--dart-define=RTC_PEER_CONTROL=host:port` for Android, over a connection it makes there (through `adb reverse`); its header lists the commands.

The Rust side of calls has tests against the environment too, which are ignored unless asked for: `eval "$(just rtc env)"` and then `cargo nextest run -p meteor-matrix --run-ignored only -E 'test(/rtc::livekit_live_tests/)'` finds the transport of each homeserver, gets tokens the way of its setup, has LiveKit check them, and hands delayed leaves over where the homeserver takes them.

`cargo nextest run -p meteor-matrix --run-ignored only -E 'test(/ops::calls_live_tests::/)'` puts Meteor into calls with Element Call in each setup. Element Call runs through `tool/rtc/members.mjs`, which prints the names its tiles show whenever they change; Meteor signs in as the app does and joins without media, which Element Call shows as a tile waiting for media. In every setup Meteor sees Element Call's member, Element Call shows Meteor once it joins, and stops showing it once it hangs up. In `matrix_2_0` and `compatibility`, a Meteor in another process is killed in the call, and Element Call stops showing it once the delayed leave it kept alive fires. The `legacy` homeserver has no delayed events, so a device that dies there stays until its membership runs out, as Element Call's own do.

The same tests ring. Element Call starts a call through `tool/rtc/ring.mjs` with the parameters Element Web embeds it with for a direct chat (`sendNotificationType=ring&waitForCallPickup=true&autoLeave=true`), which prints when it joined and when it left the call. In every setup Meteor tells of the call ringing, declines it, and Element Call leaves well before the notification's 90 s lifetime, which is how it shows a decline. Meteor starting a call in a direct chat rings the other: the `rtc` homeserver's push rules (`.org.matrix.msc4075.rule.rtc.invite_for_me`) give its notification the sound `ring`, as `/notifications` of the other user shows. Element Call by itself has no screen for an incoming call, so that is as far as it can be checked.

In each setup, in an encrypted room, Meteor's media key also reaches Element Call and Element Call's reaches Meteor, as Olm to-device messages: Element Call hands LiveKit's E2EE worker Meteor's key under the identity of Meteor's membership, and Meteor tells Dart of Element Call's under the identity Element Call publishes with. Meteor takes keys from, and gives them to, devices their owner cross-signed, and those of users without cross-signing as unverified, which it tells Dart of: Element Call sets up no cross-signing, so its key comes as from an unverified device. A device of a user with cross-signing that the user didn't sign gets nothing and counts for nothing, which a further test checks by signing in a Meteor of the Element Call user that sets up cross-signing and signs only itself.

`just rtc live-tests [filter]` runs all of these, and also `ops::calls_media_live_tests`, which needs the Flutter peer and a display: it builds the peer as `flutter-check` does and, as there, starts a headless sway and a session bus for it alone (`RTC_PEER_BUS`), so that runs of other worktrees cannot take it over. The host's one camera can only be captured by one peer at a time, so every local peer of `flutter-check` and the live tests that may capture from it holds the lock file `RTC_CAMERA_LOCK` (`/tmp/meteor-rtc-camera.lock`) while it lives, and the next one waits for it; a peer that never turns its camera on leaves the lock to others. There the peer joins the SFU with Meteor's token and puts in the keys Meteor got over to-device messages, the way the app does, and the peer and Element Call each decode the other's audio and video. The app is single-instance, so these run one at a time.

The same tests also run the app's media as the app runs it, through `CallMediaController` in `lib/services/call/`: the peer gets Meteor's call session, token and media keys as the hub would give them (`follow` in the peer's header), joins the SFU on its own, and has to find Element Call's media under Element Call's membership, with its key marked as coming from an unverified device, and decode it, while Element Call decodes the peer's. Then the peer turns its microphone and camera off and on, and Element Call's tile for Meteor shows each change; Element Call does the same with its own buttons, and the controller tells of each. It switches its microphone, sound output and camera, after which Element Call keeps decoding; the only camera is the vivid one, so the camera switch restarts its capture rather than moving to another device. Leaving captures nothing more from the moment it is asked, has the hub take the membership back, and only then leaves the SFU: the SFU hearing first would send the delayed leave the JWT service holds, and Meteor would publish the membership again until its own leave came. The test checks that Meteor's device, once gone from the call, never comes back. Throughout, Element Call must not report a single frame of Meteor's it could not decrypt (`e2ee errors` in `members.mjs`, from what LiveKit's E2EE worker posts): Element Call has Meteor's key before Meteor's media starts, so such a frame is one that left unencrypted.

In an encrypted call the app also plays nothing it could not decrypt. One test brings in a member, the probe, that publishes its tone and picture unencrypted and hands nobody a key, once before the peer joins and once after the peer decodes Element Call's media, so that its tracks come with the first negotiation and with a later one: over the whole lives of its tracks, through hundreds of packets of each, not one of its video frames is decoded and none of its audio is played (the stats' `framesDecoded` and `totalAudioEnergy` stay 0), the controller tells that it cannot decrypt that member's media, and Element Call's media plays all along. Another hands the controller Element Call's key only after Element Call's media arrived: until then that media cannot be decrypted and is not played, and it plays as soon as the key is in. `live-tests` builds the probe for these.

That holds because of how the app sends in an encrypted call. `livekit_client` 2.13 makes the frame cryptor of a sender only once the track is published, after the peer connection took it in, so the first frames could leave in the clear; `CallFrameEncryption` in `lib/services/call/` instead hands LiveKit a track only once its sender has a cryptor with this device's key index set and enabled, and only after this device's key is in. Receiving, `livekit_client` decrypts only what a publisher says it encrypted, and enables every track it subscribes; `CallFrameEncryption` takes each received track on from the native event that brings it, mutes it at once, puts an enabled cryptor on it before the answer that lets the SFU send it goes out, and hands `livekit_client` a stand-in for it, so the track plays only while `livekit_client` wants it and its own cryptor last decrypted a frame. The cryptor decrypts under the publisher's participant sid, which the stream id carries before `livekit_client` knows whose track it is, and the keys of an identity are copied to its sids.

Another test starts the call the way the app does: in a direct chat as Meteor creates it, which is encrypted, the slot is opened as the call button opens it, and the controller joins through the session (`join` and `token` in the peer's header). Element Call comes later, with a device that didn't exist when Meteor's membership went out. In `matrix_2_0` and `compatibility` that membership is a sticky event, encrypted in an encrypted room, which such a device can't read: Element Call would neither show Meteor nor take its media key. Meteor sends its membership again whenever a device that may not have the room key comes to the room, a new device of a member or a new member, and the test checks that Element Call shows Meteor and that both sides decode each other.

`livekit_client` adds no WebRTC of its own: on every platform its plugin links against `flutter_webrtc`'s, which is the one WebRTC build in the app (`libwebrtc.so` in the Linux bundle, `libwebrtc.dll` on Windows, the `WebRTC-SDK` pod on Apple platforms and `io.github.webrtc-sdk:android` on Android, the same version both packages ask for, so Gradle and CocoaPods resolve it once). The Rust `livekit` crate stays in `tool/rtc/probe`, outside the workspace.

Which membership Meteor sends depends on the homeserver, not on the setup: sticky `org.matrix.msc4143.rtc.member` events where `/versions` advertises `org.matrix.msc4354` and the server keeps them sticky, `org.matrix.msc3401.call.member` state events elsewhere. Element Call reads both kinds in either mode.

## Building the MSIX

MSIX is the only supported way to install Meteor on Windows, version 1903 or later. On Windows, `just msix` builds a signed package for the host's architecture into `build/windows`; without `METEOR_MSIX_PFX` and `METEOR_MSIX_PFX_PASSWORD` naming a real certificate it signs with a generated test certificate, which a test machine trusts after `Import-Certificate -FilePath meteor-test.cer -CertStoreLocation Cert:\LocalMachine\TrustedPeople` in an administrator PowerShell (the command prints the certificate's path). Signing needs network access: the signature gets an RFC 3161 timestamp from `http://timestamp.digicert.com`, or the server `METEOR_MSIX_TIMESTAMP_URL` names, and the build fails without one. The package version is `major.minor.patch.0`, as the Microsoft Store requires, so a new package only upgrades an installed one after a `patch` bump.

## Building the Flatpak

Run these from the repository root with [just](https://github.com/casey/just):

- `just flatpak-deps` installs the runtimes the build needs; run it once.
- `just flatpak-install` builds and installs Meteor for the current user; then `flatpak run cc.lxy.meteor`.
- `just flatpak` only builds, and `just flatpak-bundle` packages a single-file `meteor.flatpak`.
- `just flatpak-download`, then `just flatpak-offline`, builds without any network.
- `just flatpak-sources` regenerates `flatpak/generated-sources` after a lock file or the Flutter version changes; `flutter test` fails until you do.
