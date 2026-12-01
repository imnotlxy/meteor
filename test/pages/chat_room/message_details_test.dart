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
import '../../support/message_documents.dart';

const _roomId = '!details:localhost';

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
  readHtmlWithoutDocuments();
  late Directory dataDir;

  setUp(() async {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
    dataDir = await Directory.systemTemp.createTemp('meteor_details_test');
  });
  tearDown(() async {
    clearChatRoomCaches();
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  Future<void> openRoom(
    WidgetTester tester,
    List<ChatMessage> messages, {
    bool reducedMotion = false,
  }) async {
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
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(disableAnimations: reducedMotion),
              child: ChatRoomPage(
                roomId: _roomId,
                roomName: 'Room',
                timelineFactory: (
                  roomId, {
                  threadRootEventId,
                  focusedEventId,
                }) => timeline,
              ),
            ),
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
    await tester.pump();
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
    await tester.pump();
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

  /// Opens a room with details between older and newer messages, scrolled
  /// so the summary is in the upper part of the list, and returns where the
  /// summary is.
  Future<double> openAtDetails(
    WidgetTester tester, {
    bool reducedMotion = false,
  }) async {
    await openRoom(tester, [
      for (var index = 0; index < 30; index++) _message('older$index'),
      _details('target'),
      for (var index = 0; index < 30; index++) _message('newer$index'),
    ], reducedMotion: reducedMotion);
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
    return tester.getTopLeft(richText('Release notes')).dy;
  }

  double newerTop(WidgetTester tester) => tester
      .getTopLeft(find.textContaining('Message newer0', findRichText: true))
      .dy;

  /// How opaque the body of the details is.
  double bodyOpacity(WidgetTester tester) => tester
      .widget<FadeTransition>(
        find
            .ancestor(
              of: find.textContaining('Hidden line one', findRichText: true),
              matching: find.byType(FadeTransition),
            )
            .first,
      )
      .opacity
      .value;

  testWidgets('details open over a short step, fading in, with the summary '
      'held where it is on every frame', (tester) async {
    final summaryTop = await openAtDetails(tester);
    final newerBefore = newerTop(tester);

    await tester.tap(richText('Release notes'));
    await tester.pump();
    var newerLast = newerTop(tester);
    for (var frame = 0; frame < 3; frame++) {
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.getTopLeft(richText('Release notes')).dy, summaryTop);
      expect(bodyOpacity(tester), inExclusiveRange(0, 1));
      expect(newerTop(tester), greaterThan(newerLast));
      newerLast = newerTop(tester);
    }
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 1));
    expect(bodyOpacity(tester), 1);
    expect(tester.getTopLeft(richText('Release notes')).dy, summaryTop);
    final newerOpen = newerTop(tester);
    expect(newerOpen, greaterThan(newerBefore));

    await tester.tap(richText('Release notes'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 75));
    expect(tester.getTopLeft(richText('Release notes')).dy, summaryTop);
    expect(bodyOpacity(tester), inExclusiveRange(0, 1));
    expect(newerTop(tester), inExclusiveRange(newerBefore, newerOpen));
    await tester.pump(const Duration(milliseconds: 75));
    await tester.pump(const Duration(milliseconds: 1));
    expect(
      find.textContaining('Hidden line one', findRichText: true),
      findsNothing,
    );
    expect(tester.getTopLeft(richText('Release notes')).dy, summaryTop);
    expect(newerTop(tester), newerBefore);
  }, variant: _desktop);

  testWidgets('details open and close at once under reduced motion', (
    tester,
  ) async {
    final summaryTop = await openAtDetails(tester, reducedMotion: true);
    final newerBefore = newerTop(tester);

    await tester.tap(richText('Release notes'));
    await tester.pump();
    expect(bodyOpacity(tester), 1);
    expect(tester.getTopLeft(richText('Release notes')).dy, summaryTop);
    expect(newerTop(tester), greaterThan(newerBefore));

    await tester.tap(richText('Release notes'));
    await tester.pump();
    expect(
      find.textContaining('Hidden line one', findRichText: true),
      findsNothing,
    );
    expect(newerTop(tester), newerBefore);
  }, variant: _desktop);
}
