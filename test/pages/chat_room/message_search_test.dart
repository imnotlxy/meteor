import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/pages/chat_room/message_search.dart';

import '../../support/silent_native.dart';
import '../../support/test_settings.dart';

const _roomId = '!search:test';

ChatMessage _result(int index) => ChatMessage(
  id: '\$result$index',
  senderId: '@alice:test',
  senderName: 'Alice',
  body: 'meteor result $index',
  timestamp: DateTime(2026, 10, 30).subtract(Duration(hours: index)),
);

Future<MessageSearchPage> _searchFullPage({
  required String roomId,
  required String query,
  required MessageSearchFilter filter,
  String? anchorMessageId,
  required int limit,
  required int searchBackwardsLimit,
  bool useServerSearch = false,
  bool useLocalIndex = false,
  String? serverNextBatch,
}) async {
  return MessageSearchPage(
    messages: anchorMessageId == null
        ? [for (var i = 0; i < limit; i++) _result(i)]
        : const [],
    reachedStart: true,
  );
}

bool _isOnScreen(WidgetTester tester, Finder finder) {
  if (finder.evaluate().isEmpty) return false;
  final listRect = tester.getRect(find.byType(ListView));
  final rect = tester.getRect(finder);
  return rect.top >= listRect.top - 0.5 && rect.bottom <= listRect.bottom + 0.5;
}

Finder _resultTile(int index) => find.ancestor(
  of: find.text(
    'meteor result $index',
    findRichText: true,
    skipOffstage: false,
  ),
  matching: find.byType(ListTile, skipOffstage: false),
);

Future<List<ChatMessage?>> _openSearch(
  WidgetTester tester, {
  Future<bool> Function(ChatMessage message)? prepareResult,
  VoidCallback? discardPreparedResult,
}) async {
  tester.view.physicalSize = const Size(800, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  final picked = <ChatMessage?>[];
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => picked.add(
              await Navigator.of(context).push<ChatMessage>(
                MaterialPageRoute(
                  builder: (context) => RoomMessageSearchPage(
                    roomId: _roomId,
                    searchMessages: _searchFullPage,
                    prepareResult: prepareResult,
                    discardPreparedResult: discardPreparedResult,
                  ),
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();

  await tester.enterText(find.byType(TextField), 'meteor');
  await tester.pumpAndSettle(const Duration(milliseconds: 300));
  return picked;
}

void main() {
  useSilentNative();
  testWidgets('the first ↑ reveals the unbuilt last result before Enter', (
    tester,
  ) async {
    final picked = await _openSearch(tester);
    expect(find.text('meteor result 24', findRichText: true), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();

    expect(_isOnScreen(tester, _resultTile(24)), isTrue);
    expect(tester.widget<ListTile>(_resultTile(24)).selected, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(_isOnScreen(tester, _resultTile(23)), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(picked.single?.id, '\$result23');
  });

  Future<void> mouseScrollThenMove(
    WidgetTester tester, {
    required LogicalKeyboardKey firstKey,
    required double scrollDelta,
    required LogicalKeyboardKey key,
    required int expected,
    bool targetBuilt = true,
  }) async {
    final picked = await _openSearch(tester);
    await tester.sendKeyEvent(firstKey);
    await tester.pumpAndSettle();

    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(
      mouse.hover(tester.getCenter(find.byType(ListView))),
    );
    await tester.sendEventToBinding(mouse.scroll(Offset(0, scrollDelta)));
    await tester.pumpAndSettle();
    final target = _resultTile(expected);
    expect(target, targetBuilt ? findsOneWidget : findsNothing);
    expect(_isOnScreen(tester, target), isFalse);

    await tester.sendKeyEvent(key);
    await tester.pumpAndSettle();

    expect(tester.widget<ListTile>(target).selected, isTrue);
    expect(_isOnScreen(tester, target), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(picked.single?.id, '\$result$expected');
  }

  testWidgets(
    '↓ after scrolling the mouse past the highlight scrolls back up to it',
    (tester) => mouseScrollThenMove(
      tester,
      firstKey: LogicalKeyboardKey.arrowDown,
      scrollDelta: 200,
      key: LogicalKeyboardKey.arrowDown,
      expected: 1,
    ),
  );

  testWidgets(
    '↑ after scrolling the mouse past the highlight scrolls back down to it',
    (tester) => mouseScrollThenMove(
      tester,
      firstKey: LogicalKeyboardKey.arrowUp,
      scrollDelta: -200,
      key: LogicalKeyboardKey.arrowUp,
      expected: 23,
    ),
  );

  testWidgets(
    '↓ after scrolling the mouse far past the highlight builds and shows it',
    (tester) => mouseScrollThenMove(
      tester,
      firstKey: LogicalKeyboardKey.arrowDown,
      scrollDelta: 100000,
      key: LogicalKeyboardKey.arrowDown,
      expected: 1,
      targetBuilt: false,
    ),
  );

  group('a result still being prepared', () {
    late Completer<bool> preparation;
    late int discarded;

    Future<List<ChatMessage?>> openAndChooseFirstResult(
      WidgetTester tester,
    ) async {
      preparation = Completer();
      discarded = 0;
      final picked = await _openSearch(
        tester,
        prepareResult: (_) => preparation.future,
        discardPreparedResult: () => discarded++,
      );
      await tester.tap(_resultTile(0));
      await tester.pump();
      return picked;
    }

    testWidgets('is dropped when the query changes meanwhile', (tester) async {
      final picked = await openAndChooseFirstResult(tester);

      await tester.enterText(find.byType(TextField), 'meteor 2');
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      expect(discarded, 1);

      preparation.complete(true);
      await tester.pumpAndSettle();

      expect(find.byType(RoomMessageSearchPage), findsOneWidget);
      expect(picked, isEmpty);
      expect(discarded, 1);

      await tester.tap(_resultTile(1));
      await tester.pumpAndSettle();
      expect(picked.single?.id, '\$result1');
    });

    testWidgets('does not pop a dialog opened meanwhile', (tester) async {
      final picked = await openAndChooseFirstResult(tester);
      final searchContext = tester.element(find.byType(RoomMessageSearchPage));
      final dialogResult = showDialog<Object>(
        context: searchContext,
        builder: (context) => const AlertDialog(content: Text('picker')),
      );
      // The result's progress indicator keeps animating until it is ready.
      await tester.pump(const Duration(seconds: 1));

      preparation.complete(true);
      await tester.pumpAndSettle();

      expect(find.text('picker'), findsOneWidget);
      expect(
        find.byType(RoomMessageSearchPage, skipOffstage: false),
        findsOneWidget,
      );
      expect(picked, isEmpty);
      expect(discarded, 1);

      Navigator.of(searchContext).pop();
      expect(await dialogResult, isNull);
    });

    testWidgets('closes nothing more once the page is closed meanwhile', (
      tester,
    ) async {
      final picked = await openAndChooseFirstResult(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(picked, [null]);

      preparation.complete(true);
      await tester.pumpAndSettle();

      expect(picked, [null]);
      expect(find.text('open'), findsOneWidget);
    });

    testWidgets('closes the page with it once ready', (tester) async {
      final picked = await openAndChooseFirstResult(tester);

      preparation.complete(true);
      await tester.pumpAndSettle();

      expect(picked.single?.id, '\$result0');
      expect(discarded, 0);
    });
  });
}
