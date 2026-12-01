# System integration

## Single instance

Two Meteor processes for the same user would share one data directory and crypto store, so a second launch hands its arguments to the running instance and exits:

- **Linux**: the app owns the D-Bus name `cc.lxy.meteor` on the session bus; a second launch forwards its command line over D-Bus. If the bus forbids owning the name, Meteor starts without the guard.
- **macOS**: `open -n` and running `Meteor.app/Contents/MacOS/meteor` directly activate the running instance and exit.
- **Windows**: the first process holds an exclusive lock on `instance.lock` next to the data directory under `%APPDATA%`. A launch in the same logon session forwards its arguments with `WM_COPYDATA`; one in another logon session shows a message box and exits.

Debug and release builds share the data directory, so they exclude each other too. During development, `flutter run` exits right away while another Meteor runs in the same session; quit that one first. To run a second instance on Linux, give it its own data directory and session bus:

```sh
XDG_DATA_HOME=/tmp/meteor-second dbus-run-session -- flutter run -d linux
```

On macOS a second instance needs a different bundle identifier, and on Windows another Windows account.

## Opening Matrix links

Meteor opens `matrix:` links (`matrix:r/room:example.org`, `matrix:u/user:example.org`, ...) from the system, and matrix.to links where the platform routes them to Meteor. The runners pass them to Dart on the `cc.lxy.meteor/system_links` channel.

- **Linux**: the desktop file declares `x-scheme-handler/matrix`. matrix.to is not registered, since `https` links belong to the browser.
- **Android**: `PackageLaunchActivity` takes `matrix:` links and hands them to the running `MainActivity` (`MainLaunch.kt`). matrix.to is an unverified link (matrix.to can't list Meteor in its `assetlinks.json`), so it opens in Meteor only if the user adds it under Meteor's "Open by default" settings.
- **iOS and macOS**: `Info.plist` registers the `matrix` URL scheme.
- **Windows**: only the MSIX package registers `matrix:`, in its manifest; the plain executable registers nothing.

## Signing in through the browser

OAuth 2.0 and SSO logins open the server's page outside the app (RFC 8252), so it shares the browser's cookies, passwords and passkeys. `BrowserLogins` in `native/meteor-net/src/auth/browser.rs` picks the way back by system and by kind of login (`WaysBack`): a loopback listener of the attempt (`http://127.0.0.1:<port>/callback`), or the app's scheme, `com.github.imnotlxy.meteor:/login/callback` (`APP_REDIRECT_URI`). Servers such as MAS only register a private-use scheme that is the reverse of the host of the client's `client_uri` (or of a parent of it) with further labels after it, and only with a single slash, so the scheme follows `CLIENT_URI` and not the application id.

| | OAuth 2.0 | `m.login.sso` |
| --- | --- | --- |
| Desktop | loopback | loopback |
| Android | scheme | loopback |
| iOS | scheme | scheme |

On Android any app can claim the scheme too. An OAuth code is of no use without the PKCE verifier, which never leaves Rust, but the login token of `m.login.sso` signs in whoever holds it, so it only goes to the listener (RFC 8252 section 7.1 and 8.1). On iOS the scheme is not registered in `Info.plist`: `ASWebAuthenticationSession` gives the redirect of its own page to the session that opened it and to nobody else, so both kinds use it.

On Android and iOS the page is opened by `BrowserSignIn` in `packages/meteor_files`.

- **Android**: `BrowserSignInActivity` opens a Custom Tab of the default browser, which is a plain browser tab if that browser has no Custom Tabs, and stays under it; coming back to it without a redirect counts as closing the page. `MainActivity` has no task affinity, so the system could not route a redirect into its task by launch mode; it sees none of this but an activity result.
  - *Scheme*: the manifest claims it for `BrowserSignInRedirectActivity`, which shows nothing. The app's build sets it (`meteorSignInScheme` in `android/app/build.gradle.kts`, which a Rust test holds to `APP_REDIRECT_URI`), and the app reads it from the activity's meta-data at start and hands it to Rust (`set_browser_login_scheme`): the end-to-end build claims `com.github.imnotlxy.meteor.e2e`, so that each app installed next to the other gets its own logins back. It is exported, so before anything else happens the address is held against the one the open sign-in expects (`ExpectedRedirect`: a view of exactly the redirect address, with the `state` of the attempt once). Anything else, such as the redirect of an attempt given up or one that comes twice, is dropped there and the open sign-in goes on waiting.
  - *Loopback*: the browser makes the request to `127.0.0.1` and the app only listens, so the network security configuration has no part in it. A process under a browser can be frozen, and a frozen one answers nobody, so `BrowserSignInService` runs in the foreground for as long as such a page is open (the "Waiting for browser" notification). Rust says when the redirect arrived (`browser_login_finishing`), and the login page closes the tab with `BrowserSignIn.close`.
- **iOS**: `ASWebAuthenticationSession` with a non-ephemeral session.

## Clipboard on Android

Android's clipboard holds URIs, not image bytes, so "Copy image" writes the image (decrypted, for encrypted rooms) to `cache/meteor_files/copied_images` and puts a content URI of `ClipboardImageProvider` on the clipboard. The provider is not exported; apps read the file only through the grant the clipboard gives them. The clip's description names the file, and every other file there is deleted when Meteor can see what the clipboard holds: after the next copy, when the clipboard changes while Meteor is in front, and when its window gains focus (including app start). The file the clipboard still offers stays, so pasting it later in another app works. The clip is not marked sensitive, so the system shows its preview.

Pasting reads the clip's content URIs while the grant holds and copies them to `cache/meteor_files/pasted/<uuid>`. The composer deletes that folder once the attachment preview is closed; the first paste of a process clears what an earlier process left. Since Flutter's toolbar only offers Paste for text, the composer adds the item when the clip's description (read without the system's "pasted" notice) lists other types. Keyboards that insert images (`commitContent`) reach the composer through `contentInsertionConfiguration`.

