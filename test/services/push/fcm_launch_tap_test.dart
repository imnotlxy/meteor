import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/services/push/disabled_push_provider.dart';
import 'package:meteor/services/push/fcm_push_provider.dart';
import 'package:meteor/services/push/push_manager.dart';
import 'package:meteor/services/push/push_provider.dart';

/// Real FCM tap plumbing without registering a pusher.
class _FcmWithoutPusher extends FcmPushProvider {
  @override
  Future<PushEndpoint?> currentEndpoint() async => null;
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const messagingChannel = MethodChannel(
    'plugins.flutter.io/firebase_messaging',
  );

  late Directory dataDir;
  late AppSettingsController settings;
  late List<String> openedRoomIds;
  late PushManager manager;

  setUpAll(() async {
    setupFirebaseCoreMocks();
    await Firebase.initializeApp();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(messagingChannel, (
      call,
    ) async {
      return switch (call.method) {
        'Messaging#requestPermission' => {'authorizationStatus': 1},
        'Messaging#setAutoInitEnabled' => {
          'isAutoInitEnabled': (call.arguments as Map)['enabled'],
        },
        _ => null,
      };
    });
  });

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('meteor_fcm_test');
    settings = AppSettingsController(dataDir: dataDir.path);
    await settings.setPushProviderKind(PushProviderKind.fcm);
    openedRoomIds = [];
    manager = PushManager.forTesting(
      settings: settings,
      dataDir: dataDir.path,
      createProvider: (kind) => switch (kind) {
        PushProviderKind.fcm => _FcmWithoutPusher(),
        PushProviderKind.disabled => DisabledPushProvider(),
      },
    )..onOpenRoom = openedRoomIds.add;
    await manager.start();
    await pumpEventQueue();
  });

  tearDown(() async {
    manager.dispose();
    settings.dispose();
    await dataDir.delete(recursive: true);
  });

  /// On Apple platforms a launch response arriving after `getInitialMessage`
  /// was read is delivered as `onMessageOpenedApp` instead.
  Future<void> openFromNotification(String roomId) async {
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      messagingChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('Messaging#onMessageOpenedApp', {
          'messageId': 'launch',
          'data': {'room_id': roomId, 'event_id': r'$event'},
        }),
      ),
      (_) {},
    );
    await pumpEventQueue();
  }

  group('a launch tap delivered after the initial message was read', () {
    test('opens the room once the restored session is authenticated', () async {
      await openFromNotification('!launch:localhost');

      manager.setAuthenticated(true);
      await pumpEventQueue();

      expect(openedRoomIds, ['!launch:localhost']);
    });

    test('is dropped when the session could not be restored', () async {
      await openFromNotification('!launch:localhost');

      manager.setAuthenticated(false);
      await pumpEventQueue();
      manager.setAuthenticated(true);
      await pumpEventQueue();

      expect(openedRoomIds, isEmpty);
    });

    test('is dropped when it arrives after restore failed', () async {
      manager.setAuthenticated(false);
      await pumpEventQueue();
      await openFromNotification('!launch:localhost');

      manager.setAuthenticated(true);
      await pumpEventQueue();

      expect(openedRoomIds, isEmpty);
    });
  });

  test('taps open rooms in a session signed in after logout', () async {
    manager.setAuthenticated(true);
    await pumpEventQueue();
    manager.setAuthenticated(false);
    await pumpEventQueue();
    manager.setAuthenticated(true);
    await pumpEventQueue();

    await openFromNotification('!room:localhost');

    expect(openedRoomIds, ['!room:localhost']);
  });
}
