import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/message_image_preview.dart';

import '../../support/fake_timeline.dart';

const _roomId = '!secondary:localhost';

/// Answers what the chat room page asks for when it opens.
class _QuietNative extends MeteorNative {
  _QuietNative() : super.forTesting();

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'knock_requests' => jsonEncode({
          'roomId': args['roomId'],
          'requests': <Object>[],
        }),
        'own_membership' => jsonEncode({
          'roomId': args['roomId'],
          'membership': 'joined',
        }),
        'pinned_messages' => jsonEncode({
          'roomId': args['roomId'],
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'room_identity_warnings' => jsonEncode({
          'roomId': args['roomId'],
          'warnings': <Object>[],
        }),
        'typing_users' => jsonEncode({
          'roomId': args['roomId'],
          'users': <Object>[],
        }),
        _ => null,
      },
      bytes: null,
    );
  }
}

ChatMessage _message({String body = '', String? imageSource}) => ChatMessage(
  id: 'target',
  eventId: r'$target',
  senderId: '@erin:localhost',
  senderName: 'Erin',
  body: body,
  imageSource: imageSource,
  imageWidth: imageSource == null ? null : 200,
  imageHeight: imageSource == null ? null : 150,
  timestamp: DateTime(2026, 1, 1, 10),
);

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

void main() {
  late Directory dataDir;

  setUp(() async {
    MeteorNative.instanceForTesting = _QuietNative();
    dataDir = await Directory.systemTemp.createTemp('meteor_secondary_test');
  });
  tearDown(() async {
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  Future<void> openRoom(WidgetTester tester, ChatMessage message) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(messages: [message]);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                timeline,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> rightClick(WidgetTester tester, Finder finder) async {
    await tester.tap(
      finder,
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('right-clicking selectable message text opens the message menu', (
    tester,
  ) async {
    await openRoom(tester, _message(body: 'See https://example.org'));

    await rightClick(tester, find.textContaining('See https://example.org'));

    expect(find.text('More'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('right-clicking an image caption opens the message menu', (
    tester,
  ) async {
    await openRoom(
      tester,
      _message(body: 'Holiday photo', imageSource: 'mxc://localhost/photo'),
    );

    await rightClick(tester, find.textContaining('Holiday photo'));

    expect(find.text('More'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('right-clicking an image opens the message menu', (tester) async {
    await openRoom(tester, _message(imageSource: 'mxc://localhost/photo'));

    await rightClick(tester, find.byType(MessageImagePreview));

    expect(find.text('More'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('long-pressing message text still opens the message menu', (
    tester,
  ) async {
    await openRoom(tester, _message(body: 'Hold me'));

    await tester.longPress(find.textContaining('Hold me'));
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('More'), findsOneWidget);
  });
}
