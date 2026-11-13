import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';

import '../../support/silent_native.dart';

final _yesterday = DateTime.now().subtract(const Duration(days: 1));

ChatMessage _threadRoot({
  bool isMe = false,
  int replyCount = 5,
  ThreadEventPreview? latestReply,
}) => ChatMessage(
  id: 'root',
  eventId: r'$root',
  senderId: isMe ? '@me:localhost' : '@dana:localhost',
  senderName: isMe ? 'Me' : 'Dana',
  isMe: isMe,
  body: 'Thread root',
  timestamp: DateTime(2026, 1, 1, 10),
  threadSummary: ChatThreadSummary(
    replyCount: replyCount,
    latestReply:
        latestReply ??
        ThreadEventPreview(
          eventId: r'$reply',
          senderId: '@carol:localhost',
          senderName: 'carol',
          preview: const MessagePreview.text('a reply'),
          timestamp: _yesterday,
        ),
  ),
);

final _pill = find.byType(ThreadSummaryPill);

final _bubble = find
    .ancestor(
      of: find.textContaining('Thread root', findRichText: true),
      matching: find.byWidgetPredicate(
        (widget) => widget is Container && widget.decoration is BoxDecoration,
      ),
    )
    .first;

void main() {
  useSilentNative();

  late List<String> opened;

  setUp(() => opened = []);

  Future<void> pumpList(
    WidgetTester tester,
    ChatMessage message, {
    double chatFontScale = 1,
    TextScaler textScaler = TextScaler.noScaling,
    ThemeData? theme,
  }) async {
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    final selection = MessageSelectionController();
    addTearDown(selection.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: textScaler),
          child: child!,
        ),
        home: Scaffold(
          body: messageListForTesting(
            messages: [message],
            scrollController: scrollController,
            selection: selection,
            onOpenThread: opened.add,
            chatFontScale: chatFontScale,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('sits under the bubble of someone else, on its start side', (
    tester,
  ) async {
    await pumpList(tester, _threadRoot());

    final bubble = tester.getRect(_bubble);
    final pill = tester.getRect(_pill);
    expect(pill.left, bubble.left);
    expect(pill.top, bubble.bottom + ThreadSummaryPill.topGap);
  });

  testWidgets('sits under an own bubble, on its end side', (tester) async {
    await pumpList(tester, _threadRoot(isMe: true));

    final bubble = tester.getRect(_bubble);
    final pill = tester.getRect(_pill);
    expect(pill.right, bubble.right);
    expect(pill.top, bubble.bottom + ThreadSummaryPill.topGap);
  });

  testWidgets('is no wider than it needs to be', (tester) async {
    await pumpList(tester, _threadRoot());

    expect(
      tester.getSize(_pill).width,
      lessThan(tester.getSize(find.byType(MessageList)).width / 2),
    );
  });

  testWidgets('shows the reply count and when the latest reply came', (
    tester,
  ) async {
    await pumpList(tester, _threadRoot());

    expect(
      find.descendant(of: _pill, matching: find.text('5 replies')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: _pill, matching: find.text('Yesterday')),
      findsOneWidget,
    );
  });

  testWidgets('takes its colours from the colour scheme', (tester) async {
    final theme = ThemeData(colorSchemeSeed: Colors.teal);
    await pumpList(tester, _threadRoot(), theme: theme);

    final material = tester.widget<Material>(
      find.descendant(of: _pill, matching: find.byType(Material)).first,
    );
    expect(material.color, theme.colorScheme.secondaryContainer);
    final count = tester.widget<Text>(
      find.descendant(of: _pill, matching: find.text('5 replies')),
    );
    expect(count.style?.color, theme.colorScheme.onSecondaryContainer);
  });

  testWidgets('scales with the chat font size', (tester) async {
    await pumpList(tester, _threadRoot());
    final normal = tester.getSize(_pill);
    await tester.pumpWidget(const SizedBox());
    await pumpList(tester, _threadRoot(), chatFontScale: 1.5);
    final large = tester.getSize(_pill);

    expect(large.height, closeTo(normal.height * 1.5, 0.01));
    expect(large.width, greaterThan(normal.width * 1.4));
  });

  testWidgets('opens the thread when tapped', (tester) async {
    await pumpList(tester, _threadRoot());

    await tester.tap(_pill);
    await tester.pumpAndSettle();

    expect(opened, [r'$root']);
  });

  testWidgets('is announced as a button that opens the thread', (tester) async {
    final semantics = tester.ensureSemantics();
    await pumpList(tester, _threadRoot());

    final node = tester.getSemantics(_pill);
    expect(node.label, 'Open thread, 5 replies');
    expect(node.flagsCollection.isButton, isTrue);
    tester.semantics.tap(find.semantics.byLabel('Open thread, 5 replies'));
    await tester.pumpAndSettle();

    expect(opened, [r'$root']);
    semantics.dispose();
  });

  for (final (chatFontScale, textScale) in [
    (1.0, 1.0),
    (1.5, 1.0),
    (1.0, 0.8),
  ]) {
    testWidgets('the history estimate matches its height at chat font size '
        '$chatFontScale and text scale $textScale', (tester) async {
      await pumpList(
        tester,
        _threadRoot(),
        chatFontScale: chatFontScale,
        textScaler: TextScaler.linear(textScale),
      );

      final estimate = estimateThreadSummaryExtentForTesting(
        tester.element(find.byType(MessageList)),
        _threadRoot(),
        maxBubbleWidth: 400,
        chatFontScale: chatFontScale,
      );
      expect(
        estimate,
        closeTo(tester.getSize(_pill).height + ThreadSummaryPill.topGap, 0.1),
      );
    });
  }

  testWidgets('keeps its height while the latest reply is unknown', (
    tester,
  ) async {
    // Small enough for the avatar to be taller than the reply count.
    const textScaler = TextScaler.linear(0.8);
    await pumpList(tester, _threadRoot(), textScaler: textScaler);
    final withReply = tester.getSize(_pill).height;
    await tester.pumpWidget(const SizedBox());
    await pumpList(
      tester,
      textScaler: textScaler,
      ChatMessage(
        id: 'root',
        eventId: r'$root',
        senderId: '@dana:localhost',
        senderName: 'Dana',
        body: 'Thread root',
        timestamp: DateTime(2026, 1, 1, 10),
        threadSummary: const ChatThreadSummary(replyCount: 5),
      ),
    );

    expect(find.text('Yesterday'), findsNothing);
    expect(tester.getSize(_pill).height, withReply);
  });
  testWidgets('keeps the reply count readable on a narrow, enlarged screen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await pumpList(
      tester,
      _threadRoot(
        replyCount: 12345,
        latestReply: ThreadEventPreview(
          eventId: r'$reply',
          senderId: '@carol:localhost',
          senderName: 'carol',
          preview: const MessagePreview.text('a reply'),
          timestamp: DateTime(2020, 12, 31),
        ),
      ),
      chatFontScale: 1.35,
      textScaler: const TextScaler.linear(2),
    );

    expect(tester.takeException(), isNull);
    final count = find.descendant(
      of: _pill,
      matching: find.textContaining('replies'),
    );
    expect(tester.getSize(count).width, greaterThan(0));
  });
}
