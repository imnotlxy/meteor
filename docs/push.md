# Push notifications

Meteor receives pushes while it is not running through Firebase Cloud Messaging (FCM) on Android, iOS and macOS, and through [UnifiedPush](https://unifiedpush.org) on Android and, in the Flatpak, on Linux. The app only knows the `PushProvider` interface (`packages/meteor_push`); `PushManager` registers the endpoint of the provider chosen in the settings as an HTTP pusher (`format: event_id_only`) for the account in front, and removes it on logout, on a switch of provider and when the provider loses the endpoint. Without push, notifications appear only while the app is running.

Pushes that arrive while the app is not in front all end in `handleBackgroundPush`/`handleUnifiedPush` (`lib/services/push/push_background.dart`), which fetch the event through Rust and show it with the same notification code as sync.

## UnifiedPush

`packages/meteor_unifiedpush` registers with a distributor app (such as ntfy) and `UnifiedPushProvider` turns its endpoint into a pusher. The pusher's `pushkey` is the endpoint; its `data.url` is the Matrix gateway that turns the homeserver's notify request into a push to the endpoint, forwarding the request's body (`{"notification": {...}}`) unchanged.

- Android: UnifiedPush's connector library (`org.unifiedpush.android:connector`) does the distributor protocol. `UnifiedPushReceiver` keeps the endpoint and hands each push to `UnifiedPushJobService`, a job that keeps the process alive while `unifiedPushBackgroundMain` handles the push in an engine of its own, as FCM's job service does. Pushes are dropped while the app is in front, where sync shows the event.
- Linux: the D-Bus specification. While Meteor runs, `LinuxUnifiedPushConnector` (Dart) owns `cc.lxy.meteor.UnifiedPush` and exports `org.unifiedpush.Connector2` at `/org/unifiedpush/Connector`; pushes are dropped there, as sync shows the event. While it does not run, the session bus starts `meteor-unifiedpush` (`native/unifiedpush-helper`) for the call, from the Flatpak's exported `cc.lxy.meteor.UnifiedPush.service`, like the notification service extension of iOS and macOS:
  - It takes the name, gives it back at once and handles every call that came before the answer to `ReleaseName`, then ends: no process stays and nothing waits on a clock. The app asks for the name with `REPLACE_EXISTING` and the helper allows replacement, so one call reaches one process.
  - A push is read with `meteor_matrix::notify::parse_gateway_push` (the same code as Android's background handler) and resolved with `notify::fetch` without waiting for a key: a crypto store reader, no lease, keys the push lacks go to the app through `notify/wanted_keys.rs`. Such a push shows as an encrypted message.
  - It shows what the app's push handler would show, with the app's translations built in (`wording.rs` reads `lib/l10n/*.arb`): mentions-only, push rules, and a generic notification when resolving fails. In the Flatpak it goes through the notification portal, one per room, whose click activates the app's `open-notification` action (see [system integration](system-integration.md#notifications-shown-while-meteor-did-not-run)); outside it, to `org.freedesktop.Notifications`, whose clicks need the process that showed them.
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
