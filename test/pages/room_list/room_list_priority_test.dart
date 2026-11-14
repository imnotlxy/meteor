import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';

Map<String, Object?> _room(
  String name, {
  bool isPinned = false,
  bool isLowPriority = false,
  bool isDirect = false,
  bool isInvited = false,
  int unread = 0,
  List<String> folders = const [],
}) => {
  'id': '!${name.toLowerCase()}:localhost',
  'name': name,
  'isInvited': isInvited,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': isPinned,
  'isLowPriority': isLowPriority,
  'isDirect': isDirect,
  'isSpace': false,
  'activeMembersCount': isDirect ? 2 : 3,
  'joinedMembersCount': isDirect ? 2 : 3,
  'unreadCount': unread,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': <String>[],
  'folders': folders,
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

/// The rooms all have the same last activity, so the list keeps them in this
/// order within each section: only the priority moves them.
final _initialRooms = [
  _room('Quiet', isLowPriority: true, unread: 1, folders: ['Work']),
  _room('General', unread: 2, folders: ['Work']),
  _room('Alice', isDirect: true),
  _room('Starred', isPinned: true, folders: ['Work']),
  _room('Guests', isInvited: true),
];

/// Checks the room list's priority sections and the filters added with low
/// priority: pinned, low priority, rooms and invites, also together with each
/// other and with a folder.
void main() {
  late FakeNative native;

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
    native = FakeNative(
      rooms: _initialRooms,
      responses: {'space_list': <Object>[]},
    );
    MeteorNative.instanceForTesting = native;
    tester.view.physicalSize = const Size(500, 900);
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
          home: NotificationCoordinatorScope(
            coordinator: NotificationCoordinator(
              settings: settings,
              taps: NotificationTapRouter(),
            ),
            child: const RoomListPage(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  List<String> listed(WidgetTester tester) => [
    for (final tile in tester.widgetList<RoomTile>(find.byType(RoomTile)))
      tile.room.name,
  ];

  Future<void> toggleFilter(WidgetTester tester, RoomListFilter filter) async {
    final chip = find.byKey(ValueKey(filter));
    await tester.ensureVisible(chip);
    await tester.pumpAndSettle();
    await tester.tap(chip);
    await tester.pumpAndSettle();
  }

  Future<void> toggleFolder(WidgetTester tester, String name) async {
    final chip = find.byKey(ValueKey(('folder', name)));
    await tester.ensureVisible(chip);
    await tester.pumpAndSettle();
    await tester.tap(chip);
    await tester.pumpAndSettle();
  }

  bool isSelected(WidgetTester tester, RoomListFilter filter) =>
      tester.widget<FilterChip>(find.byKey(ValueKey(filter))).selected;

  testWidgets('invites and pinned rooms lead, low priority rooms trail', (
    tester,
  ) async {
    await pumpPage(tester);

    expect(listed(tester), ['Guests', 'Starred', 'General', 'Alice', 'Quiet']);
  });

  testWidgets('a priority changed on another device moves the room', (
    tester,
  ) async {
    await pumpPage(tester);

    native.emitRoom(_room('General', unread: 2, isLowPriority: true));
    await tester.pumpAndSettle();
    expect(listed(tester), ['Guests', 'Starred', 'Alice', 'Quiet', 'General']);

    native.emitRoom(_room('Quiet', unread: 1, isPinned: true));
    await tester.pumpAndSettle();
    expect(listed(tester), ['Guests', 'Quiet', 'Starred', 'Alice', 'General']);
  });

  testWidgets('each new filter shows its rooms', (tester) async {
    await pumpPage(tester);
    final expected = {
      RoomListFilter.pinned: ['Starred'],
      RoomListFilter.lowPriority: ['Quiet'],
      RoomListFilter.rooms: ['Starred', 'General', 'Quiet'],
      RoomListFilter.invites: ['Guests'],
    };

    for (final MapEntry(key: filter, value: rooms) in expected.entries) {
      await toggleFilter(tester, filter);
      expect(listed(tester), rooms, reason: '$filter');
      await toggleFilter(tester, filter);
    }
    expect(listed(tester), hasLength(_initialRooms.length));
  });

  testWidgets('filters combine, and picking one lets go of those it rules '
      'out', (tester) async {
    await pumpPage(tester);

    await toggleFilter(tester, RoomListFilter.unread);
    await toggleFilter(tester, RoomListFilter.lowPriority);
    expect(listed(tester), ['Quiet']);

    await toggleFilter(tester, RoomListFilter.pinned);
    expect(isSelected(tester, RoomListFilter.lowPriority), isFalse);
    expect(isSelected(tester, RoomListFilter.unread), isTrue);
    expect(find.text('No chats match these filters'), findsOneWidget);

    await toggleFilter(tester, RoomListFilter.rooms);
    await toggleFilter(tester, RoomListFilter.invites);
    expect(isSelected(tester, RoomListFilter.unread), isFalse);
    expect(isSelected(tester, RoomListFilter.pinned), isFalse);
    expect(isSelected(tester, RoomListFilter.rooms), isFalse);
    expect(listed(tester), ['Guests']);

    await toggleFilter(tester, RoomListFilter.direct);
    expect(isSelected(tester, RoomListFilter.invites), isFalse);
    expect(listed(tester), ['Alice']);
  });

  testWidgets('a folder narrows the filters further, except invites', (
    tester,
  ) async {
    await pumpPage(tester);

    await toggleFolder(tester, 'Work');
    expect(listed(tester), ['Starred', 'General', 'Quiet']);
    await toggleFilter(tester, RoomListFilter.unread);
    expect(listed(tester), ['General', 'Quiet']);

    await toggleFilter(tester, RoomListFilter.invites);
    expect(listed(tester), ['Guests']);

    await toggleFolder(tester, 'Work');
    expect(isSelected(tester, RoomListFilter.invites), isFalse);
    expect(listed(tester), ['Starred', 'General', 'Quiet']);
  });

  testWidgets('a single empty filter says what it found none of', (
    tester,
  ) async {
    await pumpPage(tester);
    native.emitRoom(_room('Quiet', unread: 1));
    await tester.pumpAndSettle();

    await toggleFilter(tester, RoomListFilter.lowPriority);

    expect(find.text('No low priority chats'), findsOneWidget);
  });

  testWidgets('the invites chip counts the invites', (tester) async {
    await pumpPage(tester);

    final chip = tester.widget<FilterChip>(
      find.byKey(const ValueKey(RoomListFilter.invites)),
    );
    expect((chip.label as Text).data, 'Invites 1');
  });
}
