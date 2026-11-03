import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';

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
  'isPinned': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': isOutdatedVersion,
  'aliases': aliases,
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
  if (successorId != null) 'successor': {'roomId': successorId},
  if (predecessorId != null)
    'predecessor': {
      'roomId': predecessorId,
      'via': ['localhost'],
    },
};

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();
  final rooms = [
    _room('General', aliases: ['#general:localhost']),
    _room('Design'),
  ];
  final commands = <(String, Map<String, Object?>)>[];

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    commands.add((name, args));
    if (name == 'join_discovered_room') {
      rooms.add(_room('Book club'));
    }
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'room_list' => jsonEncode(rooms),
        'space_list' => '[]',
        'lookup_room_address' => jsonEncode({
          'roomId': '!book club:localhost',
          'name': 'Book club',
          'alias': '#books:remote.example',
          'isSpace': false,
          'membership': 'none',
          'joinRule': 'public',
          'joinAction': 'join',
          'via': <String>[],
        }),
        'join_discovered_room' => jsonEncode('!book club:localhost'),
        'knock_requests' => jsonEncode({
          'roomId': args['roomId'],
          'requests': <Object>[],
        }),
        'own_membership' => jsonEncode({
          'roomId': args['roomId'],
          'membership': 'joined',
        }),
        'pinned_messages' => jsonEncode({
          'roomId': args['roomId'],
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'room_identity_warnings' => jsonEncode({
          'roomId': args['roomId'],
          'warnings': <Object>[],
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

/// Opens room and event links through [MatrixLinkRouter] against a fake
/// native layer.
void main() {
  late _FakeNative native;
  late List<({String roomId, String? focusedEventId})> openedTimelines;

  setUp(() {
    native = _FakeNative();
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

  Future<void> openLink(WidgetTester tester, String url) async {
    expect(MatrixLinkRouter.instance.openUrl(url), isTrue);
    await tester.pumpAndSettle();
  }

  List<String> shownRoomIds(WidgetTester tester) => tester
      .widgetList<ChatRoomPage>(find.byType(ChatRoomPage))
      .map((page) => page.roomId)
      .toList();

  testWidgets('a link to a joined room opens it, also by alias', (
    tester,
  ) async {
    await pumpPage(tester);

    await openLink(tester, 'https://matrix.to/#/!design:localhost');
    expect(shownRoomIds(tester), ['!design:localhost']);

    await openLink(tester, 'matrix:r/general:localhost');
    expect(shownRoomIds(tester), ['!general:localhost']);
    expect(
      native.commands.map((command) => command.$1),
      isNot(contains('lookup_room_address')),
    );
  });

  testWidgets('an event link opens the room loaded around the event', (
    tester,
  ) async {
    await pumpPage(tester);

    await openLink(
      tester,
      r'https://matrix.to/#/%21design%3Alocalhost/%24event?via=localhost',
    );

    expect(shownRoomIds(tester), ['!design:localhost']);
    expect(
      openedTimelines,
      contains((roomId: '!design:localhost', focusedEventId: r'$event')),
    );
  });

  testWidgets('an event link in the open room jumps there in place', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    await openLink(tester, 'https://matrix.to/#/!design:localhost');
    final page = tester.state(find.byType(ChatRoomPage));

    await openLink(tester, r'https://matrix.to/#/!design:localhost/$later');

    expect(tester.state(find.byType(ChatRoomPage)), same(page));
    expect(
      openedTimelines,
      contains((roomId: '!design:localhost', focusedEventId: r'$later')),
    );
  });

  testWidgets('a link to another room joins it through the linked servers', (
    tester,
  ) async {
    await pumpPage(tester);

    await openLink(
      tester,
      'https://matrix.to/#/%23books%3Aremote.example?via=remote.example',
    );
    expect(find.text('Book club'), findsOneWidget);
    expect(shownRoomIds(tester), isEmpty);

    await tester.tap(find.widgetWithText(FilledButton, 'Join'));
    await tester.pumpAndSettle();

    final joins = native.commands.where(
      (command) => command.$1 == 'join_discovered_room',
    );
    expect(joins.single.$2, {
      'roomIdOrAlias': '#books:remote.example',
      'via': ['remote.example'],
    });
    expect(shownRoomIds(tester), ['!book club:localhost']);
  });

  testWidgets('a room joined moments ago opens without asking to join', (
    tester,
  ) async {
    await pumpPage(tester);
    native.rooms.add(_room('Fresh'));

    await openLink(tester, 'https://matrix.to/#/!fresh:localhost');

    expect(shownRoomIds(tester), ['!fresh:localhost']);
    expect(
      native.commands.map((command) => command.$1),
      isNot(contains('lookup_room_address')),
    );
  });

  testWidgets('a replaced room stays listed, marked, until its successor is '
      'joined', (tester) async {
    native.rooms
      ..clear()
      ..add(_room('Old', successorId: '!new:localhost'));
    await pumpPage(tester);

    expect(find.text('Old'), findsOneWidget);
    expect(find.text('Replaced by a new room'), findsOneWidget);
  });

  testWidgets('a room followed to its successor leaves the list but opens '
      "from the successor's link to its history", (tester) async {
    native.rooms
      ..clear()
      ..add(
        _room('Old', successorId: '!new:localhost', isOutdatedVersion: true),
      )
      ..add(_room('New', predecessorId: '!old:localhost'));
    await pumpPage(tester);

    expect(find.text('Old'), findsNothing);
    expect(find.text('New'), findsOneWidget);

    await tester.tap(find.text('New'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('View older messages'));
    await tester.pumpAndSettle();

    expect(shownRoomIds(tester), ['!old:localhost']);
    expect(
      native.commands.map((command) => command.$1),
      isNot(contains('lookup_room_address')),
    );
  });
}
