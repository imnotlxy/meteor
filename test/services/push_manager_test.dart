import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/push/push_manager.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/services/push/push_registration_store.dart';

/// Stands in for Rust, holding `delete_pusher` until [deletePusher] completes,
/// like a homeserver whose pusher endpoint keeps failing and being retried.
class _StuckPusherNative extends MeteorNative {
  _StuckPusherNative() : super.forTesting();

  final Completer<void> deletePusher = Completer<void>();

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    if (name == 'delete_pusher') {
      await deletePusher.future;
    }
    return NativeCommandResult(ok: true, error: null, json: null, bytes: null);
  }
}

void main() {
  test(
    'a pusher removal that outlives the logout leaves the next session alone',
    () async {
      final native = _StuckPusherNative();
      MeteorNative.instanceForTesting = native;
      addTearDown(() => MeteorNative.instanceForTesting = null);
      final dataDir = await Directory.systemTemp.createTemp('push-manager');
      addTearDown(() => dataDir.delete(recursive: true));
      final store = PushRegistrationStore(dataDir: dataDir.path);
      PushRegistration registration(String pushkey) => PushRegistration(
        providerId: PushProviderKind.disabled.id,
        endpoint: PushEndpoint(
          pushkey: pushkey,
          appId: 'cc.lxy.meteor',
          gatewayUrl: 'https://push.example.org/_matrix/push/v1/notify',
        ),
      );
      await store.save(registration('first-account'));
      final settings = AppSettingsController(dataDir: dataDir.path);
      addTearDown(settings.dispose);
      final manager = PushManager(
        settings: settings,
        taps: NotificationTapRouter(),
        dataDir: dataDir.path,
      );
      addTearDown(manager.dispose);
      await manager.start();
      manager.setAuthenticated(true);

      unawaited(manager.removePusherBeforeLogout());
      await pumpEventQueue();
      await manager.discardRegistrationAfterLogout().timeout(
        const Duration(seconds: 1),
      );
      await store.save(registration('next-account'));

      native.deletePusher.complete();
      await pumpEventQueue();

      expect((await store.load())?.endpoint.pushkey, 'next-account');
    },
  );
}
