import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_unread_badge.dart';

void main() {
  Future<void> pumpBadge(
    WidgetTester tester,
    RoomSummary room, {
    bool reducedMotion = false,
  }) => tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: reducedMotion),
        child: Scaffold(
          body: Center(child: RoomUnreadBadge(room: room)),
        ),
      ),
    ),
  );

  RoomSummary room({
    String id = '!r:localhost',
    int unreadCount = 0,
    int unreadMentionsCount = 0,
    bool isMarkedUnread = false,
  }) => RoomSummary(
    id: id,
    name: 'Room',
    unreadCount: unreadCount,
    unreadMentionsCount: unreadMentionsCount,
    isMarkedUnread: isMarkedUnread,
  );

  testWidgets('counts up to 99+ on the Material 3 badge', (tester) async {
    await pumpBadge(tester, room(unreadCount: 7));
    expect(find.widgetWithText(Badge, '7'), findsOneWidget);

    await pumpBadge(tester, room(unreadCount: 120));
    expect(find.widgetWithText(Badge, '99+'), findsOneWidget);
  });

  testWidgets('a mention replaces the count', (tester) async {
    await pumpBadge(tester, room(unreadCount: 7, unreadMentionsCount: 1));
    expect(find.widgetWithText(Badge, '@'), findsOneWidget);
  });

  testWidgets('a room only marked as unread gets a dot', (tester) async {
    final marked = room(isMarkedUnread: true);
    await pumpBadge(tester, marked);
    expect(RoomUnreadBadge.isShownFor(marked), isTrue);
    expect(find.byType(Badge), findsOneWidget);
    expect(find.byType(Text), findsNothing);
  });

  testWidgets('a read room shows nothing', (tester) async {
    await pumpBadge(tester, room());
    expect(RoomUnreadBadge.isShownFor(room()), isFalse);
    expect(find.byType(Badge), findsNothing);
  });

  testWidgets('the gap before the badge comes and goes with it', (
    tester,
  ) async {
    Future<void> pumpWithGap(RoomSummary room) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(child: RoomUnreadBadge(room: room, leadingGap: 4)),
        ),
      ),
    );
    await pumpWithGap(room(unreadCount: 2));
    final badgeWidth = tester.getSize(find.byType(Badge)).width;
    expect(tester.getSize(find.byType(RoomUnreadBadge)).width, badgeWidth + 4);

    await pumpWithGap(room());
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(RoomUnreadBadge)).width, 0);
  });

  double opacity(WidgetTester tester) => tester
      .widget<FadeTransition>(
        find.descendant(
          of: find.byType(RoomUnreadBadge),
          matching: find.byType(FadeTransition),
        ),
      )
      .opacity
      .value;

  double scale(WidgetTester tester) => tester
      .widget<ScaleTransition>(
        find.descendant(
          of: find.byType(RoomUnreadBadge),
          matching: find.byType(ScaleTransition),
        ),
      )
      .scale
      .value;

  group('motion', () {
    testWidgets('a badge that shows when the room is built simply shows', (
      tester,
    ) async {
      await pumpBadge(tester, room(unreadCount: 3));
      expect(opacity(tester), 1);
      expect(scale(tester), 1);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('the first unread message grows the badge in from 0.6 over '
        'short3', (tester) async {
      await pumpBadge(tester, room());
      await pumpBadge(tester, room(unreadCount: 1));
      expect(scale(tester), 0.6);
      expect(opacity(tester), 0);

      await tester.pump(Durations.short3 ~/ 2);
      expect(scale(tester), inExclusiveRange(0.6, 1));
      expect(opacity(tester), inExclusiveRange(0.5, 1));

      await tester.pump(Durations.short3 ~/ 2);
      expect(scale(tester), 1);
      expect(opacity(tester), 1);
    });

    testWidgets('reading the room shrinks the badge away over short2 with the '
        'count it had', (tester) async {
      await pumpBadge(tester, room(unreadCount: 4));
      await pumpBadge(tester, room());

      await tester.pump(Durations.short2 ~/ 2);
      expect(find.widgetWithText(Badge, '4'), findsOneWidget);
      expect(scale(tester), inExclusiveRange(0.6, 1));
      expect(opacity(tester), inExclusiveRange(0, 1));

      await tester.pump(Durations.short2 ~/ 2);
      await tester.pump(const Duration(milliseconds: 1));
      expect(find.byType(Badge), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('a changing count only replaces the number', (tester) async {
      await pumpBadge(tester, room(unreadCount: 3));
      for (final count in [4, 30, 120]) {
        await pumpBadge(tester, room(unreadCount: count));
        expect(scale(tester), 1);
        expect(opacity(tester), 1);
        expect(tester.binding.hasScheduledFrame, isFalse);
      }
      await pumpBadge(tester, room(unreadCount: 120, unreadMentionsCount: 1));
      await pumpBadge(tester, room(isMarkedUnread: true));
      expect(scale(tester), 1);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('a sync that brings many messages one after another grows '
        'the badge in once', (tester) async {
      await pumpBadge(tester, room());
      var lastScale = 0.0;
      for (var count = 1; count <= 6; count++) {
        await pumpBadge(tester, room(unreadCount: count * 20));
        expect(scale(tester), greaterThanOrEqualTo(lastScale));
        lastScale = scale(tester);
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump(Durations.short3);
      expect(scale(tester), 1);
      expect(find.widgetWithText(Badge, '99+'), findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('the badge of another room in its place is simply there', (
      tester,
    ) async {
      await pumpBadge(tester, room(id: '!a:localhost'));
      await pumpBadge(tester, room(id: '!b:localhost', unreadCount: 2));
      expect(scale(tester), 1);
      expect(opacity(tester), 1);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('under reduced motion the badge comes and goes at once', (
      tester,
    ) async {
      await pumpBadge(tester, room(), reducedMotion: true);
      await pumpBadge(tester, room(unreadCount: 2), reducedMotion: true);
      expect(scale(tester), 1);
      expect(opacity(tester), 1);
      expect(tester.binding.hasScheduledFrame, isFalse);

      await pumpBadge(tester, room(), reducedMotion: true);
      expect(find.byType(Badge), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  });
}
