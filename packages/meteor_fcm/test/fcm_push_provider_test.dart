import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_fcm/meteor_fcm.dart';
import 'package:meteor_push/meteor_push.dart';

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
  Future<void> openFromNotification(
    String roomId, {
    Map<String, Object?> extra = const {},
  }) async {
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      messagingChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('Messaging#onMessageOpenedApp', {
          'messageId': 'opened',
          'data': {'room_id': roomId, 'event_id': r'$event', ...extra},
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

      expect((await provider.takeLaunchPush())?.roomId, '!launch:localhost');
    },
  );

  test('the launch push keeps the account its pusher names', () async {
    initialMessage = {
      'messageId': 'launch',
      'data': {
        'room_id': '!launch:localhost',
        'event_id': r'$event',
        'devices': '[{"data":{"default_payload":{"meteor_account":"other"}}}]',
      },
    };
    final provider = FcmPushProvider();
    addTearDown(provider.stop);

    final push = await provider.takeLaunchPush();

    expect(push?.accountId, 'other');
    expect(push?.eventId, r'$event');
  });

  test('a push tapped while running keeps its account', () async {
    final provider = FcmPushProvider();
    addTearDown(provider.stop);
    final opened = <PushMessage>[];
    provider.openedPushes.listen(opened.add);
    await provider.start();

    await openFromNotification(
      '!tapped:localhost',
      extra: {'meteor_account': 'other'},
    );

    expect(opened.map((push) => (push.accountId, push.roomId)), [
      ('other', '!tapped:localhost'),
    ]);
  });

  test(
    'a launch tap delivered after the initial message was read is still opened',
    () async {
      final provider = FcmPushProvider();
      addTearDown(provider.stop);
      final opened = <String>[];
      provider.openedPushes.listen((push) => opened.add(push.roomId));

      expect(await provider.takeLaunchPush(), isNull);
      await openFromNotification('!late:localhost');

      expect(opened, ['!late:localhost']);
    },
  );

  test('taps without a room are ignored', () async {
    final provider = FcmPushProvider();
    addTearDown(provider.stop);
    final opened = <PushMessage>[];
    provider.openedPushes.listen(opened.add);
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
