import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/services/emoji_preferences.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/unicode/emoji_catalog.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/media_previews.dart';
import '../../support/test_settings.dart';

const _added = 'HapticFeedbackType.lightImpact';
const _removed = 'HapticFeedbackType.selectionClick';

const _ownThumbsUp = ChatMessageReaction(key: '👍', count: 1, isMe: true);

ChatMessage _message({
  String body = 'hello',
  String? eventId = r'$event0',
  MessageContent content = TextContent.text,
  bool canReact = true,
  List<ChatMessageReaction> reactions = const [],
  ChatMessageSendState? sendState,
  String? transactionId,
}) => ChatMessage(
  id: 'id0',
  eventId: eventId,
  senderId: '@bob:localhost',
  senderName: 'bob',
  body: body,
  content: content,
  timestamp: DateTime(2026, 11, 8),
  canReact: canReact,
  reactions: reactions,
  sendState: sendState,
  transactionId: transactionId,
);

ChatMessage _poll() => _message(
  body: 'Lunch?',
  content: const PollContent(
    ChatPoll(
      question: 'Lunch?',
      answers: [
        ChatPollAnswer(id: 'noodles', text: 'noodles', voteCount: 0),
        ChatPollAnswer(id: 'rice', text: 'rice', voteCount: 0),
      ],
      totalVotes: 0,
    ),
  ),
);

class _Browser extends UrlLauncherPlatform {
  final opened = <String>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    opened.add(url);
    return true;
  }
}

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);
final _mac = TargetPlatformVariant.only(TargetPlatform.macOS);

/// What is left of a second tap that came to nothing must not meet a later
/// pointer that happens to carry the same number.
const _reusedPointer = 7;

const _trackpadChannel = MethodChannel('cc.lxy.meteor/trackpad');

final _tapCounters = find.byWidgetPredicate(
  (widget) =>
      widget is RawGestureDetector &&
      widget.gestures.keys.any((type) => '$type' == '_CountedTapRecognizer'),
);

