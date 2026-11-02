import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_fcm/meteor_fcm.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const messagingChannel = MethodChannel(
    'plugins.flutter.io/firebase_messaging',
  );

  Map<String, Object?>? initialMessage;
  late bool autoInitEnabled;

  setUpAll(() async {
    setupFirebaseCoreMocks();
    await Firebase.initializeApp();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(messagingChannel, (
      call,
    ) async {
      switch (call.method) {
        case 'Messaging#requestPermission':
          return {'authorizationStatus': 1};
        case 'Messaging#setAutoInitEnabled':
          autoInitEnabled = (call.arguments as Map)['enabled'] as bool;
          return {'isAutoInitEnabled': autoInitEnabled};
        case 'Messaging#getInitialMessage':
          return initialMessage;
        case 'Messaging#getToken':
          return {'token': 'fcm-token'};
      }
      return null;
    });
  });

  setUp(() {
    initialMessage = null;
    autoInitEnabled = false;
  });

  /// What the plugin sends when the user taps a notification while the app
  /// runs in the background.
  Future<void> openFromNotification(String roomId) async {
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      messagingChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('Messaging#onMessageOpenedApp', {
          'messageId': 'opened',
          'data': {'room_id': roomId, 'event_id': r'$event'},
        }),
      ),
      (_) {},
    );
    await pumpEventQueue();
  }

  test(
    'the launch room comes from the notification that started the app',
    () async {
      initialMessage = {
        'messageId': 'launch',
        'data': {'room_id': '!launch:localhost', 'event_id': r'$event'},
      };
      final provider = FcmPushProvider();
      addTearDown(provider.stop);

      expect(await provider.takeLaunchRoomId(), '!launch:localhost');
    },
  );

  test(
    'a launch tap delivered after the initial message was read is still opened',
    () async {
      final provider = FcmPushProvider();
      addTearDown(provider.stop);
      final opened = <String>[];
      provider.openedRoomIds.listen(opened.add);

      expect(await provider.takeLaunchRoomId(), isNull);
      await openFromNotification('!late:localhost');

      expect(opened, ['!late:localhost']);
    },
  );

  test('taps without a room are ignored', () async {
    final provider = FcmPushProvider();
    addTearDown(provider.stop);
    final opened = <String>[];
    provider.openedRoomIds.listen(opened.add);
    await provider.start();

    await binding.defaultBinaryMessenger.handlePlatformMessage(
      messagingChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('Messaging#onMessageOpenedApp', {
          'messageId': 'badge',
          'data': {'counts': '{"unread":1}'},
        }),
      ),
      (_) {},
    );
    await pumpEventQueue();

    expect(opened, isEmpty);
  });

  test('the endpoint carries the FCM token to the hedwig gateway', () async {
    final provider = FcmPushProvider();
    addTearDown(provider.stop);

    final endpoint = await provider.currentEndpoint();

    expect(endpoint?.pushkey, 'fcm-token');
    expect(endpoint?.appId, FcmPushProvider.appId);
    expect(endpoint?.gatewayUrl, FcmPushProvider.gatewayUrl);
  });

  test('stopping turns token auto-init off again', () async {
    final provider = FcmPushProvider();
    await provider.start();
    expect(autoInitEnabled, isTrue);

    await provider.stop();

    expect(autoInitEnabled, isFalse);
  });
}
