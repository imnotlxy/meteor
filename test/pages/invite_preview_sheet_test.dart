import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/invite_preview_sheet.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';

const _invite = RoomSummary(
  id: '!club:remote.example',
  name: 'Book Club',
  isInvited: true,
  aliases: ['#club:remote.example'],
  inviter: Inviter(userId: '@bob:remote.example', displayName: 'Bob'),
);

const _sessionEnded = NativeCommandResult(
  ok: false,
  error: 'Not logged in',
  json: null,
  bytes: null,
  errorCode: 'sessionEnded',
);

const _offline = NativeCommandResult(
  ok: false,
  error: 'connection refused',
  json: null,
  bytes: null,
  errorCode: 'network',
);

/// Counts who listens to the hub's events, to tell a subscription that was
/// let go of from one that was not.
class _CountingNative extends FakeNative {
  _CountingNative({super.responses});

  int listeners = 0;

  @override
  Stream<NativeEvent> get events => Stream.multi((controller) {
    listeners++;
    final subscription = super.events.listen(
      controller.addSync,
      onError: controller.addErrorSync,
    );
    controller.onCancel = () {
      listeners--;
      return subscription.cancel();
    };
  }, isBroadcast: true);
}

/// Checks the invite preview: who invited, what the room shows, and that
/// each answer reaches the server once and only closes the sheet when taken.
void main() {
  late _CountingNative native;
  late List<(String, List<String>)> previews;
  late RoomPreview preview;
  HubException? previewFailure;

  setUp(() {
    native = _CountingNative(
      responses: {
        'own_membership': (Map<String, Object?> args) => {
          'roomId': args['roomId'],
          'membership': 'invited',
        },
      },
    );
    MeteorNative.instanceForTesting = native;
    previews = [];
    preview = const RoomPreview();
    previewFailure = null;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  late NavigatorState navigator;

  void emitMembership(String membership) => native.emit(
    'own_membership_changed',
    {'roomId': _invite.id, 'membership': membership},
  );

  Future<Future<InviteAnswer?>> openSheet(WidgetTester tester) async {
    late Future<InviteAnswer?> answer;
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                navigator = Navigator.of(context);
                return TextButton(
                  onPressed: () => answer = showInvitePreviewSheet(
                    context,
                    _invite,
                    previewRoom: (roomIdOrAlias, {via = const []}) async {
                      previews.add((roomIdOrAlias, via));
                      if (previewFailure case final failure?) throw failure;
                      return preview;
                    },
                  ),
                  child: const Text('open'),
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return answer;
  }

  Finder inSheet(Finder finder) =>
      find.descendant(of: find.byType(BottomSheet), matching: finder);
  final acceptButton = inSheet(
    find.widgetWithText(FilledButton, 'Accept invite'),
  );
  final rejectButton = inSheet(find.widgetWithText(OutlinedButton, 'Reject'));

  testWidgets('shows who invited to which room, asking the inviter\'s server', (
    tester,
  ) async {
    preview = const RoomPreview(topic: 'Books, mostly', joinedMembers: 4);
    await openSheet(tester);

    final inviter = find.byKey(const ValueKey('invite-preview-inviter'));
    expect(
      find.descendant(of: inviter, matching: find.text('Bob invited you')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: inviter, matching: find.text('@bob:remote.example')),
      findsOneWidget,
    );
    expect(inSheet(find.text('Book Club')), findsOneWidget);
    expect(inSheet(find.text('#club:remote.example')), findsOneWidget);
    expect(inSheet(find.text('Books, mostly')), findsOneWidget);
    expect(inSheet(find.text('4 members')), findsOneWidget);
    expect(previews.single.$1, '!club:remote.example');
    expect(previews.single.$2, ['remote.example']);
    expect(native.commandNames, ['own_membership']);
  });

  testWidgets('accepting joins the room and closes the sheet', (tester) async {
    final answer = await openSheet(tester);

    await tester.tap(acceptButton);
    await tester.pumpAndSettle();

    expect(native.argsOf('accept_room_invite'), [
      {'roomId': '!club:remote.example'},
    ]);
    expect(native.argsOf('reject_room_invite'), isEmpty);
    expect(await answer, InviteAnswer.accepted);
    expect(find.byType(BottomSheet), findsNothing);
  });

  testWidgets('rejecting declines the invite and closes the sheet', (
    tester,
  ) async {
    final answer = await openSheet(tester);

    await tester.tap(rejectButton);
    await tester.pumpAndSettle();

    expect(native.argsOf('reject_room_invite'), [
      {'roomId': '!club:remote.example'},
    ]);
    expect(native.argsOf('accept_room_invite'), isEmpty);
    expect(await answer, InviteAnswer.declined);
  });

  testWidgets('declining and blocking also ignores the inviter', (
    tester,
  ) async {
    final answer = await openSheet(tester);

    await tester.tap(inSheet(find.text('Decline and block')));
    await tester.pumpAndSettle();
    expect(find.text('Block Bob'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Reject'));
    await tester.pumpAndSettle();

    expect(native.commandNames, [
      'own_membership',
      'reject_room_invite',
      'set_user_ignored',
    ]);
    expect(native.argsOf('set_user_ignored'), [
      {'userId': '@bob:remote.example', 'ignored': true},
    ]);
    expect(await answer, InviteAnswer.declined);
  });

  testWidgets('a failed answer stays in the sheet without a snack bar', (
    tester,
  ) async {
    native.responses['accept_room_invite'] = _offline;
    await openSheet(tester);

    await tester.tap(acceptButton);
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(
      find.byKey(const ValueKey('invite-preview-failure')),
      findsOneWidget,
    );
    expect(
      tester.widget<FilledButton>(acceptButton).onPressed,
      isNotNull,
      reason: 'the answer can be tried again',
    );
  });

  testWidgets(
    'an answer cut short by the end of the session shows no failure',
    (tester) async {
      native.responses['accept_room_invite'] = _sessionEnded;
      await openSheet(tester);

      await tester.tap(acceptButton);
      await tester.pumpAndSettle();

      expect(find.byType(SnackBar), findsNothing);
      expect(
        find.byKey(const ValueKey('invite-preview-failure')),
        findsNothing,
      );
    },
  );

  testWidgets('an answer in flight takes no second one', (tester) async {
    final gate = native.gates['accept_room_invite'] = Completer<void>();
    await openSheet(tester);

    await tester.tap(acceptButton);
    await tester.pump();
    expect(
      tester.widget<FilledButton>(inSheet(find.byType(FilledButton))).onPressed,
      isNull,
    );
    expect(tester.widget<OutlinedButton>(rejectButton).onPressed, isNull);

    gate.complete();
    await tester.pumpAndSettle();
    expect(native.argsOf('accept_room_invite'), hasLength(1));
  });

  testWidgets('a room anyone may read shows its recent messages', (
    tester,
  ) async {
    preview = RoomPreview(
      history: [
        ChatMessage(
          id: r'$one',
          eventId: r'$one',
          senderId: '@bob:remote.example',
          senderName: 'Bob',
          body: 'Welcome aboard',
          timestamp: DateTime(2026, 1, 1, 10),
        ),
      ],
    );
    await openSheet(tester);

    final history = find.byKey(const ValueKey('room-preview-history'));
    expect(
      find.descendant(
        of: history,
        matching: find.textContaining('Welcome aboard', findRichText: true),
      ),
      findsOneWidget,
    );
  });

  testWidgets('a room whose history the server keeps shows none', (
    tester,
  ) async {
    preview = const RoomPreview(joinedMembers: 4);
    await openSheet(tester);

    expect(find.byKey(const ValueKey('room-preview-history')), findsNothing);
    expect(inSheet(find.text('4 members')), findsOneWidget);
    expect(tester.widget<FilledButton>(acceptButton).onPressed, isNotNull);
  });

  testWidgets('a preview the server refuses leaves only the invite', (
    tester,
  ) async {
    previewFailure = const HubException('offline', code: HubErrorCode.network);
    await openSheet(tester);

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('room-preview-members')), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(inSheet(find.text('Book Club')), findsOneWidget);
    expect(tester.widget<FilledButton>(acceptButton).onPressed, isNotNull);
  });

  testWidgets('an invite taken up elsewhere closes its preview', (
    tester,
  ) async {
    final answer = await openSheet(tester);

    emitMembership('joined');
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsNothing);
    expect(await answer, isNull);
    expect(native.argsOf('accept_room_invite'), isEmpty);
  });

  for (final membership in ['left', 'banned']) {
    testWidgets('an invite gone as $membership closes its preview', (
      tester,
    ) async {
      final answer = await openSheet(tester);

      emitMembership('invited');
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);

      emitMembership(membership);
      await tester.pumpAndSettle();

      expect(find.byType(BottomSheet), findsNothing);
      expect(await answer, isNull);
      expect(native.argsOf('reject_room_invite'), isEmpty);
    });
  }

  testWidgets('a membership of another room leaves the preview open', (
    tester,
  ) async {
    await openSheet(tester);

    native.emit('own_membership_changed', {
      'roomId': '!other:remote.example',
      'membership': 'joined',
    });
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsOneWidget);
  });

  testWidgets('an answer that ends after its sheet was closed leaves the '
      'route opened since alone', (tester) async {
    final gate = native.gates['accept_room_invite'] = Completer<void>();
    await openSheet(tester);

    await tester.tap(acceptButton);
    await tester.pump();
    navigator.pop();
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Next page')),
        ),
      ),
    );
    await tester.pump();

    gate.complete();
    await tester.pumpAndSettle();

    expect(find.text('Next page'), findsOneWidget);
    expect(native.argsOf('accept_room_invite'), hasLength(1));
  });

  testWidgets('blocking and reporting go on after the sheet was closed', (
    tester,
  ) async {
    final gate = native.gates['reject_room_invite'] = Completer<void>();
    await openSheet(tester);

    await tester.tap(inSheet(find.text('Decline and block')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Report room'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'spam');
    await tester.tap(find.widgetWithText(FilledButton, 'Reject'));
    await tester.pump();
    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);

    gate.complete();
    await tester.pumpAndSettle();

    expect(native.commands.map((command) => command.args).skip(1), [
      {'roomId': _invite.id},
      {'roomId': _invite.id, 'reason': 'spam'},
      {'userId': '@bob:remote.example', 'ignored': true},
    ]);
    expect(native.commandNames.skip(1), [
      'reject_room_invite',
      'report_room',
      'set_user_ignored',
    ]);
  });

  testWidgets('a failed answer to an invite that went meanwhile closes the '
      'sheet', (tester) async {
    final gate = native.gates['accept_room_invite'] = Completer<void>();
    native.responses['accept_room_invite'] = _offline;
    await openSheet(tester);

    await tester.tap(acceptButton);
    await tester.pump();
    emitMembership('left');
    await tester.pump();
    expect(find.byType(BottomSheet), findsOneWidget);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
  });

  testWidgets('a closed preview stops following the membership', (
    tester,
  ) async {
    await openSheet(tester);
    final whileOpen = native.listeners;

    navigator.pop();
    await tester.pumpAndSettle();

    expect(native.listeners, lessThan(whileOpen));
  });

  testWidgets('answers stay with the account the sheet was opened for', (
    tester,
  ) async {
    native.emit('foreground_account', 'a');
    await openSheet(tester);

    native.emit('foreground_account', 'b');
    await tester.tap(inSheet(find.text('Decline and block')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Reject'));
    await tester.pumpAndSettle();

    expect(
      [
        for (final command in native.commands)
          if (command.name != 'own_membership')
            (command.name, command.accountId),
      ],
      [('reject_room_invite', 'a'), ('set_user_ignored', 'a')],
    );
  });

  testWidgets('the join an acceptance brings ends it as accepted', (
    tester,
  ) async {
    final gate = native.gates['accept_room_invite'] = Completer<void>();
    final answer = await openSheet(tester);

    await tester.tap(acceptButton);
    await tester.pump();
    emitMembership('joined');
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();

    expect(await answer, InviteAnswer.accepted);
  });

  testWidgets('the sheet follows the membership of the account it was opened '
      'for', (tester) async {
    native.emit('foreground_account', 'a');
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showInvitePreviewSheet(
                context,
                _invite,
                previewRoom: (_, {via = const []}) async => preview,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    native.emit('foreground_account', 'b');
    await tester.pumpAndSettle();

    expect(
      [
        for (final command in native.commands)
          if (command.name == 'own_membership') command.accountId,
      ],
      ['a'],
    );
    native.emit('own_membership_changed', {
      'roomId': _invite.id,
      'membership': 'joined',
    }, 'b');
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);

    native.emit('own_membership_changed', {
      'roomId': _invite.id,
      'membership': 'joined',
    }, 'a');
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
  });
}