void main() {
  showMediaPreviews();
  late FakeNative native;
  late AppSettingsController settings;
  late List<Object?> haptics;
  late List<String> trackpadHaptics;

  setUp(() {
    haptics = [];
    trackpadHaptics = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_trackpadChannel, (call) async {
          trackpadHaptics.add(call.method);
          return null;
        });
    EmojiPreferences.instance.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'HapticFeedback.vibrate') {
            haptics.add(call.arguments);
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_trackpadChannel, null);
    MeteorNative.instanceForTesting = null;
    EmojiPreferences.instance.clear();
  });

  Future<void> openRoom(
    WidgetTester tester,
    ChatMessage message, {
    Future<void> Function(AppSettingsController settings)? configure,
  }) async {
    native = FakeNative(
      responses: {...chatRoomResponses, 'toggle_reaction': true},
    );
    MeteorNative.instanceForTesting = native;
    final timeline = FakeTimeline(messages: [message]);
    tester.view.physicalSize = const Size(600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    settings = createTestSettings();
    addTearDown(settings.dispose);
    if (configure != null) {
      await tester.runAsync(() => configure(settings));
    }
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ChatRoomPage(
            roomId: '!doubletap:localhost',
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                timeline,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> turnOff(AppSettingsController settings) =>
      settings.setDoubleTapReactionEnabled(false);

  Future<void> doubleTapAt(
    WidgetTester tester,
    Offset position, {
    Duration between = const Duration(milliseconds: 80),
    Offset secondTapOffset = Offset.zero,
    PointerDeviceKind kind = PointerDeviceKind.touch,
  }) async {
    await tester.tapAt(position, kind: kind);
    await tester.pump(between);
    await tester.tapAt(position + secondTapOffset, kind: kind);
    await tester.pumpAndSettle();
  }

  Future<void> doubleTap(WidgetTester tester, Finder finder) =>
      doubleTapAt(tester, tester.getCenter(finder));

  List<String?> toggledKeys() => [
    for (final args in native.argsOf('toggle_reaction')) args['key'] as String?,
  ];

  testWidgets('a double tap reacts with a thumbs up', (tester) async {
    await openRoom(tester, _message());

    await doubleTap(tester, find.textContaining('hello'));

    expect(toggledKeys(), ['👍']);
    expect(native.argsOf('toggle_reaction').single['eventId'], r'$event0');
    expect(haptics, [_added]);
  });

  testWidgets('the thumbs up takes the skin tone of the settings', (
    tester,
  ) async {
    await openRoom(
      tester,
      _message(),
      configure: (settings) => settings.setEmojiSkinTone(EmojiSkinTone.medium),
    );

    await doubleTap(tester, find.textContaining('hello'));

    expect(toggledKeys(), ['👍🏽']);
  });

  testWidgets('a double tap reacts with the emoji chosen in the settings', (
    tester,
  ) async {
    await openRoom(
      tester,
      _message(),
      configure: (settings) => settings.setDoubleTapReactionEmoji('🎉'),
    );

    await doubleTap(tester, find.textContaining('hello'));

    expect(toggledKeys(), ['🎉']);
  });

  testWidgets('a double tap does nothing once it is turned off', (
    tester,
  ) async {
    await openRoom(tester, _message(), configure: turnOff);

    await doubleTap(tester, find.textContaining('hello'));

    expect(toggledKeys(), isEmpty);
    expect(haptics, isEmpty);
  });

  testWidgets('a double tap takes the own reaction back', (tester) async {
    await openRoom(tester, _message(reactions: const [_ownThumbsUp]));

    await doubleTap(tester, find.textContaining('hello'));

    expect(toggledKeys(), ['👍']);
    expect(haptics, [_removed]);
  });

  testWidgets('a double tap sends nothing where the user may not react', (
    tester,
  ) async {
    await openRoom(tester, _message(canReact: false));

    await doubleTap(tester, find.textContaining('hello'));

    expect(toggledKeys(), isEmpty);
    expect(haptics, isEmpty);
  });

  testWidgets('the own reaction is taken back even where the user may no '
      'longer react', (tester) async {
    await openRoom(
      tester,
      _message(canReact: false, reactions: const [_ownThumbsUp]),
    );

    await doubleTap(tester, find.textContaining('hello'));

    expect(toggledKeys(), ['👍']);
  });

  testWidgets('a double tap does nothing on a message that waits to be sent', (
    tester,
  ) async {
    await openRoom(
      tester,
      _message(sendState: ChatMessageSendState.waiting, transactionId: 'txn0'),
    );

    await tester.tapAt(tester.getCenter(find.textContaining('hello')));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(tester.getCenter(find.textContaining('hello')));
    await tester.pump();

    expect(toggledKeys(), isEmpty);
  });

  testWidgets('a double tap does nothing on a message without an event yet', (
    tester,
  ) async {
    await openRoom(tester, _message(eventId: null));

    await doubleTap(tester, find.textContaining('hello'));

    expect(toggledKeys(), isEmpty);
  });

  testWidgets('a double tap does nothing on a deleted message', (tester) async {
    await openRoom(
      tester,
      _message(body: '', content: const RedactedContent(ChatRedaction())),
    );

    await doubleTap(tester, find.textContaining('deleted'));

    expect(toggledKeys(), isEmpty);
  });

  testWidgets('two taps too far apart in time are not a double tap', (
    tester,
  ) async {
    await openRoom(tester, _message());

    await doubleTapAt(
      tester,
      tester.getCenter(find.textContaining('hello')),
      between: kDoubleTapTimeout + const Duration(milliseconds: 1),
    );

    expect(toggledKeys(), isEmpty);
  });

  testWidgets('two taps too far apart on the bubble are not a double tap', (
    tester,
  ) async {
    await openRoom(tester, _message(body: 'hello ' * 30));

    final text = tester.getRect(find.textContaining('hello'));
    await doubleTapAt(
      tester,
      text.topLeft + const Offset(4, 4),
      secondTapOffset: const Offset(kDoubleTapSlop + 20, 0),
    );

    expect(toggledKeys(), isEmpty);
  });

  testWidgets('a third tap starts over instead of reacting again', (
    tester,
  ) async {
    await openRoom(tester, _message());
    final position = tester.getCenter(find.textContaining('hello'));

    await doubleTapAt(tester, position);
    await tester.tapAt(position);
    await tester.pumpAndSettle();

    expect(toggledKeys(), ['👍']);
  });

  group('a single tap answers at once with the double tap', () {
    for (final (name, configure) in [('on', null), ('off', turnOff)]) {
      testWidgets('$name: a link opens', (tester) async {
        final browser = _Browser();
        final platformBrowser = UrlLauncherPlatform.instance;
        UrlLauncherPlatform.instance = browser;
        addTearDown(() => UrlLauncherPlatform.instance = platformBrowser);
        await openRoom(
          tester,
          _message(body: 'https://example.org'),
          configure: configure,
        );

        await tester.tap(find.textContaining('example.org'));

        expect(browser.opened, ['https://example.org']);
        await tester.pumpAndSettle(kDoubleTapTimeout);
        expect(toggledKeys(), isEmpty);
      });

      testWidgets('$name: an image opens', (tester) async {
        await openRoom(
          tester,
          _message(
            body: '',
            content: const ImageContent(
              ChatImage(
                source: 'mxc://localhost/photo',
                width: 200,
                height: 150,
              ),
            ),
          ),
          configure: configure,
        );

        await tester.tap(find.byType(MessageImagePreview));
        await tester.pump();

        // The route is offstage for its first frame, for the picture to fly.
        expect(
          find.byType(ImageGalleryPage, skipOffstage: false),
          findsOneWidget,
        );
      });

      testWidgets('$name: a poll takes the vote', (tester) async {
        await openRoom(tester, _poll(), configure: configure);

        await tester.tap(find.text('rice'));

        expect(native.argsOf('toggle_poll_answer').single['answerId'], 'rice');
      });
    }
  });

  testWidgets('tapping an image twice opens it and does not react', (
    tester,
  ) async {
    await openRoom(
      tester,
      _message(
        body: '',
        content: const ImageContent(
          ChatImage(source: 'mxc://localhost/photo', width: 200, height: 150),
        ),
      ),
    );
    final image = tester.getCenter(find.byType(MessageImagePreview));

    await tester.tapAt(image);
    await tester.tapAt(image);
    await tester.pump();
    await tester.pump(kDoubleTapTimeout);

    expect(find.byType(ImageGalleryPage), findsOneWidget);
    expect(toggledKeys(), isEmpty);
  });

  testWidgets('a second tap that a control of the bubble takes leaves the next '
      'single tap alone', (tester) async {
    await openRoom(tester, _poll());
    final question = tester.getCenter(find.text('Lunch?'));
    final option = tester.getCenter(find.text('rice'));
    expect((option - question).distance, lessThan(kDoubleTapSlop));

    await tester.tapAt(question);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(option, pointer: _reusedPointer);
    await tester.pump(kDoubleTapTimeout * 2);
    await tester.tapAt(question, pointer: _reusedPointer);
    await tester.pumpAndSettle();

    expect(native.argsOf('toggle_poll_answer'), hasLength(1));
    expect(toggledKeys(), isEmpty);
  });

  testWidgets('a second tap that turns into a drag leaves the next single tap '
      'alone', (tester) async {
    await openRoom(tester, _message());
    final text = tester.getCenter(find.textContaining('hello'));

    await tester.tapAt(text);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.dragFrom(text, const Offset(0, 60), pointer: _reusedPointer);
    await tester.pump(kDoubleTapTimeout * 2);
    await tester.tapAt(text, pointer: _reusedPointer);
    await tester.pumpAndSettle();

    expect(toggledKeys(), isEmpty);
  });

  testWidgets('a second tap that is cancelled leaves the next single tap '
      'alone', (tester) async {
    await openRoom(tester, _message());
    final text = tester.getCenter(find.textContaining('hello'));

    await tester.tapAt(text);
    await tester.pump(const Duration(milliseconds: 80));
    final gesture = await tester.startGesture(text, pointer: _reusedPointer);
    await gesture.cancel();
    await tester.pump(kDoubleTapTimeout * 2);
    await tester.tapAt(text, pointer: _reusedPointer);
    await tester.pumpAndSettle();

    expect(toggledKeys(), isEmpty);
  });

  testWidgets('a second tap joined by another finger leaves the next single '
      'tap alone', (tester) async {
    await openRoom(tester, _message());
    final text = tester.getCenter(find.textContaining('hello'));

    await tester.tapAt(text);
    await tester.pump(const Duration(milliseconds: 80));
    final first = await tester.startGesture(text);
    final second = await tester.startGesture(text + const Offset(10, 0));
    await second.up();
    await first.up();
    await tester.pump(kDoubleTapTimeout * 2);
    await tester.tapAt(text);
    await tester.pumpAndSettle();

    expect(toggledKeys(), isEmpty);
  });

  group('taps are only counted where the emoji can be toggled:', () {
    const ownParty = ChatMessageReaction(key: '🎉', count: 1, isMe: true);
    final cases = <String, (ChatMessage, Matcher)>{
      'on a message the user may react to': (_message(), findsOneWidget),
      'not where the user may not react': (
        _message(canReact: false),
        findsNothing,
      ),
      'where the own reaction can be taken back': (
        _message(canReact: false, reactions: const [_ownThumbsUp]),
        findsOneWidget,
      ),
      'not for an own reaction with another emoji': (
        _message(canReact: false, reactions: const [ownParty]),
        findsNothing,
      ),
    };
    for (final MapEntry(key: name, value: (message, expected))
        in cases.entries) {
      testWidgets(name, (tester) async {
        await openRoom(tester, message);

        expect(_tapCounters, expected);
      });
    }
  });

  group('the trackpad', () {
    Future<void> doubleClickBesideText(WidgetTester tester) async {
      final text = tester.getRect(find.textContaining('hello world'));
      await doubleTapAt(
        tester,
        text.topLeft - const Offset(7, 5),
        kind: PointerDeviceKind.mouse,
      );
    }

    testWidgets('is felt when a double click reacts', (tester) async {
      await openRoom(tester, _message(body: 'hello world'));

      await doubleClickBesideText(tester);

      expect(toggledKeys(), ['👍']);
      expect(trackpadHaptics, ['playAlignmentHaptic']);
    }, variant: _mac);

    testWidgets('is not felt where the user may not react', (tester) async {
      await openRoom(tester, _message(body: 'hello world', canReact: false));

      await doubleClickBesideText(tester);

      expect(toggledKeys(), isEmpty);
      expect(trackpadHaptics, isEmpty);
    }, variant: _mac);

    testWidgets('is not felt while the reaction is still on its way', (
      tester,
    ) async {
      await openRoom(tester, _message(body: 'hello world'));
      final sent = native.gates['toggle_reaction'] = Completer<void>();
      await doubleClickBesideText(tester);
      expect(trackpadHaptics, hasLength(1));

      await doubleClickBesideText(tester);

      expect(toggledKeys(), ['👍']);
      expect(trackpadHaptics, hasLength(1));
      sent.complete();
      await tester.pumpAndSettle();
    }, variant: _mac);
  });

  testWidgets('double-clicking the text of a message selects the word and '
      'does not react', (tester) async {
    await openRoom(tester, _message(body: 'hello world'));
    final text = tester.getRect(find.textContaining('hello world'));

    await doubleTapAt(
      tester,
      text.centerLeft + const Offset(8, 0),
      kind: PointerDeviceKind.mouse,
    );

    expect(toggledKeys(), isEmpty);
    expect(MessageTextSelection.textIn('id0'), 'hello');
  }, variant: _desktop);

  testWidgets('double-clicking the bubble beside its text reacts', (
    tester,
  ) async {
    await openRoom(tester, _message(body: 'hello world'));
    final text = tester.getRect(find.textContaining('hello world'));

    await doubleTapAt(
      tester,
      text.topLeft - const Offset(7, 5),
      kind: PointerDeviceKind.mouse,
    );

    expect(toggledKeys(), ['👍']);
  }, variant: _desktop);
}