## Clipboard on iOS

"Copy image" puts one pasteboard item on `UIPasteboard.general` that holds the PNG and, for images sent in another format (such as an animated GIF), the original bytes under their type. The pasteboard keeps the data itself, so a decrypted image is never written to a file.

iOS asks the user ("Allow Paste") before an app reads what another app copied, unless Meteor's "Paste from Other Apps" setting is Allow. The item types are read without asking, so the composer offers Paste for images and files from them, and a paste of text leaves the reading, and the one question, to Flutter's text paste. A paste of an image or file reads the data with `data(forPasteboardType:inItemSet:)` on the main thread, which is what asks. If the user declines, or the setting is Deny, nothing is read and the paste inserts nothing, without an error. The iOS 27 simulator cannot show the question (SpringBoard refuses the alert for `pasted`) and declines every read, so test pastes there with the setting at Allow. One image is pasted as an image (PNG, JPEG, GIF and WebP as they are, HEIC, TIFF and BMP converted to an upright PNG); several items, or one that is not an image, are written to `tmp/meteor_files/pasted/<uuid>`, which the composer deletes once the attachment preview is closed. The first paste of a process clears what an earlier process left.

## Notifications shown while Meteor did not run

On Linux the UnifiedPush helper `meteor-unifiedpush` shows pushes while Meteor does not run (see [push notifications](push.md#unifiedpush)) and ends right after. In the Flatpak it shows them through the notification portal, which keeps them by the app's ID: a click activates the app's `open-notification` action (`org.freedesktop.Application.ActivateAction`, parameter `(sss)`: account, room, event) on `cc.lxy.meteor`.

- If Meteor runs, its GApplication takes the action (`linux/runner/notification_activation.cc`), shows the window with the activation token the portal passes, and hands the room to Dart on `cc.lxy.meteor/notification_activation`, which opens it like a tap on any other notification.
- If not, the session bus starts Meteor for it from the Flatpak's exported `cc.lxy.meteor.service` (`meteor --gapplication-service`): GApplication then runs without opening a window until the action shows it, and Dart opens the room like a launch's tap, once the session is restored.

Outside the Flatpak the helper uses `org.freedesktop.Notifications`, whose clicks only reach a process that still runs, so they open nothing.

## Notifications on Linux

The app and the UnifiedPush helper speak to the desktop with the same Rust code, `native/meteor-dbus`, and Dart has no D-Bus code for notifications or UnifiedPush: it uses the `desktop_*` and `unified_push_*` hub commands and the `desktop_notification`, `desktop_call_pressed` and `unified_push` events (`LinuxDesktopNotifications`, `LinuxUnifiedPushConnector`).

- Messages go to `org.freedesktop.Notifications`, one per room, a conversation of its latest six lines, with buttons to open the room and mark it read and, where the server declares `inline-reply`, a field to reply. Ringing calls go there too, with buttons to answer and decline, unless the app runs in a Flatpak, where they go through the notification portal, which can show them as calls.
- What the servers and portals do differently is handled in `meteor-dbus`, each with its test against a fake server or portal that declares what the test says: see the comments of `server.rs` and `portal.rs`. Without a session bus, a server or a portal nothing fails; a bus or server that comes later is used from then on.
- What Dart asks of the desktop and what sync tells of takes effect in the order it was issued, though each runs as a task of its own: it takes a turn when it is issued and its first step, the one that changes what the next one goes by, waits for that turn; the server gets notifications and closes in the order of those steps. The model is described at the top of `hub/src/ffi/desktop/mod.rs`, and `interleaved_tests.rs` there holds it to random orders. Dart issues nothing before `desktop_notifications_start` has returned, and Rust keeps what sync tells of until it is started and Dart has said what it knows.
- The connection, the names it owns and the notifications that are up belong to the Rust runtime, which outlives a hot restart of the Dart side: starting again keeps them, and only takes back the notifications of calls the interface before left up.
