import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/notification_coordinator.dart';

Map<String, Object?> _room(
  String name, {
  int unread = 0,
  int mentions = 0,
  bool isDirect = false,
  bool isMarkedUnread = false,
}) => {
  'id': '!${name.toLowerCase()}:localhost',
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isPinned': false,
  'isDirect': isDirect,
  'isSpace': false,
  'activeMembersCount': isDirect ? 2 : 3,
  'unreadCount': unread,
  'unreadMentionsCount': mentions,
  'isMarkedUnread': isMarkedUnread,
  'aliases': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

final _initialRooms = [
  _room('General', unread: 2),
  _room('Design', unread: 1, mentions: 1),
  _room('Alice', isDirect: true),
  _room('Archive'),
];

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();
  final markedUnread = <(String, bool)>[];
  final markedRead = <String>[];
  final _serverRooms = {
    for (final room in _initialRooms) room['id']! as String: room,
  };
  bool failMarks = false;

  /// Like the hub, a mark only completes once sync brought the flag back,
  /// unless a later change already replaced it there.
  bool echoMarks = true;

  /// Holds back marks (not clears) until completed.
  Completer<void>? markGate;

  @override
  Stream<NativeEvent> get events => _events.stream;

  void emitSummary(Map<String, Object?> room) {
    _serverRooms[room['id']! as String] = room;
    _events.add(NativeEvent(name: 'room_summary', payload: room));
  }

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    if (name == 'set_room_marked_unread') {
      final roomId = args['roomId']! as String;
      final unread = args['unread']! as bool;
      markedUnread.add((roomId, unread));
      if (unread) {
        await markGate?.future;
      }
      if (failMarks) {
        return const NativeCommandResult(
          ok: false,
          error: 'account data unavailable',
          json: null,
          bytes: null,
          errorCode: 'network',
        );
      }
      if (echoMarks) {
        emitSummary({..._serverRooms[roomId]!, 'isMarkedUnread': unread});
      }
    }
    if (name == 'mark_room_as_read') {
      markedRead.add(args['roomId']! as String);
    }
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'room_list' => jsonEncode(_initialRooms),
        'space_list' => '[]',
        'pinned_messages' => jsonEncode({
          'roomId': args['roomId'],
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'typing_users' => jsonEncode({
          'roomId': args['roomId'],
          'users': <Object>[],
        }),
        _ => null,
      },
      bytes: null,
    );
  }
}

class _FakeTimeline implements ChatTimelineSource {
  final StreamController<int> _changes = StreamController.broadcast();

  @override
  String? get focusedEventId => null;

  @override
  Stream<int> get changes => _changes.stream;

  @override
  Future<FocusedTimelineOpening> open() async => const FocusedTimelineOpening();

  @override
  Future<bool> loadPrevious(int limit) async => true;

  @override
  Future<bool> loadNext(int limit) async => true;

  @override
  List<ChatMessage>? readMessages() => const [];

  @override
  void dispose() {}
}

