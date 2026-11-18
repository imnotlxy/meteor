import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!room:localhost';
const _recorderChannel = MethodChannel('com.llfbandit.record/messages');

const _longText =
    'Please send the signed contract and both invoices to the office '
    'before Wednesday so that we can close the quarter on time';
const _mediumText = 'Meet at the station at nine?';

ChatMessage _message(
  String id, {
  String body = '',
  bool isMe = false,
  String? replyTo,
  MessageContent content = TextContent.text,
}) => ChatMessage(
  id: id,
  eventId: '\$$id',
  senderId: isMe ? '@me:localhost' : '@bob:localhost',
  senderName: isMe ? 'Me' : 'Bob',
  body: body,
  isMe: isMe,
  replyToEventId: replyTo == null ? null : '\$$replyTo',
  content: content,
  timestamp: DateTime(2026, 11, 13, 9),
);

final _photo = _message(
  'photo',
  content: const ImageContent(
    ChatImage(
      source: '{"url":"mxc://localhost/photo"}',
      mimeType: 'image/png',
      size: 4096,
      width: 240,
      height: 180,
    ),
  ),
);

/// The width of the bubble's content: the quote is laid out exactly as wide.
double _quoteWidth(WidgetTester tester, String replyId) => tester
    .getSize(
      find.descendant(
        of: find.byKey(ValueKey('selectable-$replyId'), skipOffstage: false),
        matching: find.byType(InkWell),
      ),
    )
    .width;

RenderParagraph _paragraph(WidgetTester tester, Finder finder) =>
    tester.renderObject<RenderParagraph>(
      find.descendant(of: finder, matching: find.byType(RichText)).first,
    );

Finder _inMessage(String id, Finder finder) => find.descendant(
  of: find.byKey(ValueKey('selectable-$id'), skipOffstage: false),
  matching: finder,
);

/// Sender and preview lines of a quote, as wide as they are on one line.
double _quoteTextWidth(WidgetTester tester, String replyId) {
  final quote = _inMessage(replyId, find.byType(InkWell));
  final texts = find.descendant(of: quote, matching: find.byType(RichText));
  return [
    for (final element in texts.evaluate())
      (element.renderObject! as RenderParagraph).getMaxIntrinsicWidth(
        double.infinity,
      ),
  ].reduce((a, b) => a > b ? a : b);
}

bool _quoteIsCut(WidgetTester tester, String replyId) {
  final quote = _inMessage(replyId, find.byType(InkWell));
  return find
      .descendant(of: quote, matching: find.byType(RichText))
      .evaluate()
      .any(
        (element) =>
            (element.renderObject! as RenderParagraph).didExceedMaxLines,
      );
}

/// Accent bar, gap and padding of the quote around its lines.
const _quoteChrome = 10 + 3 + 8 + 10;

