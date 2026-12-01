# Push notifications

Meteor receives pushes while it is not running through Firebase Cloud Messaging (FCM) on Android, iOS and macOS, and through [UnifiedPush](https://unifiedpush.org) on Android and, in the Flatpak, on Linux. The app only knows the `PushProvider` interface (`packages/meteor_push`); `PushManager` registers the endpoint of the provider chosen in the settings as an HTTP pusher (`format: event_id_only`) for the account in front, and removes it on logout, on a switch of provider and when the provider loses the endpoint. Without push, notifications appear only while the app is running.

Pushes that arrive while the app is not in front all end in `handleBackgroundPush`/`handleUnifiedPush` (`lib/services/push/push_background.dart`), which have Rust resolve the event and show what it says with the same notification code as sync.

## What a notification says

Rust decides it once, for every way an event is told of: `meteor_matrix::notify` gives a `PushNotificationData` that says whether anything shows (`status`), the title and body in the user's language, and the avatar files. Dart, the notification service extensions of iOS and macOS and the UnifiedPush helper only present it.

- The account's push rules, the ignore list and redactions are judged where the event is read (`notify/resolve.rs`), and the device's switches after that (`notify::conclude`): with notifications off nothing shows, and with "mentions only" only what highlights the user.
- `notify/settings.rs` is the one Rust reader of the app's `settings.json`, which `AppSettingsController` writes. A process beside the app (a push handler, an extension, the helper) reads it for each event, so none of them has to be told of a switch. The running app tells Rust the two switches as it has them in memory (`set_notification_switches`), which hold over the file for what sync tells of: a file that can't be written must not keep telling of what the user turned off.
- `notify/wording.rs` words it from the app's translations, which `native/meteor-matrix/build.rs` takes out of `lib/l10n/*.arb`. The language is the one the settings name, or else the first of the system's that the app has: the app tells Rust the language of its interface, also when the system's languages change while it runs, a push handler or extension what the platform prefers (`meteor_set_notification_locales`), and the helper reads the locale of its environment.
- An event is shown once, whichever way gets to it first: whoever shows it takes its mark right before asking the system to show it (`notify/told.rs`). The mark is not undone when that request then fails or the process dies, so this keeps an event from showing twice, not from never showing.
- Avatars are the files of `notify/avatar.rs`, small PNGs. A push comes with the path of its room's picture, fetched for it. What sync tells of comes with the paths of the pictures that are kept already, and the app asks for the room's (`notification_avatar`) while it shows the notification; a sender's picture is never fetched for a notification.

### While the app runs

Sync tells of events too (`notify/live.rs`, for the account in front only, as the app shows no other account's notifications):

- Which event is unread and notifies is what the walk that counts a room's unread events says (`rooms/unread.rs`): rules, receipts, the echo of what was just read, the user's own messages, threads, the ignore list and redactions count for a notification as they do for the room's badge. `live.rs` asks it about the events new to the store, in rooms the user was in before the response, and tells of the newest one that notifies; the history a room comes with and what paging back finds are never asked about, and a room the user followed to its new version tells of nothing. See the module's documentation for the rest, such as that nothing is told of while a newer event of the room waits for its key. What is asked about is kept in memory, up to 64 events of a room, so nothing held back for a missing key outlives the process.
- The app gets a `notification` event with the `PushNotificationData`, and asks once more how the event stands right before it shows it (`standing_notification`): the room may have been read, left or muted by then, and the summary that says so may have got to the app first. A room read while the room's picture is fetched takes the notification back before it shows (`NotificationService` gives each room's shows a generation). `NotificationCoordinator` holds a notification back for what only it knows at that moment: the app is in front and shows the room, the user wants none while it is in front, a switch was just flipped. It leaves a ringing call to the alerts of the call, and asks Rust again when those alerts are turned off and the call's notification takes over.
- On Linux these steps are one, and all Rust's: the hub sees the `notification` event as it goes out and shows it itself (`hub/src/ffi/desktop/rooms.rs`): it asks how the event stands, fetches the room's picture, marks the event as told of, and right before the notification goes out asks again about every line not shown yet, its own and those of shows still under way, so that a line read meanwhile never goes out. What only the app knows it says with `desktop_set_presence`: whether it is signed in, in front and which room it shows, whether the user wants notifications then, which calls ring with alerts of their own, and the words on the buttons. Each room's notification is a conversation Rust keeps, so a redacted line goes out of it, also for what Dart asked to show (a call the alerts no longer tell of).
- A redacted message is taken out of what the system shows of its room, whichever message was told of last and whoever told of it: Rust passes on the event, its sender and its time, which is what a line is found by.

| Platform | A redacted message |
| --- | --- |
| Android | Its line goes out of the room's conversation, also from a notification a push or an earlier run of the app put up; the notification goes once no line is left. |
| Linux | Its line goes out of the room's notification that this run of the app shows. Notifications of an earlier run are closed when the app starts, and one the UnifiedPush helper showed has no lines to take out: it stays until its room is read. |
| iOS, macOS, Windows | A room's notification shows one message. It is taken away if it shows the redacted one, as the app showed it in this run or, where the system lists what it still shows, in an earlier one; on iOS and macOS a push the system showed of it by itself is removed too. A notification of a newer message stays. Not tried on a device. |

### What the switches do to a push

"Enable notifications" and "Only notify for mentions" live in the app's settings on the device. The homeserver knows neither, so it sends the push all the same, and what happens to it depends on who gets to resolve it:

| Platform | A push the switches hold back |
| --- | --- |
| Android (FCM data message, UnifiedPush) | Shows nothing: the app's handler is all that could show it. |
| Linux (UnifiedPush helper) | Shows nothing, likewise. |
| iOS, macOS | The notification service extension hands the system content without title or body, keeping the gateway's badge, as it does for an event the account's push rules leave out. That keeps the message's words out of what shows. Whether the system then shows nothing is the system's to decide while the extension lacks the entitlement to drop a push (`com.apple.developer.usernotifications.filtering`, applied for, see `NotificationService.swift`); and if the system ends the extension before Rust answered, the gateway's generic alert shows. Not tried on a device. |

Holding a push back for good on iOS and macOS takes that entitlement, or not having the server send it: removing the pusher while notifications are off, which `PushManager` does not do. "Only notify for mentions" could only be held back at the server by rewriting the account's push rules, which would change what the user's other clients notify for.

A push the app could not resolve at all on Android (Rust gave no answer, or one that does not decode) shows as "You have a new message" in the app's own words: it came, and nothing says it should not show. A failure Rust reports comes worded by Rust.

## UnifiedPush

`packages/meteor_unifiedpush` registers with a distributor app (such as ntfy) and `UnifiedPushProvider` turns its endpoint into a pusher. The pusher's `pushkey` is the endpoint; its `data.url` is the Matrix gateway that turns the homeserver's notify request into a push to the endpoint, forwarding the request's body (`{"notification": {...}}`) unchanged.

- Android: UnifiedPush's connector library (`org.unifiedpush.android:connector`) does the distributor protocol. `UnifiedPushReceiver` keeps the endpoint and hands each push to `UnifiedPushJobService`, a job that keeps the process alive while `unifiedPushBackgroundMain` handles the push in an engine of its own, as FCM's job service does. Pushes are dropped while the app is in front, where sync shows the event.
- Linux: the D-Bus specification, spoken by `native/meteor-dbus/src/unifiedpush` for the app and the helper alike, which is the only reader and writer of `unifiedpush.json`. While Meteor runs, its `Connector` owns `cc.lxy.meteor.UnifiedPush` and answers `org.unifiedpush.Connector2` at `/org/unifiedpush/Connector`; Dart reaches it through the `unified_push_*` commands and the `unified_push` event (`LinuxUnifiedPushConnector`), and pushes are dropped there, as sync shows the event. While it does not run, the session bus starts `meteor-unifiedpush` (`native/unifiedpush-helper`) for the call, from the Flatpak's exported `cc.lxy.meteor.UnifiedPush.service`, like the notification service extension of iOS and macOS:
  - It takes the name, gives it back at once and handles every call that came before the answer to `ReleaseName`, then ends: no process stays and nothing waits on a clock. The app asks for the name with `REPLACE_EXISTING` and the helper allows replacement, so one call reaches one process. Both sides of this are in `unifiedpush/name.rs`, which says why no push is lost or taken twice while the name changes hands.
  - A push is read with `meteor_matrix::notify::parse_gateway_push` (the same code as Android's background handler) and resolved with `notify::fetch` without waiting for a key: a crypto store reader, no lease, keys the push lacks go to the app through `notify/wanted_keys.rs`. Such a push shows as an encrypted message.
  - It shows what `notify::fetch` says to show, as every other way a push is shown does (see [What a notification says](#what-a-notification-says)), with the same `meteor-dbus` code as the app. In the Flatpak it goes through the notification portal, one per room, whose click activates the app's `open-notification` action (see [system integration](system-integration.md#notifications-shown-while-meteor-did-not-run)); outside it, to `org.freedesktop.Notifications` with the room's picture, whose clicks need the process that showed them.
  - `NewEndpoint` and `Unregistered` are written to `unifiedpush.json` in the data directory, which the connector shares: the app registers the new endpoint, or removes the pusher, on its next start.
  - The Flatpak needs `--talk-name=org.unifiedpush.Distributor.*`; the names under the app id need no `--own-name`.

A registration the distributor ended, or one whose distributor was removed (Android), waits for the user to choose a distributor again, also over a restart. On Linux a distributor that is not on the bus is waited for instead of taken for removed, and the app registers again once its name appears.

The gateway is picked as Element X does (`PushGatewayChoice`, `meteor_net::discover_push_gateway`):

1. `GET /_matrix/push/v1/notify` on the endpoint's origin. An answer of 200 with `{"unifiedpush":{"gateway":"matrix"}}` makes that URL the gateway.
2. 200 with anything else, 401, 403, 404, 405 or 406, or an endpoint that is no URL: UnifiedPush's public gateway, `https://matrix.gateway.unifiedpush.org/_matrix/push/v1/notify` (`defaultUnifiedPushGateway`).
3. Network errors and other answers: the gateway picked last for the same endpoint, or else the public one.

The public gateway sees, for each push, the homeserver that sends it, the endpoint it forwards to and the notify request: room ID, event ID, unread count, priority and the pusher's data (the account's directory name). With `event_id_only` it never sees message content or sender names.

Tests never reach the public gateway: unit tests pass a local `defaultGateway`, and the end-to-end scenarios (`integration_test/unified_push_*_test.dart`, with a distributor on the sandbox's session bus in `integration_test/support/test_distributor.dart`) set `PushGatewayChoice.debugDefaultGatewayOverride`. `unified_push_closed_test.dart` has the sandbox's bus start the helper (`tool/e2e/session-bus.conf` gives it a service directory in the sandbox's `/tmp`).

## FCM

The committed tree does not depend on Firebase: the FCM transport is `packages/meteor_fcm`, outside the app's dependencies.

| Build | FCM |
| --- | --- |
| Android for the Play Store, iOS, macOS release | enable first |
| Windows, Linux, Flatpak | build as is |

Enable it with [just](https://github.com/casey/just) (or `tool/fcm.sh enable`), then build as usual:

```sh
just fcm                      # add meteor_fcm to the app
flutter build appbundle
just fcm-off                  # back to the build without Firebase
just fcm-build ipa --release  # enable and build in one step, numbered for the store
just fcm-off                  # back to the build without Firebase
```

- Enabling edits tracked files (`pubspec.yaml`, `pubspec.lock`, `lib/services/push/fcm_registration.dart`, the generated plugin registrants). Don't commit them; `just fcm-off` restores them. Both directions are idempotent and undo themselves if `flutter pub` fails.
- Don't build Windows with FCM enabled: `firebase_core`'s Windows plugin fails to link on ARM64.
- Builds with FCM are pinned: `packages/meteor_fcm/app.pubspec.lock` is the app's lockfile with FCM, and `packages/meteor_fcm/apple/Package.resolved` pins the Firebase Swift packages; enabling copies it into the Xcode workspaces.
- When `just fcm` warns that the recorded lockfile is stale, or after upgrading `firebase_core` or `firebase_messaging`, let Xcode resolve once with FCM enabled, run `just fcm-lock` and commit both files.
- Test the FCM package on its own: `cd packages/meteor_fcm && flutter analyze && flutter test`. Its `pubspec.lock` pins that; after `just fcm-lock`, copy `app.pubspec.lock` over it and run `flutter pub get` there to keep the two at the same versions.