/// Checks the room list's unread, mention and direct filters and the manual
/// unread mark against a fake native layer, in both layouts.
void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester, {double width = 500}) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: Directory.systemTemp.path);
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: NotificationCoordinatorScope(
            coordinator: NotificationCoordinator(settings: settings),
            child: RoomListPage(
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                  _FakeTimeline(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder chip(RoomListFilter filter) => find.byKey(ValueKey(filter));

  String chipText(WidgetTester tester, RoomListFilter filter) {
    final label = tester.widget<FilterChip>(chip(filter)).label as Text;
    return label.data!;
  }

  Future<void> selectFilter(WidgetTester tester, RoomListFilter filter) async {
    await tester.tap(chip(filter));
    await tester.pumpAndSettle();
  }

  Future<void> chooseFromMenu(
    WidgetTester tester,
    String room,
    String label,
  ) async {
    await tester.longPress(find.text(room));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  final markedDot = find.byKey(const ValueKey('roomTileMarkedUnreadDot'));

  testWidgets('filters narrow the list and show their counts', (tester) async {
    await pumpPage(tester);

    expect(chipText(tester, RoomListFilter.unread), 'Unread 2');
    expect(chipText(tester, RoomListFilter.mentions), 'Mentions 1');
    expect(chipText(tester, RoomListFilter.direct), 'Direct 1');

    await selectFilter(tester, RoomListFilter.unread);
    expect(find.text('General'), findsOneWidget);
    expect(find.text('Design'), findsOneWidget);
    expect(find.text('Alice'), findsNothing);
    expect(find.text('Archive'), findsNothing);

    await selectFilter(tester, RoomListFilter.mentions);
    expect(find.text('Design'), findsOneWidget);
    expect(find.text('General'), findsNothing);

    await selectFilter(tester, RoomListFilter.direct);
    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('General'), findsNothing);

    await selectFilter(tester, RoomListFilter.direct);
    expect(find.text('Archive'), findsOneWidget);
    expect(find.text('General'), findsOneWidget);
  });

  testWidgets('filters combine with the name search', (tester) async {
    await pumpPage(tester);
    await selectFilter(tester, RoomListFilter.unread);

    await tester.enterText(find.byType(SearchBar), 'gen');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    expect(find.text('General'), findsOneWidget);
    expect(find.text('Design'), findsNothing);
    expect(chipText(tester, RoomListFilter.unread), 'Unread 1');
    expect(chipText(tester, RoomListFilter.mentions), 'Mentions');

    await tester.enterText(find.byType(SearchBar), 'alice');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('No rooms match “alice”'), findsOneWidget);
    expect(find.text('Clear the filter to see all chats.'), findsOneWidget);
  });

  testWidgets('a new message updates the filtered list and counts live', (
    tester,
  ) async {
    await pumpPage(tester);
    await selectFilter(tester, RoomListFilter.mentions);
    expect(find.text('General'), findsNothing);

    native.emitSummary(_room('General', unread: 3, mentions: 1));
    await tester.pumpAndSettle();

    expect(find.text('General'), findsOneWidget);
    expect(chipText(tester, RoomListFilter.mentions), 'Mentions 2');

    native.emitSummary(_room('General'));
    native.emitSummary(_room('Design'));
    await tester.pumpAndSettle();
    expect(find.text('No unread mentions'), findsOneWidget);
    expect(chipText(tester, RoomListFilter.unread), 'Unread');
  });

  testWidgets('marking a read room unread shows a dot without a count', (
    tester,
  ) async {
    await pumpPage(tester);
    await selectFilter(tester, RoomListFilter.unread);
    await selectFilter(tester, RoomListFilter.unread);

    await chooseFromMenu(tester, 'Archive', 'Mark as unread');

    expect(native.markedUnread, [('!archive:localhost', true)]);
    expect(markedDot, findsOneWidget);
    expect(chipText(tester, RoomListFilter.unread), 'Unread 3');

    await selectFilter(tester, RoomListFilter.unread);
    expect(find.text('Archive'), findsOneWidget);

    // The synced flag keeps the room marked once the local override is gone.
    native.emitSummary(_room('Archive', isMarkedUnread: true));
    await tester.pumpAndSettle();
    expect(markedDot, findsOneWidget);

    await chooseFromMenu(tester, 'Archive', 'Remove unread mark');
    expect(native.markedUnread.last, ('!archive:localhost', false));
  });

  testWidgets('rooms with unread messages offer no unread mark', (
    tester,
  ) async {
    await pumpPage(tester);

    await tester.longPress(find.text('General'));
    await tester.pumpAndSettle();

    expect(find.text('Mark as unread'), findsNothing);
    expect(find.text('Remove unread mark'), findsNothing);
  });

  testWidgets('a failed mark reverts the dot', (tester) async {
    await pumpPage(tester);
    native.failMarks = true;

    await chooseFromMenu(tester, 'Archive', 'Mark as unread');

    expect(native.markedUnread, [('!archive:localhost', true)]);
    expect(markedDot, findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  for (final width in [500.0, 1200.0]) {
    final layout = width < 1000 ? 'single-pane' : 'two-pane';
    testWidgets('opening a marked room clears its mark ($layout)', (
      tester,
    ) async {
      await pumpPage(tester, width: width);
      native.emitSummary(_room('Archive', isMarkedUnread: true));
      await tester.pumpAndSettle();
      await selectFilter(tester, RoomListFilter.unread);
      expect(markedDot, findsOneWidget);

      await tester.tap(find.text('Archive'));
      await tester.pumpAndSettle();

      expect(markedDot, findsNothing);
      // The empty chat sends no read receipt, so opening clears the mark.
      expect(native.markedRead, isEmpty);
      expect(native.markedUnread, [('!archive:localhost', false)]);
      if (width >= 1000) {
        // The open room stays listed and cannot be marked while shown.
        expect(find.text('Archive'), findsWidgets);
        await tester.longPress(find.text('Archive').first);
        await tester.pumpAndSettle();
        expect(find.text('Mark as unread'), findsNothing);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();
      } else {
        tester.state<NavigatorState>(find.byType(Navigator)).pop();
        await tester.pumpAndSettle();
      }

      // Reading the room cleared the synced flag; once the room is no longer
      // open it drops out of the filter in single-pane, and stays only as the
      // selection in two-pane.
      native.emitSummary(_room('Archive'));
      await tester.pumpAndSettle();
      expect(markedDot, findsNothing);
      expect(chipText(tester, RoomListFilter.unread), 'Unread 2');
      if (width < 1000) {
        expect(find.text('Archive'), findsNothing);
      }
    });
  }

  testWidgets(
    'a mark the server no longer holds once it answers shows no dot',
    (tester) async {
      await pumpPage(tester);
      native.echoMarks = false;

      await chooseFromMenu(tester, 'Archive', 'Mark as unread');

      expect(native.markedUnread, [('!archive:localhost', true)]);
      expect(markedDot, findsNothing);
    },
  );

  testWidgets('opening a room while marking it leaves no dot behind', (
    tester,
  ) async {
    await pumpPage(tester);
    native
      ..echoMarks = false
      ..markGate = Completer<void>();

    await chooseFromMenu(tester, 'Archive', 'Mark as unread');
    expect(markedDot, findsOneWidget);

    await tester.tap(find.text('Archive'));
    await tester.pumpAndSettle();
    expect(native.markedUnread, [
      ('!archive:localhost', true),
      ('!archive:localhost', false),
    ]);

    // Sync merged the mark and the clear, so only the final flag arrives.
    native.markGate!.complete();
    native.emitSummary(_room('Archive'));
    await tester.pumpAndSettle();
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();

    expect(markedDot, findsNothing);
    expect(chipText(tester, RoomListFilter.unread), 'Unread 2');
  });
}