void main() {
  setUp(() {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
    // Setting the chat font lets the composer's recorder start for real.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_recorderChannel, (call) async => null);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_recorderChannel, null);
    MeteorNative.instanceForTesting = null;
  });

  Future<AppSettingsController> pumpPage(
    WidgetTester tester,
    List<ChatMessage> messages, {
    TextDirection textDirection = TextDirection.ltr,
  }) async {
    tester.view.physicalSize = const Size(700, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) =>
              Directionality(textDirection: textDirection, child: child!),
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                FakeTimeline(messages: messages),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return settings;
  }

  /// The widest a bubble's content gets: the width a long message wraps at,
  /// though the message itself is only as wide as its longest line.
  double widestContent(WidgetTester tester) => _paragraph(
    tester,
    _inMessage('wide', find.textContaining('Please')),
  ).constraints.maxWidth;

  double bodyWidth(WidgetTester tester, String id, String body) =>
      _paragraph(tester, _inMessage(id, find.textContaining(body))).size.width;

  /// The quote shows in full, and the bubble is as wide as the wider of the
  /// quote and the body.
  void expectFitted(WidgetTester tester, String id, String body) {
    expect(_quoteIsCut(tester, id), isFalse);
    expect(
      _quoteWidth(tester, id),
      math.max(
        bodyWidth(tester, id, body),
        _quoteTextWidth(tester, id) + _quoteChrome,
      ),
    );
    expect(_quoteWidth(tester, id), lessThan(widestContent(tester)));
  }

  for (final isMe in [false, true]) {
    final side = isMe ? 'own' : 'other';
    final widest = _message('wide', body: _longText, isMe: isMe);

    group('$side bubbles', () {
      testWidgets('a short reply to a long message is as wide as the '
          'widest bubble and cuts the quote', (tester) async {
        await pumpPage(tester, [
          _message('long', body: _longText),
          _message('ok', body: 'OK', isMe: isMe, replyTo: 'long'),
          widest,
        ]);

        expect(_quoteWidth(tester, 'ok'), widestContent(tester));
        expect(_quoteIsCut(tester, 'ok'), isTrue);
      });

      testWidgets('a short reply to a shorter message fits the whole quote', (
        tester,
      ) async {
        await pumpPage(tester, [
          _message('medium', body: _mediumText),
          _message('ok', body: 'OK', isMe: isMe, replyTo: 'medium'),
          widest,
        ]);

        expectFitted(tester, 'ok', 'OK');
        expect(
          _quoteWidth(tester, 'ok'),
          greaterThan(bodyWidth(tester, 'ok', 'OK')),
        );
      });

      testWidgets('a long reply to a short message is as wide as its body', (
        tester,
      ) async {
        await pumpPage(tester, [
          _message('short', body: 'Lunch?'),
          _message('long', body: _longText, isMe: isMe, replyTo: 'short'),
          widest,
        ]);

        expect(_quoteIsCut(tester, 'long'), isFalse);
        expect(
          _quoteWidth(tester, 'long'),
          bodyWidth(tester, 'long', 'Please'),
        );
      });

      testWidgets('a reply to a photo fits its short quote', (tester) async {
        await pumpPage(tester, [
          _photo,
          _message('got-it', body: 'Got it', isMe: isMe, replyTo: 'photo'),
          widest,
        ]);

        expectFitted(tester, 'got-it', 'Got it');
        expect(
          _quoteWidth(tester, 'got-it'),
          lessThan(widestContent(tester) / 2),
        );
      });

      testWidgets('a one-character reply to a short message stays narrow', (
        tester,
      ) async {
        await pumpPage(tester, [
          _message('short', body: 'Lunch?'),
          _message('yes', body: '好', isMe: isMe, replyTo: 'short'),
          widest,
        ]);

        expectFitted(tester, 'yes', '好');
        expect(_quoteWidth(tester, 'yes'), lessThan(widestContent(tester) / 2));
      });
    });
  }

  testWidgets('a larger chat font widens the quote with its text', (
    tester,
  ) async {
    final settings = await pumpPage(tester, [
      _message('short', body: 'Lunch at nine?'),
      _message('ok', body: 'OK', isMe: true, replyTo: 'short'),
      _message('wide', body: _longText, isMe: true),
    ]);
    final regular = _quoteWidth(tester, 'ok');

    await tester.runAsync(() => settings.setChatFontScale(1.4));
    await tester.pumpAndSettle();

    expectFitted(tester, 'ok', 'OK');
    expect(_quoteWidth(tester, 'ok'), greaterThan(regular * 1.2));
  });

  testWidgets('a quote adds its own height and the gap below it, as before', (
    tester,
  ) async {
    await pumpPage(tester, [
      _message('plain', body: '好', isMe: true),
      _message('short', body: 'Lunch?'),
      _message('yes', body: '好', isMe: true, replyTo: 'short'),
      _message('long', body: _longText),
      _message('ok', body: '好', isMe: true, replyTo: 'long'),
    ]);

    double rowHeight(String id) => tester
        .getSize(find.byKey(ValueKey('selectable-$id'), skipOffstage: false))
        .height;
    final quoteHeight = tester
        .getSize(_inMessage('yes', find.byType(InkWell)))
        .height;
    expect(rowHeight('yes') - rowHeight('plain'), quoteHeight + 8);
    expect(
      tester.getTopLeft(_inMessage('yes', find.textContaining('好'))).dy -
          tester.getBottomLeft(_inMessage('yes', find.byType(InkWell))).dy,
      8,
    );
    expect(rowHeight('ok'), rowHeight('yes'));
  });

  testWidgets('right to left, the body starts under the quote\'s start', (
    tester,
  ) async {
    await pumpPage(tester, [
      _message('medium', body: _mediumText),
      _message('ok', body: 'OK', replyTo: 'medium'),
    ], textDirection: TextDirection.rtl);

    final quote = _inMessage('ok', find.byType(InkWell));
    final body = _inMessage('ok', find.textContaining('OK'));
    expect(
      tester.getSize(quote).width,
      greaterThan(tester.getSize(body).width),
    );
    expect(tester.getTopRight(body).dx, tester.getTopRight(quote).dx);
  });
}
