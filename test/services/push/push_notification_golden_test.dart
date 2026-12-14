import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/services/push/push_notification_content.dart';

/// Keeps the Dart decoding of `PushNotificationData`
/// (`native/meteor-dto/src/push.rs`) in line with the golden JSON the Rust DTO
/// is tested against.
const _goldenPath =
    'native/meteor-dto/src/fixtures/push_notification_data.json';

void main() {
  final golden = (jsonDecode(File(_goldenPath).readAsStringSync()) as List)
      .cast<JsonMap>();
  final previews = [
    for (final notification in golden)
      if (notification['preview'] case final JsonMap preview) preview,
  ];

  test('the golden JSON covers every status and preview type', () {
    expect(
      golden.map((json) => json['status']).toSet(),
      PushNotificationStatus.values.map((status) => status.name).toSet(),
    );
    expect(
      previews.map((json) => json['type']).toSet(),
      MessagePreviewType.values
          .where((type) => type != MessagePreviewType.unknown)
          .map((type) => type.name)
          .toSet(),
    );
  });

  test('Dart decodes every golden notification', () {
    for (final json in golden) {
      final content = PushNotificationContent.fromJson(json);
      expect(content.preview?.type, isNot(MessagePreviewType.unknown));
    }
  });

  test('a notification says whether its key is still to come', () {
    final waiting = golden
        .map(PushNotificationContent.fromJson)
        .where((content) => content.awaitingKey);
    expect(waiting.map((content) => content.preview?.type), [
      MessagePreviewType.encrypted,
    ]);
  });

  test('a notification of a message says when it was sent', () {
    final sent = golden
        .map(PushNotificationContent.fromJson)
        .where((content) => content.senderName == 'Alice')
        .map((content) => content.timestamp?.millisecondsSinceEpoch)
        .toSet();
    expect(sent, {1700000000000});
  });

  test('a notification tells of the call it rings the account into', () {
    final ringing = golden
        .map(PushNotificationContent.fromJson)
        .map((content) => content.ringing)
        .nonNulls
        .single;
    expect(ringing.roomId, '!direct:localhost');
    expect(ringing.eventId, r'$ring');
    expect(ringing.caller, '@alice:localhost');
    expect(ringing.kind, IncomingCallKind.ring);
    expect(ringing.intent, CallIntent.video);
    expect(ringing.expiresAt.millisecondsSinceEpoch, 90000);
  });
}
