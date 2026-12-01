import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/call/call_scope.dart';
import 'package:meteor/pages/calls/calls_pane.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/widgets/avatar.dart';

import '../../support/app_harness.dart';
import '../../support/builders.dart';
import '../../support/fake_native.dart';
import '../../support/test_settings.dart';
import '../call/call_fakes.dart';

const _team = '!team:localhost';
const _other = '!other:localhost';
const _me = '@me:localhost';

Map<String, Object?> _call(String roomId, String eventId) => {
  'roomId': roomId,
  'eventId': eventId,
  'call': {
    'intent': 'audio',
    'outcome': 'ended',
    'isOutgoing': false,
    'isOpen': false,
    'startedAtMillis': DateTime.now()
        .subtract(const Duration(minutes: 5))
        .millisecondsSinceEpoch,
    'participants': [
      for (final userId in [_me, '@bob:localhost', '@carol:localhost'])
        {'userId': userId, 'name': userId, 'isMe': userId == _me},
    ],
    'decliners': <Object>[],
  },
};

/// Checks that the calls shown beside the chats follow the rooms they were
/// in: a room that reads differently shows so in its calls at once, without
/// a call or anything else coming in.
void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative(
      rooms: [
        roomJson(id: _team, name: 'Team'),
        roomJson(id: _other, name: 'Other'),
      ],
      responses: {
        ...chatRoomResponses,
        'space_list': <Object>[],
        'unseen_missed_calls': 0,
        'call_log': {
          'entries': [_call(_team, r'$call')],
          'hasMore': false,
        },
        'ongoing_calls': <Object>[],
        'account_info': {'matrixId': _me, 'displayName': 'Me'},
        'user_presences': <Object>[],
        'room_member_profiles': {
          'profiles': <Object>[],
          'failedUserIds': <String>[],
        },
      },
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> openCalls(
    WidgetTester tester, {
    required double width,
    required Type bar,
  }) async {
    useViewSize(tester, Size(width, 800));
    final settings = testSettings();
    await pumpApp(
      tester,
      withNotifications(
        settings,
        CallScope(
          center: CallHarness().center,
          showCallScreen: () {},
          placement: CallScreenPlacement(),
          offersCalls: true,
          child: RoomListPage(
            pendingNotificationTarget: ValueNotifier<NotificationTarget?>(null),
            timelineFactory: emptyTimelines,
          ),
        ),
      ),
      settings: settings,
      locale: const Locale('en'),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(bar), matching: find.text('Calls')),
    );
    await tester.pumpAndSettle();
  }

  Finder inCalls(Finder finder) =>
      find.descendant(of: find.byType(CallsPane), matching: finder);

  for (final (layout, width, bar) in [
    ('one pane', 500.0, NavigationBar),
    ('two panes', 1200.0, NavigationRail),
  ]) {
    group(layout, () {
      testWidgets('a call shows its room\'s new name as soon as the room is '
          'renamed', (tester) async {
        await openCalls(tester, width: width, bar: bar);
        expect(inCalls(find.text('Team')), findsOneWidget);

        native.emitRoom(roomJson(id: _team, name: 'Crew'));
        await tester.pumpAndSettle();

        expect(inCalls(find.text('Crew')), findsOneWidget);
        expect(inCalls(find.text('Team')), findsNothing);
      });

      testWidgets('a call shows its room\'s new picture as soon as it '
          'changes', (tester) async {
        await openCalls(tester, width: width, bar: bar);
        Avatar avatar() => tester.widget(inCalls(find.byType(Avatar)));
        expect(avatar().avatarUrl, isNull);

        native.emitRoom(
          roomJson(id: _team, name: 'Team', avatarUrl: 'mxc://localhost/team'),
        );
        await tester.pumpAndSettle();

        expect(avatar().avatarUrl, 'mxc://localhost/team');
      });

      testWidgets('a call counts its people only while its room is a '
          'group', (tester) async {
        await openCalls(tester, width: width, bar: bar);
        expect(inCalls(find.textContaining('3 people')), findsOneWidget);

        native.emitRoom(roomJson(id: _team, name: 'Team', isDirect: true));
        await tester.pumpAndSettle();

        expect(inCalls(find.textContaining('3 people')), findsNothing);
      });

      testWidgets('a call shows its room\'s name once the room is listed', (
        tester,
      ) async {
        native.setRooms([roomJson(id: _other, name: 'Other')]);
        await openCalls(tester, width: width, bar: bar);
        expect(inCalls(find.text(_team)), findsOneWidget);

        native.emitRooms([
          roomJson(id: _other, name: 'Other'),
          roomJson(id: _team, name: 'Team'),
        ], wholeList: true);
        await tester.pumpAndSettle();

        expect(inCalls(find.text('Team')), findsOneWidget);
      });
    });
  }
}
