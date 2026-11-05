import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';

const _body = 'The quick brown fox jumps over the lazy dog';

/// Enough of these pass the reply threshold; a single big move would not,
/// since a drag drops the event that takes it past its slop.
const _swipeStep = Offset(-8, 0);
const _swipeSteps = 15;

/// Past the 1px slop of a horizontal drag but within the 2px of the
/// selection's pan, as the first event of a slow drag is.
const _firstSlowStep = Offset(-1.5, 0);

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);
final _phone = TargetPlatformVariant.only(TargetPlatform.android);

ChatMessage _message() => ChatMessage(
  id: 'target',
  eventId: r'$target',
  senderId: '@erin:localhost',
  senderName: 'Erin',
  body: _body,
  timestamp: DateTime(2026, 1, 1, 10),
);

void main() {
  late Directory dataDir;
  // Composer drafts outlive the page, so a reply left by one test would show
  // up in the next one opening the same room.
  var openedRooms = 0;

  setUp(() async {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
    dataDir = await Directory.systemTemp.createTemp('meteor_swipe_test');
  });
  tearDown(() async {
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  final messageText = find.textContaining(_body, findRichText: true).first;
  final replyBanner = find.text('Replying to Erin');

  Future<void> openRoom(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(messages: [_message()]);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: '!swipe${openedRooms++}:localhost',
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                timeline,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> drag(
    WidgetTester tester,
    Offset from, {
    required PointerDeviceKind kind,
  }) async {
    final gesture = await tester.startGesture(from, kind: kind);
    await gesture.moveBy(_firstSlowStep);
    await tester.pump();
    for (var step = 0; step < _swipeSteps; step++) {
      await gesture.moveBy(_swipeStep);
      await tester.pump();
    }
    await gesture.up();
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> trackpadSwipe(WidgetTester tester, Offset at) async {
    final gesture = await tester.createGesture(
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomStart(at);
    await tester.pump();
    for (var step = 1; step <= _swipeSteps; step++) {
      await gesture.panZoomUpdate(at, pan: _swipeStep * step.toDouble());
      await tester.pump();
    }
    await gesture.panZoomEnd();
    await tester.pump(const Duration(seconds: 1));
  }

  /// Replies through the message's menu, which quotes what is selected.
  Future<String> quoteOfMenuReply(WidgetTester tester) async {
    await tester.tap(
      messageText,
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Reply'));
    await tester.pump(const Duration(seconds: 1));
    expect(replyBanner, findsOneWidget);
    return tester.widget<TextField>(find.byType(TextField)).controller!.text;
  }

  testWidgets('dragging the mouse over message text selects it', (
    tester,
  ) async {
    await openRoom(tester);

    await drag(
      tester,
      tester.getCenter(messageText),
      kind: PointerDeviceKind.mouse,
    );

    expect(replyBanner, findsNothing);
    final quote = (await quoteOfMenuReply(tester)).trim();
    expect(quote, isNotEmpty);
    expect(_body, contains(quote));
  }, variant: _desktop);

  testWidgets('dragging the mouse beside message text does not reply', (
    tester,
  ) async {
    await openRoom(tester);

    await drag(
      tester,
      tester.getTopRight(messageText) + const Offset(40, 0),
      kind: PointerDeviceKind.mouse,
    );

    expect(replyBanner, findsNothing);
  }, variant: _desktop);

  testWidgets('swiping a finger over a message replies on a phone', (
    tester,
  ) async {
    await openRoom(tester);

    await drag(
      tester,
      tester.getCenter(messageText),
      kind: PointerDeviceKind.touch,
    );

    expect(replyBanner, findsOneWidget);
  }, variant: _phone);

  testWidgets('swiping a finger beside message text replies on a desktop', (
    tester,
  ) async {
    await openRoom(tester);

    await drag(
      tester,
      tester.getTopRight(messageText) + const Offset(40, 0),
      kind: PointerDeviceKind.touch,
    );

    expect(replyBanner, findsOneWidget);
  }, variant: _desktop);

  testWidgets('swiping two fingers on a trackpad replies without selecting', (
    tester,
  ) async {
    await openRoom(tester);

    await trackpadSwipe(tester, tester.getCenter(messageText));

    expect(replyBanner, findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );
  }, variant: _desktop);
}
