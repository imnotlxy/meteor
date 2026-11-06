import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_unread_badge.dart';

void main() {
  Future<void> pumpBadge(WidgetTester tester, RoomSummary room) =>
      tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: RoomUnreadBadge(room: room)),
        ),
      );

  RoomSummary room({
    int unreadCount = 0,
    int unreadMentionsCount = 0,
    bool isMarkedUnread = false,
  }) => RoomSummary(
    id: '!r:localhost',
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
}
