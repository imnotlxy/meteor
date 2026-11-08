import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/push/push_notification_content.dart';
import 'package:meteor/services/push/push_ring.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('cc.lxy.meteor/telecom');
  late List<MethodCall> calls;

  setUp(() {
    calls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return call.method == 'ring' ? false : null;
        });
  });

  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  test(
    'a push of a call the process rings already lets go of its hold on it',
    () async {
      await ringFromPush(
        content: PushNotificationContent(
          status: PushNotificationStatus.event,
          roomId: '!dm:x',
          eventId: r'$ring',
          isDirect: true,
          roomName: 'Bob',
          ringing: IncomingCall(
            roomId: '!dm:x',
            eventId: r'$ring',
            caller: '@bob:x',
            kind: IncomingCallKind.ring,
            intent: CallIntent.audio,
            expiresAt: DateTime(2030),
          ),
        ),
        dataDir: '/nowhere',
        accountId: 'second',
        l10n: lookupAppLocalizations(const Locale('en')),
      );

      final rang = calls.singleWhere((call) => call.method == 'ring');
      final released = calls.singleWhere((call) => call.method == 'release');
      expect(calls.indexOf(released), greaterThan(calls.indexOf(rang)));
      final ring = rang.arguments as Map;
      expect(released.arguments, {
        'accountId': 'second',
        'roomId': '!dm:x',
        'eventId': r'$ring',
        'claim': ring['claim'],
      });
      expect(ring['accountId'], 'second');
    },
  );
}
