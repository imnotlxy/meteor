import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';
import '../../support/app_harness.dart';
import '../../support/builders.dart';

const _roomId = '!named:localhost';

Map<String, Object?> _summary(
  String id,
  String name, {
  int joinedMembersCount = 3,
}) => roomJson(id: id, name: name, joinedMembersCount: joinedMembersCount);

void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative(
      responses: {
        ...chatRoomResponses,
        'user_presence': (Map<String, Object?> args) => {
          'userId': args['userId'],
          'presence': 'offline',
          'currentlyActive': false,
        },
        'user_presences': <Object>[],
      },
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('the header follows a rename synced while the room is open', (
    tester,
  ) async {
    await pumpChatRoom(
      tester,
      viewSize: const Size(600, 900),
      roomId: _roomId,
      roomName: 'Before',
    );
    await tester.pumpAndSettle();
    expect(find.text('Before'), findsOneWidget);

    native.emitRoom(_summary('!other:localhost', 'Elsewhere'));
    await tester.pumpAndSettle();
    expect(find.text('Before'), findsOneWidget);

    native.emitRoom(_summary(_roomId, 'After'));
    await tester.pumpAndSettle();
    expect(find.text('After'), findsOneWidget);

    native.emitRooms([_summary(_roomId, 'Listed')]);
    await tester.pumpAndSettle();
    expect(find.text('Listed'), findsOneWidget);
  });

  Future<void> pumpPage(WidgetTester tester, ChatRoomPage page) async {
    useViewSize(tester, const Size(600, 900));
    final settings = testSettings();
    await pumpApp(tester, page, settings: settings);
    await tester.pumpAndSettle();
  }

  testWidgets('a group header shows the joined member count as it changes', (
    tester,
  ) async {
    await pumpPage(
      tester,
      ChatRoomPage(
        roomId: _roomId,
        roomName: 'Group',
        joinedMembersCount: 3,
        timelineFactory: emptyTimelines,
      ),
    );
    expect(find.text('3 members'), findsOneWidget);

    native.emitRoom(_summary(_roomId, 'Group', joinedMembersCount: 4));
    await tester.pumpAndSettle();
    expect(find.text('4 members'), findsOneWidget);

    native.emitRoom(_summary(_roomId, 'Group', joinedMembersCount: 1));
    await tester.pumpAndSettle();
    expect(find.text('1 member'), findsOneWidget);
  });

  testWidgets('a direct chat header shows no member count', (tester) async {
    await pumpPage(
      tester,
      ChatRoomPage(
        roomId: _roomId,
        roomName: 'Bob',
        directUserId: '@bob:localhost',
        joinedMembersCount: 2,
        timelineFactory: emptyTimelines,
      ),
    );
    expect(find.textContaining('member'), findsNothing);
  });
}
