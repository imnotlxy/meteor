import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!direct:localhost';

const _moreMembers = ['cat', 'dan', 'eve', 'fay'];

Map<String, Object?> _memberJson(String userId, String name) => {
  'userId': userId,
  'displayName': name,
  'avatarUrl': null,
  'membership': 'joined',
  'role': 'user',
  'isCurrentUser': false,
  'powerLevel': 0,
  'canKick': false,
  'canBan': false,
  'canUnban': false,
  'canChangePowerLevel': false,
  'verification': 'unknown',
};

List<ChatMessage> _messages(List<ChatReadReceipt> receiptsOnLatest) => [
  ChatMessage(
    id: 'm1',
    eventId: r'$m1',
    senderId: '@me:localhost',
    senderName: 'me',
    body: 'first',
    timestamp: DateTime(2026, 10, 30, 9),
    isMe: true,
  ),
  ChatMessage(
    id: 'm2',
    eventId: r'$m2',
    senderId: '@me:localhost',
    senderName: 'me',
    body: 'second',
    timestamp: DateTime(2026, 10, 30, 10),
    isMe: true,
    readReceipts: receiptsOnLatest,
  ),
];

Future<void> _openRoom(
  WidgetTester tester, {
  required int joinedMembersCount,
  required List<ChatReadReceipt> receipts,
  Locale locale = const Locale('en'),
}) async {
  MeteorNative.instanceForTesting = FakeNative(
    responses: {
      ...chatRoomResponses,
      'room_members': {
        'members': [
          _memberJson('@ann:localhost', 'Ann'),
          if (joinedMembersCount > 2) _memberJson('@bob:localhost', 'Bob'),
          for (final name in _moreMembers.take(
            math.max(0, joinedMembersCount - 3),
          ))
            _memberJson('@$name:localhost', name),
        ],
        'canChangePowerLevels': false,
        'maxGrantablePowerLevel': 0,
        'defaultPowerLevel': 0,
        'canNotifyRoom': false,
      },
    },
  );
  addTearDown(() {
    clearChatRoomCaches();
    MeteorNative.instanceForTesting = null;
  });
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        locale: locale,
        theme: ThemeData(platform: TargetPlatform.linux),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: ChatRoomPage(
          roomId: _roomId,
          roomName: 'Ann',
          joinedMembersCount: joinedMembersCount,
          timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
              FakeTimeline(messages: _messages(receipts)),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// [find.byTooltip] finds a tooltip left out of semantics only if it is
/// Flutter's own `Tooltip`, not the `material_ui` one the app uses.
Finder _tooltip(String message) => find.byWidgetPredicate(
  (widget) => widget is Tooltip && widget.message == message,
  description: 'tooltip "$message"',
);

void main() {
  final now = DateTime.now();
  final todayAt = DateTime(now.year, now.month, now.day, 0, 5);

  testWidgets('a direct chat tells when the other member read the message', (
    tester,
  ) async {
    await _openRoom(
      tester,
      joinedMembersCount: 2,
      receipts: [ChatReadReceipt(userId: '@ann:localhost', timestamp: todayAt)],
    );

    expect(_tooltip('Read at 00:05'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.label == 'Read at 00:05. Show reader.',
      ),
      findsOneWidget,
    );

    await tester.tap(_tooltip('Read at 00:05'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('Read at 00:05'),
      ),
      findsOneWidget,
    );
    expect(find.text('Ann'), findsWidgets);
  });

  testWidgets('readers past the avatars are counted in readable text', (
    tester,
  ) async {
    await _openRoom(
      tester,
      joinedMembersCount: 7,
      receipts: [
        for (final name in ['ann', 'bob', ..._moreMembers])
          ChatReadReceipt(userId: '@$name:localhost'),
      ],
    );

    final count = tester.widget<Text>(find.text('+3'));
    final labelSmall = Theme.of(tester.element(find.text('+3'))).textTheme;
    expect(count.style?.fontSize, labelSmall.labelSmall?.fontSize);
  });

  testWidgets('a receipt without a time reads plain "Read"', (tester) async {
    await _openRoom(
      tester,
      joinedMembersCount: 2,
      receipts: const [ChatReadReceipt(userId: '@ann:localhost')],
    );

    expect(_tooltip('Read'), findsOneWidget);
    expect(find.textContaining('Read at'), findsNothing);
  });

  testWidgets('the read time is in Chinese for a Chinese locale', (
    tester,
  ) async {
    await _openRoom(
      tester,
      joinedMembersCount: 2,
      receipts: [ChatReadReceipt(userId: '@ann:localhost', timestamp: todayAt)],
      locale: const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );

    expect(_tooltip('已读于 00:05'), findsOneWidget);
  });

  testWidgets('group chats keep naming the readers without a time', (
    tester,
  ) async {
    await _openRoom(
      tester,
      joinedMembersCount: 3,
      receipts: [ChatReadReceipt(userId: '@ann:localhost', timestamp: todayAt)],
    );

    expect(_tooltip('Ann'), findsOneWidget);
    expect(find.textContaining('Read at'), findsNothing);

    await tester.tap(_tooltip('Ann'));
    await tester.pumpAndSettle();
    expect(find.text('Read by 1'), findsOneWidget);
  });

  group('formatReadReceiptTime', () {
    final l10n = lookupAppLocalizations(const Locale('en'));
    final now = DateTime(2026, 11, 3, 15);

    test('shows only the time for today', () {
      expect(
        formatReadReceiptTime(DateTime(2026, 11, 3, 12, 3), now, l10n),
        '12:03',
      );
    });

    test('names yesterday', () {
      expect(
        formatReadReceiptTime(DateTime(2026, 11, 2, 23, 59), now, l10n),
        'Yesterday 23:59',
      );
    });

    test('adds the day earlier this year and the year before that', () {
      expect(
        formatReadReceiptTime(DateTime(2026, 3, 14, 8, 30), now, l10n),
        'Mar 14 08:30',
      );
      expect(
        formatReadReceiptTime(DateTime(2025, 12, 31, 8, 30), now, l10n),
        'Dec 31, 2025 08:30',
      );
    });

    test('formats the day in Chinese', () {
      final zh = lookupAppLocalizations(
        const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
      );
      expect(
        readReceiptStatus(DateTime(2026, 3, 14, 8, 30), now, zh),
        '已读于 3月14日 08:30',
      );
      expect(readReceiptStatus(null, now, zh), '已读');
    });
  });
}
