import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/widgets/anchored_overlay_layout.dart';
import 'package:meteor/widgets/message_image_preview.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/media_previews.dart';
import '../../support/message_documents.dart';

const _roomId = '!secondary:localhost';

const _twoBlocks = '<p>First</p><table><tr><td>Cell</td></tr></table>';

ChatMessage _message({
  String body = '',
  String? formattedBody,
  String? imageSource,
}) => ChatMessage(
  id: 'target',
  eventId: r'$target',
  senderId: '@erin:localhost',
  senderName: 'Erin',
  body: body,
  formattedBody: formattedBody,
  content: imageSource == null
      ? TextContent.text
      : ImageContent(ChatImage(source: imageSource, width: 200, height: 150)),
  timestamp: DateTime(2026, 1, 1, 10),
);

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

void main() {
  readHtmlWithoutDocuments();
  showMediaPreviews();
  late Directory dataDir;

  setUp(() async {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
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
  }, variant: TargetPlatformVariant.all());

  testWidgets('a stylus long press on selectable text opens the message menu', (
    tester,
  ) async {
    await openRoom(tester, _message(body: 'Hold me'));

    final stylus = await tester.startGesture(
      tester.getCenter(find.textContaining('Hold me')),
      kind: PointerDeviceKind.stylus,
    );
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 1));
    await stylus.up();
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('More'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('a long press on an image caption opens the message menu', (
    tester,
  ) async {
    await openRoom(
      tester,
      _message(body: 'Holiday photo', imageSource: 'mxc://localhost/photo'),
    );

    await tester.longPress(find.textContaining('Holiday photo'));
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('More'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('a long press between the blocks of a message opens its menu', (
    tester,
  ) async {
    await openRoom(
      tester,
      _message(body: 'First\n\nCell', formattedBody: _twoBlocks),
    );
    final gap = tester.getBottomLeft(find.textContaining('First'));

    await tester.longPressAt(gap + const Offset(0, 2));
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('More'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('a right click anywhere on a message opens the menu of a long '
      'press', (tester) async {
    await openRoom(tester, _message(body: 'One menu for both ways in'));
    final text = find.textContaining('One menu');
    final overlay = find.byType(AnchoredOverlayLayout);
    final rowText = find.text('More');

    ({Rect menu, Rect pill, Size row}) shownMenu() => (
      menu: tester.getRect(
        find.ancestor(of: rowText, matching: find.byType(Material)).first,
      ),
      pill: tester.getRect(
        find
            .descendant(
              of: overlay,
              matching: find.byWidgetPredicate(
                (widget) => widget is Material && widget.shape is StadiumBorder,
              ),
            )
            .first,
      ),
      row: tester.getSize(
        find.ancestor(of: rowText, matching: find.byType(InkWell)).first,
      ),
    );

    await tester.longPress(text);
    await tester.pump(const Duration(seconds: 1));
    final dim = ScrimColors.of(tester.element(overlay)).dim;
    expect(tester.renderObject(overlay), paints..path(color: dim));
    final longPressed = shownMenu();

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(overlay, findsNothing);

    await tester.tapAt(
      tester.getBottomRight(text) - const Offset(2, 2),
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(tester.renderObject(overlay), paints..path(color: dim));
    expect(shownMenu(), longPressed);
  });
}
