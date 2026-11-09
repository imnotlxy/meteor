import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';

const _bob = ChangedIdentity(userId: '@bob:localhost', displayName: 'Bob');
const _carol = ChangedIdentity(
  userId: '@carol:localhost',
  displayName: 'Carol',
);

Widget _app(Widget child) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: appLocalizationsDelegates,
  home: Scaffold(body: Center(child: child)),
);

void main() {
  testWidgets('a failure without a reason offers a retry', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      _app(sendFailedCaptionForTesting(failure: null, onTap: () => taps++)),
    );

    await tester.tap(find.text('Not delivered · Tap to retry'));

    expect(taps, 1);
  });

  testWidgets('a message held back by a changed identity names who changed', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      _app(
        sendFailedCaptionForTesting(
          failure: const ChatSendFailureIdentityChanged([_bob]),
          onTap: () => taps++,
        ),
      ),
    );

    await tester.tap(find.text("Not sent: Bob's identity has changed"));

    expect(taps, 1);
  });

  testWidgets('a message held back by several changed identities counts them', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        sendFailedCaptionForTesting(
          failure: const ChatSendFailureIdentityChanged([_bob, _carol]),
          onTap: () {},
        ),
      ),
    );

    expect(find.text("Not sent: 2 members' identities have changed"), findsOne);
  });

  testWidgets('the actions of a held back message lead to each profile', (
    tester,
  ) async {
    final reviewed = <String>[];
    final selected = <String>[];
    await tester.pumpWidget(
      _app(
        unsentMessageActionsSheetForTesting(
          failure: const ChatSendFailureIdentityChanged([_bob, _carol]),
          onSelected: selected.add,
          onReview: reviewed.add,
        ),
      ),
    );
    expect(find.textContaining('You had verified them'), findsOne);

    await tester.tap(find.text('Review Carol'));
    await tester.tap(find.text('Retry'));
    await tester.tap(find.text('Delete'));

    expect(reviewed, ['@carol:localhost']);
    expect(selected, ['retry', 'discard']);
  });

  testWidgets('the actions of any other failure are retry and delete', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        unsentMessageActionsSheetForTesting(
          failure: null,
          onSelected: (_) {},
          onReview: (_) {},
        ),
      ),
    );

    expect(find.textContaining('You had verified them'), findsNothing);
    expect(find.textContaining('Review'), findsNothing);
    expect(find.text('Retry'), findsOne);
    expect(find.text('Delete'), findsOne);
  });
}
