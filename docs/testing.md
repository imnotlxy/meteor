# Testing

## Rust tests

Run them with [nextest](https://nexte.st) from the repository root:

```sh
cargo nextest run --workspace
```

Never use plain `cargo test`: nextest kills a test that runs past 30s and keeps tests that share a resource apart (`.config/nextest.toml`). Nextest skips doctests; run those with `cargo test --workspace --doc`.

Tests still pass when they run together in one process. What a test sets that code reads from process state (pauses, clocks, stand-ins, counters, the hub's Dart port) lives in a scope of the test's runtime, which production builds compile to plain statics or nothing:

- Async tests in `hub` and `meteor-matrix` are `#[tokio::test(crate = "crate::testing::scoped")]` (`meteor_net::testing::scoped` in hub). The runtime enters its own scope on every thread it runs; a plain `#[test]` thread gets one of its own.
- State for tests is a `Default` type taken with `scope::part::<T>()` in place of a static.
- A thread the code starts for itself enters the scope of the thread that started it (`scope::current()` there, `scope::enter` on the new one): the writer of a store (feature `test-scope` of `meteor-store`), the hub thread, which tests each have one of, and the thread of a push.
- Child processes start with `meteor_net::testing::spawn`, which takes their standard streams as `Streams`, not from the `Command`. A plain `Command::spawn` lets the child hold, until it execs, every descriptor of the process, including the file lock of an account another test just closed.

Failures are never retried. Results by test name are in `target/nextest/default/junit.xml`. To chase a flaky test, `just stress` repeats the tests matching a [filter](https://nexte.st/docs/filtersets/) under full CPU load (needs cargo-nextest 0.9.103 or newer):

```sh
just stress 'test(reconnect)' 50
```

Users, rooms and event JSON come from `meteor-fixtures`, which crates take as a dev-dependency: the constants `ME`, `ALICE`, `BOB`, `CAROL` and `ROOM`, the ids `room()`, `user(id)`, `room_id(id)` and `event_id(id)`, and builders that take everything a test may be about, such as `text(id, sender, ts, body)`, `message(id, sender, ts, content)`, `event(type, id, sender, ts, content)`, `state_event(type, state_key, id, sender, content)` and `power_levels(content, rules, creators)`. A test file whose events all share a sender or a time keeps a one-line helper over these rather than its own JSON.

A workspace build turns on the features any crate asks for in every crate, so a crate can build there and still fail on its own. After changing a manifest or what a crate uses of a dependency, run `just crates-check`, which checks each crate alone, with its tests, without default features and with all features.

### Room list rows

A room's stored row is updated in narrow ways (a message added to its counts, one decrypted event judged again), and each of them has to give what working the whole row out from the store gives. Three things hold them to that:

- In test builds, every row that is worked out in part or handed out is compared with the whole way (`rooms::row::checks`), in whichever test that happens. A difference aborts the test, so no caller can swallow it. Tests that count statements, or plant rows of another build, turn it off with `checks::turn_off()`.
- `rooms/tests/interleaved.rs` takes an account through steps drawn from fixed seeds, in any order, and compares every room after each step. A failure prints its seed and steps. More seeds: `METEOR_ROW_SEEDS=100..120 cargo nextest run -p meteor-matrix --run-ignored only more_seeds`.
- `notify/tests/live/interleaved.rs` does the same for what sync tells of: steps in any order (responses with several rooms and events, keys that come before, during or after the wait for them, receipts, messages of the user's own, redactions, rules and switches changing, rooms left or followed to a new version), each held to a model of the telling and to what must hold whatever the model says, such as that nothing read is told of and nothing is told of twice. More seeds: `METEOR_TELLING_SEEDS=100..104 cargo nextest run -p meteor-matrix --run-ignored only more_seeds_tell`, a few at a time, as nextest ends a test after 30 seconds.
- `rooms/tests/golden.rs` fails when what a fixed set of rooms is worked out or encoded as changes without `ROW_REVISION` or `SUMMARY_REVISION` (`rooms/mod.rs`) being bumped, which is what has stores of earlier builds redo their rows. After bumping: `UPDATE_ROOM_ROWS_GOLDEN=1 cargo nextest run -p meteor-matrix rooms::tests::golden`.

## Flutter tests

`flutter test` runs each test file in a process of its own, but the files also pass when they run together in one: a file that imports several test files and calls each one's `main` inside `group('<path>', main)`. That is much cheaper than a process per file, so checks run them that way. A file therefore leaves the process as it found it:

- It puts back what it replaced on a singleton or a platform: fetchers, `UrlLauncherPlatform.instance` and the like, mock method call handlers, and `MeteorNative.instanceForTesting`, which it sets to `null` again.
- Nothing holds a future from one test to the next. A future schedules its callbacks in the zone it was made in, and those of a test's fake clock never run once the test ended, so whoever awaits it later waits forever. `rootBundle` keeps what it loaded as such a future, so a test that loads an asset under the fake clock evicts it afterwards.
- The app lays out no HTML that came without the document Rust read it into, and shows the plain body instead. A file whose tests lay out HTML they wrote themselves calls `readHtmlWithoutDocuments()` (`test/support/message_documents.dart`) first, which has Rust read it for them and puts that back when the file is done.
- What the app holds of an account belongs to the `AccountScope` of one session (`lib/services/account_scope.dart`). A widget pumped without the app around it gets `AccountScope.forTesting`, and so does a test that sets up or reads a store: `AccountScope.forTesting.emoji`, `AccountScope.forTesting.part(LinkPreviews.of)`. There is one for each stand-in for Rust, since a stand-in is a Rust of its own; what a test sets up before it puts its stand-in in place goes on with it. `AccountScope.endForTesting()` ends the session as a sign-out would, and whoever asks next gets a new scope. What the app keeps for as long as it runs, like the list of signed-in accounts, goes with the `MeteorNative` instance it came from. The tests of what shows without a session (sign-in, the app lock, the share sheet, calls) call `outsideOfAnySession()` in their `main`, so that nothing there is lent a scope and a widget that asks for an account without need throws as it would in the app. To test what a page does with an answer that comes once its session ended, end the scope while the page is still there (`AccountScope.endForTesting()`), then let the answer through.

Widget tests pump through `test/support/app_harness.dart`, so that what the app puts around its pages is written once:

```dart
await pumpApp(tester, const AboutPage(), viewSize: const Size(500, 800), settings: testSettings());
await pumpRoomList(tester, timelineFactory: emptyTimelines);
await pumpChatRoom(tester, roomId: '!a:localhost', messages: [chatMessage(body: 'hi')]);
```

- `pumpApp` takes the view size, the settings scope (none unless given), the locale, the theme, `disableAnimations` and a `builder`; `testApp` is the same widget without pumping, and `useViewSize` only sets the size. `pumpRoomList` and `pumpChatRoom` add what those pages need and make their own `testSettings()` unless given some. None of them settles: the test pumps as it needs.
- `test/support/builders.dart` builds what Rust sends and the models read from it: `roomJson()`, `lastMessageJson()`, `chatMessageJson()` and `chatMessage()`. A test names only the fields it is about, and a field added to a DTO gets its default there.
- The parts of a chat room (timeline, composer, message actions, recorder, attachments, message keys) hold no widget, so their flows are tested without the page: `openChatRoomParts` (`test/support/chat_room_parts.dart`) makes them with a `FakeChatRoomEffects` in the page's place, which answers what a dialog or sheet would and keeps what the parts told the user. `testChatRoomParts` is a `testWidgets` that disposes them before the test checks for pending timers; a frame only comes when the test schedules one, as no page builds.
- What a page loads, follows and changes is in a model of its own (`PageModel`, `lib/services/page_model.dart`), next to the page as `<page>_model.dart`, which holds no widget: its test makes it with `const AccountHub(null)` and `const AccountEvents(null)` over a `FakeNative`, takes what it reports from `onReport`, and pumps nothing.
- `FakeNative` (`test/support/fake_native.dart`) stands in for Rust: answers by command name in `responses` (`chatRoomResponses` for an open chat room), `gates` to hold an answer back, `commands`, `commandNames` and `argsOf` for what was sent, `emit` for events, `rooms`, `emitRooms` and `emitRoom` for the room list, and `eventListenerCount` and `eventListenerOrigins` for what still listens to events. A test that computes answers extends it and overrides `onCommand`; `commandAnswer(value)`, `commandFailure(error, [code])` and `FakeNative.ok` are the results.

## Package tests

The app and the packages under `packages/` are one pub workspace: `flutter pub get` at the root resolves them together into the root `pubspec.lock`, so a package is analyzed and tested with the versions the app ships. Run a package's tests with `flutter test` in its directory. `packages/meteor_fcm` stays outside, as the committed tree does not depend on Firebase, and has its own `pubspec.lock`.

The Kotlin of `packages/meteor_media` has JVM unit tests, run from `android/`:

```sh
./gradlew :meteor_media:testDebugUnitTest
```

Its Swift that needs no Flutter has checks in `packages/meteor_media/darwin/checks/main.swift`, run on a Mac for macOS and on an iOS simulator; the file's header says how. Likewise the iOS clipboard of `packages/meteor_files` in `packages/meteor_files/ios/checks/main.swift`, run on an iOS simulator.

The QR scanner's camera can be tried on the Android emulator: start it with `-camera-back virtualscene -virtualscene-poster wall=code.png`, and walk the camera to the poster with `adb emu automation play Walk_to_image_room`. On a Mac without a camera, use the [test camera](test-camera.md).

On Linux the `vivid` module plays a picture as a camera: connect its HDMI capture to its HDMI output, then write the picture to the output in the format the capture reads:

```sh
v4l2-ctl -d /dev/video0 -i 3 -c hdmi_000_0_is_connected_to=2
v4l2-ctl -d /dev/video1 -o 1
gst-launch-1.0 filesrc location=code.pgm ! pnmdec ! imagefreeze ! videoconvert \
  ! video/x-raw,format=YUY2,width=1280,height=720,framerate=30/1 ! v4l2sink device=/dev/video1
```

Signing in with a QR code needs a homeserver that keeps rendezvous sessions and signs in through OAuth with a device authorization grant, which the homeserver of the end-to-end scenarios does not: Synapse with `experimental_features: {msc4108_enabled: true}` (or `msc4388_mode: open`) next to a Matrix Authentication Service. The whole exchange is tested in `native/meteor-matrix/src/accounts/qr_login` against the fake servers of `meteor_net::testing`.

End-to-end scenarios see no camera, whatever the host has, unless they set `QrCameraBackend.debugOverride` themselves.

The C++ of the Windows QR scanner in `packages/meteor_media` that needs no camera or Flutter has checks in `packages/meteor_media/windows/checks/main.cpp`, run on Windows; the file's header says how. They drive a capture through fake cameras and textures step by step, and read frames out of Media Foundation buffers they make themselves. On Windows the scanner sees only Media Foundation cameras, so a virtual camera to try it with has to be one made with `MFCreateVirtualCamera`; DirectShow ones such as Softcam are not listed.

## Tests against a real homeserver

Some Rust tests are ignored unless a homeserver is given. They run the app's stack from sign-in through sync to the timeline against any server with the accounts `tpl1` to `tpl3` (password: the name followed by `-pass`):

```sh
METEOR_TEST_HOMESERVER=http://127.0.0.1:PORT \
    cargo nextest run -p meteor-matrix --run-ignored only \
    -E 'test(/^(rooms|timelines|send)::live_tests::/)'
```

These cover what has to hold on Synapse as well as on continuwuity. For Synapse, start the Complement image the way `tool/stack-diff/harness/homeservers.py` does and register the three accounts. `ops::account_live_tests` share an account's data, so run them separately with `-j1` on a new server. The call tests need the call environment, see [Call testing](calls.md).

### A server that registers accounts

Creating an account needs a server whose authorization server names `create` in `prompt_values_supported`. Synapse with matrix-authentication-service (MAS) does while MAS has `account.password_registration_enabled: true`; Synapse reads the metadata once, so restart it after changing that. Run both with a Postgres for MAS in one pod, published on loopback only:

```sh
podman pod create --name mas -p 127.0.0.1:8757:8757 -p 127.0.0.1:8758:8758
```

- MAS (`mas-cli config generate` writes the keys): listen on `[::]:8758`, `http.public_base` and `http.issuer` `http://127.0.0.1:8758/`, `matrix.endpoint` `http://127.0.0.1:8757/`, `account.password_registration_email_required: false`, and `allow_insecure_uris: true` under `policy.data.client_registration`, as nothing here is HTTPS.
- Synapse: listen on 8757 with that as `public_baseurl`, and `matrix_authentication_service` with `enabled: true`, `endpoint: http://127.0.0.1:8758/` and the `matrix.secret` of MAS.

## End-to-end tests

The scenarios in `integration_test/` run the real app, with the real Rust hub, against a throwaway continuwuity on Linux:

```sh
just e2e            # every scenario
just e2e search     # the scenarios whose file name contains "search"
```

Requirements besides the Flutter Linux toolchain: `bwrap`, `flock`, `sway`, `dbus-run-session`, `dbus-monitor` and `curl` (Debian and Ubuntu packages `bubblewrap`, `util-linux`, `sway`, `dbus`, `curl`), with unprivileged user namespaces allowed. No root or containers are needed. The first run downloads the pinned continuwuity into `~/.cache/meteor-e2e/`, checked against the SHA-256 in `tool/e2e/homeservers/continuwuity.sh`.

`tool/e2e/run.sh` downloads and builds first, then runs each scenario in a bubblewrap sandbox with headless sway, its own D-Bus, PID and network namespaces, a private `/tmp`, loopback only and the checkout read-only. Everything in a sandbox dies with it, even when the runner is killed.

The app is built once per run, with every scenario in it (`build/e2e/scenarios.dart`, generated), and each scenario only starts it: `METEOR_E2E_SCENARIO` names the scenario file whose `main` runs, and the exit status says whether it ran a test and all its tests passed, counting errors a test leaves behind until the scenario ends (`integration_test/support/scenario_runner.dart`). So `flutter test integration_test/...` is not how scenarios run.

- `E2E_JOBS` sets how many sandboxes run at once (`E2E_JOBS=4 just e2e`). The default follows the number of cores and the free memory; a sandbox needs about 2 GiB.
- A checkout runs one `just e2e` at a time, since runs share `.dart_tool` and the build directory; a second one fails at once. Runs in different checkouts are independent, apart from waiting on Flutter's SDK lock.
- Output goes to a new `build/e2e/<time>.<random>/` (or `E2E_OUT`): `build.log`, each sandbox's logs in `session-<n>/`, and per scenario `app.log`, `homeserver.log`, `requests.jsonl`, the screenshots, and on failure `failure.png` and `failure-widgets.txt`.

### On Windows

`just e2e-windows [filter]` runs the scenarios with the app on a Windows VM and the homeservers on this host, one scenario after another (`tool/e2e/remote.sh`):

```sh
E2E_WINDOWS=user@vm E2E_WINDOWS_CHECKOUT=/c/src/meteor just e2e-windows
```

- The VM: Git Bash as the shell of its ssh server, with `flutter` and `cargo` on the `PATH` and what a Windows build of Meteor needs ([building](building.md)), and its user logged in at the console, as only an interactive session can draw the app. Each scenario starts the app there by the scheduled task `MeteorE2E`, which the run creates.
- `E2E_WINDOWS_CHECKOUT` is the VM's copy of the checkout, in Git Bash form. The run copies the files whose content differs into it and builds there; the app replaces the debug build in `build\windows`. Files it copied there and that are gone here since are removed there, unless they changed there; nothing else is.
- The homeservers, and the launcher that starts them for the scenarios (`tool/e2e/remote/launcher.dart`), listen on 127.0.0.1 here, and its ssh connection forwards them to 127.0.0.1 on the VM. Nothing listens on the address of the bridge to the VM, as Linux would take connections to it in from the LAN as well.
- That ssh connection also holds a lock of the VM user's from before the copy until the run cleaned up, so a second run with the same user, from any checkout, stops at once. Windows lets go of it when the holding process ends, however the run ends.
- Each scenario gets a Windows user profile of its own under `build\e2e\windows\work` on the VM, by `USERPROFILE`, so the app never sees the data of the user it runs as; the scenario fails at the start if the app would store anywhere else. The run removes that directory and the scenario's output there afterwards, and copies the output to `build/e2e/<time>.<random>/` here first, laid out as on Linux.
- The app lays out at 1280×720, the size of the Linux scenarios' screen, whatever the size of the VM's. Once its window shows, a scenario clicks its title bar, as a process started by a task does not get the foreground otherwise, and the console must be unlocked for that. Nothing else should use the console during a run.
- Scenarios that check something only Linux has, such as D-Bus or sway, skip themselves elsewhere and say why.

### On macOS

`just e2e-macos [filter]` does the same with the app on a Mac:

```sh
E2E_MACOS=user@mac E2E_MACOS_CHECKOUT=/path/to/meteor-e2e just e2e-macos
```

- The Mac: Flutter, Xcode and Rust as for a macOS build of Meteor ([building](building.md)), on the `PATH` of a non-interactive ssh login (for zsh, `~/.zshenv`), and the ssh user logged in at the console, as the app draws on that desktop. No signing setup is needed. Give the run a checkout of its own, as it copies files into it and builds there.
- The copy, the build and the forwarding of the homeservers work as for Windows, only on 127.0.0.1 of both machines. The copy sums files with `sha1sum` where there is one and with `shasum` otherwise.
- The run holds `~/gui.lock` on the Mac (a directory, made by `mkdir`) from before the copy until it cleaned up, and fails at once if it exists, as something else then drives that desktop. It writes its process and the Mac's boot session into the lock, so that the next run takes over a lock left by a run that was killed or by a restart; a lock without that is never touched. It keeps the display awake with `caffeinate` while it runs, since the app does not become active on a sleeping display.
- The app is a debug build signed for the Mac only, without the sandbox and without the app group (`tool/e2e/macos/E2E.entitlements`), with the signing identifier `cc.lxy.meteor.e2e` so that macOS keeps its saved window state apart from the Mac's own Meteor, and started from the ssh session. Each scenario gives it a home directory of its own under `build/e2e/macos/work` (`HOME` and `CFFIXED_USER_HOME`), so it neither sees the data of the Mac's own Meteor in the group container nor that of the user it runs as. The app keeps nothing in the keychain.
- macOS gives no microphone to an app started from ssh, so the scenarios that record skip themselves there.
- Each scenario learns from `tool/e2e/macos/audio_input.sh` whether the Mac has an audio input, and those that check recorded sound skip themselves if it has none.

### On Android

`just e2e-android [filter]` does the same with the app on the Android emulator of a Mac:

```sh
E2E_ANDROID=user@mac E2E_ANDROID_CHECKOUT=/path/to/meteor-e2e-android just e2e-android
```

- The Mac: as for macOS, plus the Android SDK with the emulator, `adb`, the NDK and the Rust target `aarch64-linux-android` ([building](building.md)), and `ANDROID_HOME` set for a non-interactive ssh login. Give the run a checkout of its own; it builds there, an arm64 debug APK and `meteor-headless` for Android.
- The emulator is that of the AVD `E2E_ANDROID_AVD` (`meteor-play` by default). The run uses it if it runs and otherwise starts it without a window, and stops it again at the end. It holds `~/gui.lock` as on macOS, and fails at once if a device session of agent-device, such as one of T3 Code, claimed the emulator.
- The app is a package of its own, `cc.lxy.meteor.e2e`, labelled Meteor E2E, which the build installs next to any Meteor on the emulator, so that clearing its data before and after each scenario leaves Meteor's alone. It gets the microphone, camera and notification permissions after each clearing.
- The homeservers reach the emulator's 127.0.0.1 through the ssh connection and then `adb reverse`. The run records each forward it made and, at its end or once it is stopped, removes those that still lead where it made them lead; the adb server's other forwards stay.
- Sign-ins come back to the scheme `com.github.imnotlxy.meteor.e2e` rather than Meteor's.
- An Android app gets no environment, so the scenario's settings are its arguments (`dart_entrypoint_args`), and its standard output goes nowhere, so it prints to the system log. `app.log` is the log of the app's process, and the exit status is the last line it prints. A headless device or notification process runs `meteor-headless` from the app's extracted libraries, as Android lets an app execute nothing else it brought.

### On iOS

`just e2e-ios [filter]` does the same with the app on an iOS simulator of a Mac:

```sh
E2E_IOS=user@mac E2E_IOS_CHECKOUT=/path/to/meteor-e2e-ios just e2e-ios
```

- The Mac: as for macOS, plus Xcode's iOS simulator runtime and the Rust target `aarch64-apple-ios-sim` ([building](building.md)). Give the run a checkout of its own; it builds there, a debug build of the app for the simulator and `meteor-headless` for the simulator.
- The run has a simulator device of its own, named by `E2E_IOS_DEVICE` (`Meteor E2E` by default), which it makes with `simctl create` if the Mac has none, as other devices there hold the data of whatever else used them. It boots the device if it is shut down, without a window, and shuts it down again at the end. It holds `~/gui.lock` as on macOS, and fails at once if a device session of agent-device, such as one of T3 Code, claimed the device.
- The app is one of its own, `cc.lxy.meteor.e2e`, labelled Meteor E2E: Meteor's simulator build with that bundle identifier, without the app extensions and without entitlements, so it never reaches the app group container. The Xcode project and Meteor's own builds stay as they are. It is installed anew before each scenario and uninstalled after it, which takes its data along, and gets the microphone, camera and photos permissions after each install.
- The simulator shares the Mac's 127.0.0.1, so the homeservers forwarded there need nothing more.
- simctl hands the scenario's settings to the app as its environment, which Dart on iOS reads only through `getenv`, and passes on what the app prints but not its exit status, which the last line it prints says.
- Dart starts no processes on iOS, so the scenarios start `meteor-headless` there with `posix_spawn` (`integration_test/support/processes.dart`), with its standard streams through named pipes.
- The simulator turns semantics on for every app once its view appeared, so the scenarios wait for that before they start.
- The simulator records from the Mac's audio input, so scenarios that check recorded sound skip themselves if the Mac has none, as on macOS.

### Writing a scenario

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

- `Actor` (`support/actor.dart`) is anyone but the app: it seeds rooms and history over the client-server API and plays the other side.
- `HeadlessDevice` (`support/headless_device.dart`) is another device of an actor's account with real encryption keys, for verification and key sharing. It runs `meteor-headless` (or the build `METEOR_E2E_HEADLESS` names); new actions are process commands in `native/headless`.
- `MeteorApp` (`support/meteor_app.dart`) drives the app by text, tooltip, key or semantics label. `waitFor` and `waitUntil` pump frames until a condition holds. Never add sleeps, and don't use `pumpAndSettle`, which never returns while a progress indicator spins.
- `homeserver.requests` is the log of the proxy in front of the server. To assert that a request did not happen, first wait for something in the app that proves its moment has passed.
