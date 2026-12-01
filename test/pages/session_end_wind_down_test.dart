import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/spaces/space_room_list_view.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/app_harness.dart';
import '../support/fake_native.dart';
import '../support/test_settings.dart';

const _account = 'a';
const _room = '!lab:localhost';

const _space = SpaceRoom(
  roomId: '!space:localhost',
  name: 'Club',
  isSpace: true,
  membership: SpaceRoomMembership.joined,
);

/// A page that is still there when its session ends goes a frame later, and
/// what it sends as it goes, to close or give up what it had in Rust,
/// reaches its own account with nobody waiting for the answer. That every
/// command of an ended session fails must not surface there: a widget test
/// fails by itself on an error nobody handled.
void main() {
  late FakeNative native;

  setUp(() {
    // A scope a test before this one took without a stand-in would go on
    // with this stand-in, under no account.
    AccountScope.endForTesting();
    native = FakeNative(
      responses: {
        ...chatRoomResponses,
        'open_space_room_list': {
          'spaceId': _space.roomId,
          'rooms': <Object>[],
          'isLoading': false,
          'endReached': true,
          'canManageChildren': false,
        },
      },
    );
    MeteorNative.instanceForTesting = native;
    native.emit('foreground_account', _account);
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    AccountScope.endForTesting();
  });

  List<String?> accountsOf(String name) => [
    for (final command in native.commands)
      if (command.name == name) command.accountId,
  ];

  /// As a switch does: the scope ends at once, the pages a frame later.
  Future<void> endSessionThenRemovePages(WidgetTester tester) async {
    native.commands.clear();
    AccountScope.endForTesting();
    native.emit('foreground_account', 'b');
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  }

  testWidgets('the rooms of a space are closed', (tester) async {
    await pumpApp(
      tester,
      Scaffold(
        body: SpaceRoomListView(
          space: _space,
          onBack: () {},
          onOpenSpace: (_) {},
          onOpenRoom: (_) {},
          onLeftSpace: () {},
        ),
      ),
      settings: testSettings(),
    );
    await tester.pumpAndSettle();

    await endSessionThenRemovePages(tester);

    expect(accountsOf('close_space_room_list'), [_account]);
  });

  testWidgets('a chat closes its timeline and takes back that the user is '
      'typing', (tester) async {
    await pumpApp(
      tester,
      const ChatRoomPage(roomId: _room, roomName: 'Rocket lab'),
      settings: testSettings(),
      locale: const Locale('en'),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.enterText(find.byType(TextField), 'on my way');
    await tester.pump();
    expect(accountsOf('send_typing_notice'), [_account]);

    await endSessionThenRemovePages(tester);

    expect(accountsOf('timeline_close'), [_account]);
    expect(accountsOf('send_typing_notice'), [_account]);
  });
}
