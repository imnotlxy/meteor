import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/invite_users_page.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/app_harness.dart';
import '../support/fake_native.dart';
import '../support/test_settings.dart';

void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative(
      responses: {
        'search_direct_chat_users': [
          {'displayName': 'Bob', 'mxid': '@bob:x', 'avatarUrl': null},
        ],
        'lookup_direct_chat_user': null,
        'invite_user_to_room': null,
      },
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> findBob(WidgetTester tester) async {
    await pumpApp(
      tester,
      const InviteUsersPage(roomId: '!room:x', roomName: 'Rocket lab'),
      locale: const Locale('en'),
      settings: testSettings(),
    );
    await tester.enterText(find.byType(TextField), 'bob');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text('@bob:x'), findsOneWidget);
  }

  testWidgets('says that the invitation was sent', (tester) async {
    await findBob(tester);

    await tester.tap(find.text('@bob:x'));
    await tester.pumpAndSettle();

    expect(find.text('Invite sent to @bob:x'), findsOneWidget);
  });

  testWidgets('says that it could not be sent', (tester) async {
    native.responses['invite_user_to_room'] = commandFailure('no', 'forbidden');
    await findBob(tester);

    await tester.tap(find.text('@bob:x'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Could not invite @bob:x'), findsOneWidget);
  });

  testWidgets('says nothing of an invitation whose answer came once the '
      'session had ended, while the page is still there', (tester) async {
    final answer = native.gates['invite_user_to_room'] = Completer<void>();
    await findBob(tester);
    await tester.tap(find.text('@bob:x'));
    await tester.pump();

    // The server took the invitation; the user is at another account by
    // the time Dart hears of it.
    AccountScope.endForTesting();
    answer.complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.byType(InviteUsersPage), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
