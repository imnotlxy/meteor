import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/global_search_page.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

Map<String, Object?> _room(
  String name, {
  List<String> aliases = const [],
  String? successorId,
  String? predecessorId,
  bool isOutdatedVersion = false,
}) => {
  'id': '!${name.toLowerCase()}:localhost',
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': isOutdatedVersion,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': aliases,
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
  if (successorId != null) 'successor': {'roomId': successorId},
  if (predecessorId != null)
    'predecessor': {
      'roomId': predecessorId,
      'via': ['localhost'],
    },
};

Map<String, Object?> _found(String roomId, String eventId, String body) => {
  'roomId': roomId,
  'message': {
    'id': eventId,
    'eventId': eventId,
    'content': {'kind': 'text'},
    'senderId': '@bob:localhost',
    'senderName': 'Bob',
    'body': body,
    'timestampMillis': 0,
    'isMe': false,
    'isHighlighted': false,
    'canDelete': false,
    'canEdit': false,
    'canForward': false,
    'isPinned': false,
    'canPin': false,
    'canReact': false,
    'isEdited': false,
    'reactions': <Object>[],
    'readReceipts': <Object>[],
  },
};

/// The way from the room search bar to the messages of all rooms and on to
/// the room of a result, against a fake native layer.
void main() {
  late FakeNative native;
  late List<({String roomId, String? focusedEventId})> openedTimelines;

  setUp(() {
    native = FakeNative(
      responses: {
        ...chatRoomResponses,
        'space_list': <Object>[],
        'global_message_search': {
          'results': [
            _found('!design:localhost', r'$plan', 'the comet plan'),
            _found('!general:localhost', r'$seen', 'a comet was seen'),
          ],
          'cursor': null,
          'searchedStoredMessages': false,
          'skippedEncryptedRooms': false,
          'restarted': false,
        },
      },
    );
    final rooms = [_room('General'), _room('Design')];
    native.roomSource = () => rooms;
    MeteorNative.instanceForTesting = native;
    openedTimelines = [];
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester, {double width = 500}) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => AppShortcuts(child: child!),
          home: NotificationCoordinatorScope(
            coordinator: NotificationCoordinator(
              settings: settings,
              taps: NotificationTapRouter(),
            ),
            child: RoomListPage(
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) {
                openedTimelines.add((
                  roomId: roomId,
                  focusedEventId: focusedEventId,
                ));
                return FakeTimeline(focusedEventId: focusedEventId);
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> searchRooms(WidgetTester tester, String query) async {
    await tester.enterText(find.byType(TextField), query);
    await tester.pumpAndSettle(const Duration(milliseconds: 400));
  }

  final entry = find.text('Search messages for “comet”');

  testWidgets('the room list offers no message search without a query', (
    tester,
  ) async {
    await pumpPage(tester);

    expect(find.textContaining('Search messages for'), findsNothing);
    expect(native.commandNames, isNot(contains('global_message_search')));
  });

  testWidgets('a query no room matches still leads to the messages', (
    tester,
  ) async {
    await pumpPage(tester);
    await searchRooms(tester, 'comet');

    expect(find.text('No rooms match “comet”'), findsOneWidget);
    expect(entry, findsOneWidget);
    // Filtering the rooms is not yet a search of the messages.
    expect(native.commandNames, isNot(contains('global_message_search')));
  });

  for (final width in [500.0, 1200.0]) {
    testWidgets('a result opens its room at the message, at width $width', (
      tester,
    ) async {
      await pumpPage(tester, width: width);
      await searchRooms(tester, 'comet');
      await tester.tap(entry);
      await tester.pumpAndSettle();

      expect(native.argsOf('global_message_search').single, {
        'query': 'comet',
        'filter': {'senderIds': <String>[], 'kinds': <String>[]},
        'limit': 25,
        'useServerSearch': true,
        'cursor': null,
      });
      final results = find.byType(GlobalSearchPage);
      expect(
        find.descendant(of: results, matching: find.text('Design')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: results, matching: find.text('General')),
        findsOneWidget,
      );

      await tester.tap(
        find.textContaining('the comet plan', findRichText: true),
      );
      await tester.pumpAndSettle();

      expect(find.byType(GlobalSearchPage), findsNothing);
      expect(
        tester
            .widgetList<ChatRoomPage>(find.byType(ChatRoomPage))
            .map((page) => page.roomId),
        ['!design:localhost'],
      );
      expect(
        openedTimelines,
        contains((roomId: '!design:localhost', focusedEventId: r'$plan')),
      );
    });
  }

  for (final width in [500.0, 1200.0]) {
    testWidgets('the button of the top bar opens an empty search, '
        'at width $width', (tester) async {
      await pumpPage(tester, width: width);

      await tester.tap(find.byTooltip('Search all messages'));
      await tester.pumpAndSettle();

      final page = find.byType(GlobalSearchPage);
      expect(page, findsOneWidget);
      expect(
        find.descendant(
          of: page,
          matching: find.text(
            'Type a keyword to search the messages of all your rooms',
          ),
        ),
        findsOneWidget,
      );
      expect(native.commandNames, isNot(contains('global_message_search')));

      await tester.enterText(
        find.descendant(of: page, matching: find.byType(TextField)),
        'comet',
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 400));
      expect(
        find.textContaining('the comet plan', findRichText: true),
        findsOneWidget,
      );
    });
  }

  testWidgets('Ctrl+Shift+F opens the search of all messages, and only once', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await pumpPage(tester, width: 1200);

    Future<void> pressShortcut() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    await pressShortcut();
    expect(find.byType(GlobalSearchPage), findsOneWidget);

    await pressShortcut();
    await tester.tap(find.byTooltip('Search all messages'));
    await tester.pumpAndSettle();
    expect(find.byType(GlobalSearchPage), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(GlobalSearchPage), findsNothing);
    await pressShortcut();
    expect(find.byType(GlobalSearchPage), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });
}
