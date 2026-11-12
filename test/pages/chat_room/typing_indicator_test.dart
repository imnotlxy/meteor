import 'dart:io';

import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_background.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';
import 'package:meteor/services/chat_backgrounds.dart';
import 'package:meteor/widgets/chat_background.dart';
import 'package:meteor/widgets/typing_dots.dart';

import '../../support/silent_native.dart';

const _emptyRowHeight = 46.0;
const _viewWidth = 580.0;

/// Long enough to take two lines beside the dots, but not without them.
final _wrappingNames = [('ab ' * 10).trim(), ('ab ' * 10).trim()];

/// Just past the step the row takes to fade or to change its height.
final _transition = Durations.short4 + const Duration(milliseconds: 10);

List<ChatMessage> _messages(int count) => [
  for (var index = 0; index < count; index++)
    ChatMessage(
      id: 'id$index',
      eventId: '\$event$index',
      senderId: '@dana:localhost',
      senderName: 'Dana',
      body: 'Message $index',
      timestamp: DateTime(2026, 1, 1, 10, index),
    ),
];

void main() {
  useSilentNative();

  late ScrollController scrollController;
  late BuildContext listContext;

  final typingRow = find.byKey(const ValueKey('history-typing'));
  final newestMessage = find.textContaining('Message 0', findRichText: true);

  Future<void> pumpList(
    WidgetTester tester,
    List<String> typingUsers, {
    int messageCount = 1,
    bool disableAnimations = false,
    TextScaler textScaler = TextScaler.noScaling,
    Locale locale = const Locale('en'),
    bool overBackground = false,
  }) async {
    tester.view.physicalSize = const Size(_viewWidth, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        locale: locale,
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: disableAnimations,
              textScaler: textScaler,
            ),
            child: Scaffold(
              body: Builder(
                builder: (context) {
                  listContext = context;
                  final list = messageListForTesting(
                    messages: _messages(messageCount),
                    scrollController: scrollController,
                    selection: _selection,
                    onOpenThread: (_) {},
                    typingUsers: typingUsers,
                  );
                  return overBackground
                      ? ChatBackgroundLayer(roomId: _roomId, child: list)
                      : list;
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  double opacityOfNotice(WidgetTester tester) => tester
      .widget<FadeTransition>(
        find
            .ancestor(
              of: find.byType(TypingDots),
              matching: find.byType(FadeTransition),
            )
            .first,
      )
      .opacity
      .value;

  int runningTickers() => SchedulerBinding.instance.transientCallbackCount;

  setUp(() => scrollController = ScrollController());
  tearDown(() => scrollController.dispose());

  group('the row is as high as estimated', () {
    const contentWidth = _viewWidth - 24;
    final cases = <String, (List<String>, TextScaler)>{
      'with nobody typing': (const [], TextScaler.noScaling),
      'with one person': (const ['alice'], TextScaler.noScaling),
      'with large text': (const ['al'], const TextScaler.linear(2)),
      'with names that wrap': (_wrappingNames, TextScaler.noScaling),
    };
    for (final MapEntry(key: name, value: (users, textScaler))
        in cases.entries) {
      testWidgets(name, (tester) async {
        await pumpList(tester, users, textScaler: textScaler);
        await tester.pump(_transition);
        await tester.pump(_transition);

        expect(
          tester.getSize(typingRow).height,
          // Line heights are rounded when laid out.
          closeTo(
            estimateTypingIndicatorExtentForTesting(
              listContext,
              users,
              contentWidth: contentWidth,
            ),
            0.5,
          ),
        );
      });
    }

    testWidgets('and one line of names needs no more than an empty row', (
      tester,
    ) async {
      await pumpList(tester, const ['alice']);
      expect(tester.getSize(typingRow).height, _emptyRowHeight);
      await pumpList(tester, _wrappingNames);
      await tester.pump(_transition);
      await tester.pump(_transition);
      expect(tester.getSize(typingRow).height, greaterThan(_emptyRowHeight));
    });
  });

  testWidgets('fades in and out without moving the history', (tester) async {
    await pumpList(tester, const []);
    await tester.pump();
    final messageTop = tester.getTopLeft(newestMessage).dy;
    expect(find.byType(TypingDots), findsNothing);

    await pumpList(tester, const ['alice']);
    expect(opacityOfNotice(tester), 0);
    for (var frame = 0; frame < 7; frame++) {
      await tester.pump(const Duration(milliseconds: 30));
      expect(tester.getSize(typingRow).height, _emptyRowHeight);
      expect(tester.getTopLeft(newestMessage).dy, messageTop);
    }
    expect(opacityOfNotice(tester), 1);
    expect(find.text('alice is typing'), findsOneWidget);

    await pumpList(tester, const []);
    await tester.pump(const Duration(milliseconds: 90));
    expect(find.text('alice is typing'), findsOneWidget);
    expect(opacityOfNotice(tester), inExclusiveRange(0, 1));
    expect(tester.getTopLeft(newestMessage).dy, messageTop);

    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byType(TypingDots), findsNothing);
    expect(tester.getSize(typingRow).height, _emptyRowHeight);
    expect(tester.getTopLeft(newestMessage).dy, messageTop);
    expect(runningTickers(), 0);
  });

  testWidgets('names that wrap grow and shrink the row gradually', (
    tester,
  ) async {
    await pumpList(tester, const []);
    await pumpList(tester, _wrappingNames);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    final growing = tester.getSize(typingRow).height;
    await tester.pump(_transition);
    final grown = tester.getSize(typingRow).height;
    expect(grown, greaterThan(_emptyRowHeight));
    expect(growing, inExclusiveRange(_emptyRowHeight, grown));

    await pumpList(tester, const []);
    await tester.pump(const Duration(milliseconds: 190));
    expect(tester.getSize(typingRow).height, grown);
    await tester.pump(const Duration(milliseconds: 20));
    await tester.pump(const Duration(milliseconds: 60));
    expect(
      tester.getSize(typingRow).height,
      inExclusiveRange(_emptyRowHeight, grown),
    );
    await tester.pump(_transition);
    expect(tester.getSize(typingRow).height, _emptyRowHeight);
  });

  testWidgets('with animations disabled it shows still dots at once', (
    tester,
  ) async {
    await pumpList(tester, const [], disableAnimations: true);
    await pumpList(tester, const ['alice'], disableAnimations: true);
    expect(opacityOfNotice(tester), 1);
    expect(find.text('alice is typing'), findsOneWidget);
    expect(runningTickers(), 0);
    expect(tester.binding.hasScheduledFrame, isFalse);

    await pumpList(tester, const [], disableAnimations: true);
    expect(find.byType(TypingDots), findsNothing);
    expect(tester.getSize(typingRow).height, _emptyRowHeight);
    expect(runningTickers(), 0);
  });

  testWidgets('the dots rest while the row is scrolled out of view', (
    tester,
  ) async {
    await pumpList(tester, const ['alice'], messageCount: 60);
    await tester.pump(_transition);
    await tester.pump(_transition);
    expect(runningTickers(), 1);

    final rowHeight = tester.getSize(typingRow).height;
    scrollController.jumpTo(scrollController.offset + rowHeight + 13);
    await tester.pump();
    await tester.pump();
    expect(find.byType(TypingDots), findsOneWidget);
    expect(runningTickers(), 0);
    expect(tester.binding.hasScheduledFrame, isFalse);

    scrollController.jumpTo(scrollController.offset - 2);
    await tester.pump();
    await tester.pump();
    expect(runningTickers(), 1);
  });

  group('the names end without an ellipsis, as the dots stand for it,', () {
    const groups = {
      'one person': ['alice'],
      'two people': ['alice', 'bob'],
      'many people': ['alice', 'bob', 'carol', 'dave'],
    };
    for (final locale in appSupportedLocales) {
      for (final MapEntry(key: name, value: users) in groups.entries) {
        testWidgets('for $name in $locale', (tester) async {
          for (final disableAnimations in [false, true]) {
            await pumpList(
              tester,
              users,
              locale: locale,
              disableAnimations: disableAnimations,
            );
            await tester.pump(_transition);
            final names = tester
                .widget<Text>(
                  find.descendant(of: typingRow, matching: find.byType(Text)),
                )
                .data!;
            expect(names, contains(users.first));
            expect(names.trimRight(), isNot(endsWith('…')));
            expect(names.trimRight(), isNot(endsWith('...')));
            expect(names.trimRight(), isNot(endsWith('.')));
          }
        });
      }
    }
  });

  group('over a background', () {
    late Directory backgrounds;
    final store = ChatBackgroundStore.instance;

    setUp(() async {
      backgrounds = await Directory.systemTemp.createTemp('typing_background');
      await store.reload(directory: () async => backgrounds.path);
      await store.setAccountBackground(
        const PresetChatBackground(ChatBackgroundPreset.primaryToTertiary),
      );
    });
    tearDown(() async {
      store.clear();
      await backgrounds.delete(recursive: true);
    });

    testWidgets('the dots keep a bubble of their own beside the names', (
      tester,
    ) async {
      await pumpList(tester, const ['alice'], overBackground: true);
      await tester.pump(_transition);

      final names = find.text('alice is typing');
      expect(
        find.ancestor(
          of: names,
          matching: find.byType(ChatBackgroundLabelBackdrop),
        ),
        findsOneWidget,
      );
      expect(
        find.ancestor(
          of: find.byType(TypingDots),
          matching: find.byType(ChatBackgroundLabelBackdrop),
        ),
        findsNothing,
      );

      final bubble = find
          .ancestor(
            of: find.byType(TypingDots),
            matching: find.byType(Container),
          )
          .first;
      final decoration =
          tester.widget<Container>(bubble).decoration! as ShapeDecoration;
      expect(
        decoration.color,
        Theme.of(listContext).colorScheme.surfaceContainerHigh,
      );
      final backdropLeft =
          tester.getTopLeft(names).dx -
          ChatBackgroundLabelBackdrop.horizontalReach;
      expect(backdropLeft - tester.getTopRight(bubble).dx, greaterThan(4));
    });
  });

  testWidgets('the dots rest where tickers are off', (tester) async {
    Widget dots({required bool enabled}) => TickerMode(
      enabled: enabled,
      child: const Center(child: TypingDots(color: Color(0xFF000000))),
    );
    await tester.pumpWidget(dots(enabled: true));
    expect(runningTickers(), 1);
    await tester.pumpWidget(dots(enabled: false));
    expect(runningTickers(), 0);
  });

  test('each dot hops after the one before it and then rests', () {
    for (var index = 0; index < TypingDots.dotCount; index++) {
      final start = index * 0.16;
      expect(TypingDots.liftAt(start, index), 0);
      expect(TypingDots.liftAt(start + 0.25, index), closeTo(1, 1e-9));
      expect(TypingDots.liftAt(start + 0.6, index), 0);
    }
    expect(TypingDots.liftAt(0.05, 2), 0);
  });
}

final _selection = MessageSelectionController();
const _roomId = '!room:localhost';
