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

import '../../support/fake_timeline.dart';

const _roomId = '!details:localhost';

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

const _detailsHtml =
    '<details><summary>Release notes</summary>'
    '<p>Hidden line one</p><p>Hidden line two</p><p>Hidden line three</p>'
    '</details>';

ChatMessage _message(String id, {String? body, String? formattedBody}) =>
    ChatMessage(
      id: id,
      eventId: '\$$id',
      senderId: '@erin:localhost',
      senderName: 'Erin',
      body: body ?? 'Message $id',
      formattedBody: formattedBody,
      timestamp: DateTime(2026, 1, 1, 10),
    );

ChatMessage _details(String id) => _message(
  id,
  body: 'Release notes\nHidden line one',
  formattedBody: _detailsHtml,
);

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

void main() {
  late Directory dataDir;

  setUp(() async {
    MeteorNative.instanceForTesting = _QuietNative();
    dataDir = await Directory.systemTemp.createTemp('meteor_details_test');
  });
  tearDown(() async {
    clearChatRoomCaches();
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  Future<void> openRoom(WidgetTester tester, List<ChatMessage> messages) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(messages: messages);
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

  Finder richText(String text) => find.text(text, findRichText: true);

  Future<void> rightClick(WidgetTester tester, Finder finder) async {
    await tester.tap(
      finder,
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('right-clicking a summary opens the message menu', (
    tester,
  ) async {
    await openRoom(tester, [_details('target')]);

    await rightClick(tester, richText('Release notes'));

    expect(find.text('More'), findsOneWidget);
    expect(
      find.textContaining('Hidden line one', findRichText: true),
      findsNothing,
    );
  }, variant: _desktop);

  testWidgets('right-clicking expanded details opens the message menu', (
    tester,
  ) async {
    await openRoom(tester, [_details('target')]);
    await tester.tap(richText('Release notes'));
    await tester.pump(const Duration(seconds: 1));

    await rightClick(
      tester,
      find.textContaining('Hidden line two', findRichText: true),
    );

    expect(find.text('More'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('expanding details above the middle keeps the summary in place '
      'and pushes the newer messages down', (tester) async {
    await openRoom(tester, [
      for (var index = 0; index < 30; index++) _message('older$index'),
      _details('target'),
      for (var index = 0; index < 30; index++) _message('newer$index'),
    ]);
    final viewportHeight = tester.view.physicalSize.height;
    bool summaryInUpperPart() =>
        richText('Release notes').evaluate().isNotEmpty &&
        tester.getTopLeft(richText('Release notes')).dy > 80;
    for (var drags = 0; drags < 60 && !summaryInUpperPart(); drags++) {
      await tester.dragFrom(
        Offset(600, viewportHeight / 2),
        const Offset(0, 60),
      );
      await tester.pump(const Duration(seconds: 1));
    }
    final summaryTop = tester.getTopLeft(richText('Release notes')).dy;
    expect(summaryTop, lessThan(viewportHeight * 0.3));
    final newerTop = tester
        .getTopLeft(find.textContaining('Message newer0', findRichText: true))
        .dy;

    await tester.tap(richText('Release notes'));
    await tester.pump(const Duration(seconds: 1));

    expect(tester.getTopLeft(richText('Release notes')).dy, summaryTop);
    expect(
      tester
          .getTopLeft(
            find.textContaining('Hidden line three', findRichText: true),
          )
          .dy,
      greaterThan(summaryTop),
    );
    expect(
      tester
          .getTopLeft(find.textContaining('Message newer0', findRichText: true))
          .dy,
      greaterThan(newerTop),
    );
  }, variant: _desktop);
}
