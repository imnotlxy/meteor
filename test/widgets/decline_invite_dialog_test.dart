import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/decline_invite_dialog.dart';

import '../support/fake_native.dart';

const _invite = RoomSummary(
  id: '!spam:localhost',
  name: 'Free crypto',
  isInvited: true,
  inviter: Inviter(userId: '@spammer:localhost', displayName: 'Spammer'),
);

void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<Future<DeclineInviteChoice?>> openDialog(
    WidgetTester tester,
    RoomSummary room,
  ) async {
    late Future<DeclineInviteChoice?> choice;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => choice = showDeclineInviteDialog(context, room),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return choice;
  }

  final confirmButton = find.widgetWithText(FilledButton, 'Reject');

  testWidgets('blocks the inviter by default', (tester) async {
    final choice = await openDialog(tester, _invite);

    expect(find.text('Block Spammer'), findsOneWidget);
    await tester.tap(confirmButton);
    await tester.pumpAndSettle();

    final result = await choice;
    expect(result?.blockUserId, '@spammer:localhost');
    expect(result?.reportReason, isNull);
  });

  testWidgets('reporting asks for a reason', (tester) async {
    final choice = await openDialog(tester, _invite);

    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('Block Spammer'));
    await tester.tap(find.text('Report room'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), ' scam ');
    await tester.tap(confirmButton);
    await tester.pumpAndSettle();

    final result = await choice;
    expect(result?.blockUserId, isNull);
    expect(result?.reportReason, 'scam');
  });

  testWidgets('cannot confirm without blocking or reporting', (tester) async {
    await openDialog(tester, _invite);

    await tester.tap(find.text('Block Spammer'));
    await tester.pump();

    expect(tester.widget<FilledButton>(confirmButton).onPressed, isNull);
  });

  testWidgets('an unknown inviter leaves only the report', (tester) async {
    await openDialog(
      tester,
      const RoomSummary(id: '!r:localhost', name: 'Room', isInvited: true),
    );

    expect(find.textContaining('Block'), findsNothing);
    expect(tester.widget<FilledButton>(confirmButton).onPressed, isNull);
  });

  testWidgets('reports before it blocks', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => applyDeclineInviteChoice(
                context,
                roomId: _invite.id,
                choice: const DeclineInviteChoice(
                  blockUserId: '@spammer:localhost',
                  reportReason: 'scam',
                ),
              ),
              child: const Text('apply'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('apply'));
    await tester.pumpAndSettle();

    expect(native.commandNames, ['report_room', 'set_user_ignored']);
    expect(native.commands.map((command) => command.args), [
      {'roomId': '!spam:localhost', 'reason': 'scam'},
      {'userId': '@spammer:localhost', 'ignored': true},
    ]);
    expect(find.text('Room reported'), findsOneWidget);
  });

  for (final (code, shown) in [('network', true), ('sessionEnded', false)]) {
    testWidgets(
      'a report that failed as $code is ${shown ? 'told' : 'not '
                'told, as the session ended'}',
      (tester) async {
        native.responses['report_room'] = NativeCommandResult(
          ok: false,
          error: 'no',
          json: null,
          bytes: null,
          errorCode: code,
        );
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => applyDeclineInviteChoice(
                    context,
                    roomId: _invite.id,
                    choice: const DeclineInviteChoice(reportReason: 'scam'),
                  ),
                  child: const Text('apply'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('apply'));
        await tester.pumpAndSettle();

        expect(native.commandNames, ['report_room']);
        expect(find.byType(SnackBar), shown ? findsOneWidget : findsNothing);
      },
    );
  }
}
