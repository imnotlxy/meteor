import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/services/push/push_notification_content.dart';

/// Keeps the Swift decoding in the iOS/macOS Notification Service Extensions
/// in line with `PushNotificationData` (`native/meteor-dto/src/push.rs`). The
/// Swift code cannot be built here, so its coding keys are read from source
/// and compared with the golden JSON the Rust DTO is tested against.
const _goldenPath =
    'native/meteor-dto/src/fixtures/push_notification_data.json';
const _sharedSwiftPath =
    'darwin/NotificationService/ResolvedNotification.swift';
const _platformSwiftPaths = [
  'ios/NotificationService/NotificationService.swift',
  'macos/NotificationService/NotificationService.swift',
];

/// Body of `struct`/`enum` [name], up to its matching closing brace.
String _declarationBody(String source, String declaration) {
  final start = source.indexOf(RegExp('$declaration\\b[^{]*\\{'));
  expect(start, isNot(-1), reason: '$declaration not found');
  final open = source.indexOf('{', start);
  var depth = 0;
  for (var i = open; i < source.length; i++) {
    if (source[i] == '{') {
      depth++;
    } else if (source[i] == '}') {
      depth--;
      if (depth == 0) {
        return source.substring(open + 1, i);
      }
    }
  }
  fail('$declaration is not closed');
}

/// Raw values of `case name = "value"` lines.
Map<String, String> _rawValues(String enumBody) => {
  for (final match in RegExp(
    r'^\s*case (\w+) = "(\w+)"$',
    multiLine: true,
  ).allMatches(enumBody))
    match[1]!: match[2]!,
};

/// A Swift `Decodable` struct: JSON key of each stored property, and whether
/// the property may be nil.
class _SwiftStruct {
  _SwiftStruct(String source, String name) {
    final body = _declarationBody(source, 'struct $name');
    final keys = _rawValues(_declarationBody(body, 'enum CodingKeys'));
    final properties = {
      for (final match in RegExp(
        r'^  let (\w+): [\w.]+(\?)?$',
        multiLine: true,
      ).allMatches(body))
        match[1]!: match[2] != null,
    };
    expect(
      keys.keys.toSet(),
      properties.keys.toSet(),
      reason: '$name: every stored property needs a coding key',
    );
    optionalByKey = {
      for (final MapEntry(key: property, value: key) in keys.entries)
        key: properties[property]!,
    };
  }

  late final Map<String, bool> optionalByKey;
}

void main() {
  final golden = (jsonDecode(File(_goldenPath).readAsStringSync()) as List)
      .cast<JsonMap>();
  final previews = [
    for (final notification in golden)
      if (notification['preview'] case final JsonMap preview) preview,
  ];
  final swift = File(_sharedSwiftPath).readAsStringSync();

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

  test('Swift reads only keys Rust writes, non-null where required', () {
    final notification = _SwiftStruct(swift, 'ResolvedNotification');
    for (final json in golden) {
      for (final MapEntry(:key, value: optional)
          in notification.optionalByKey.entries) {
        expect(json.containsKey(key), isTrue, reason: 'missing "$key"');
        if (!optional) {
          expect(json[key], isNotNull, reason: '"$key" must not be null');
        }
      }
    }

    final preview = _SwiftStruct(swift, 'NotificationPreview');
    for (final MapEntry(:key, value: optional)
        in preview.optionalByKey.entries) {
      expect(
        previews.any((json) => json.containsKey(key)),
        isTrue,
        reason: 'no preview has "$key"',
      );
      if (!optional) {
        for (final json in previews) {
          expect(json[key], isNotNull, reason: '"$key" must not be null');
        }
      }
    }
  });

  test('Swift statuses match the Rust status values', () {
    final statuses = _rawValues(_declarationBody(swift, 'enum Status'));
    expect(
      statuses.values.toSet(),
      golden.map((json) => json['status']).toSet(),
    );
  });

  test('Swift words every preview type Rust writes', () {
    final textBody = _declarationBody(
      _declarationBody(swift, 'struct NotificationPreview'),
      'var text',
    );
    final handled = {
      for (final caseLine in RegExp(
        r'^\s*case ("\w+"(?:, "\w+")*):$',
        multiLine: true,
      ).allMatches(textBody))
        for (final literal in RegExp(r'"(\w+)"').allMatches(caseLine[1]!))
          literal[1]!,
    };
    expect(handled, previews.map((json) => json['type']).toSet());
  });

  test('the platform extensions decode nothing themselves', () {
    for (final path in _platformSwiftPaths) {
      final source = File(path).readAsStringSync();
      expect(source, isNot(contains('Decodable')), reason: path);
      expect(source, isNot(contains('CodingKey')), reason: path);
    }
  });
}
