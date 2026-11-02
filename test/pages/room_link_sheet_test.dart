import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/own_knocks.dart';
import 'package:meteor/pages/room_link_sheet.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';

void main() {
  late Map<String, Completer<DiscoverRoomEntry?>> lookups;
  late Map<String, Completer<String>> joins;

  Future<DiscoverRoomEntry?> lookup(
    String query, {
    List<String> via = const [],
  }) => (lookups[query] = Completer()).future;

  Future<String> join(String roomIdOrAlias, {List<String> via = const []}) =>
      (joins[roomIdOrAlias] = Completer()).future;

  setUp(() {
    lookups = {};
    joins = {};
  });

  Future<BuildContext> pumpApp(WidgetTester tester) async {
    late BuildContext appContext;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: Builder(
          builder: (context) {
            appContext = context;
            return const Scaffold();
          },
        ),
      ),
    );
    return appContext;
  }

  Future<DiscoverRoomEntry?> showSheet(BuildContext context, String alias) =>
      showRoomLinkSheet(
        context,
        MatrixRoomLink(alias),
        lookup: lookup,
        join: join,
        ownKnocks: () => OwnKnocks(changes: const Stream.empty()),
      );

  /// The sheets spin while busy, so they never settle.
  Future<void> finishAnimations(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> dismissAndShowNext(
    WidgetTester tester,
    BuildContext context,
  ) async {
    Navigator.of(context).pop();
    await tester.pump();
    unawaited(showSheet(context, '#second:example.org'));
    await tester.pump();
  }

  const firstRoom = DiscoverRoomEntry(
    roomId: '!first:example.org',
    name: 'First',
    alias: '#first:example.org',
    membership: SpaceRoomMembership.joined,
  );

  testWidgets('a dismissed sheet whose lookup ends late leaves the next one', (
    tester,
  ) async {
    final context = await pumpApp(tester);
    final first = showSheet(context, '#first:example.org');
    await finishAnimations(tester);
    await dismissAndShowNext(tester, context);

    lookups['#first:example.org']!.complete(firstRoom);
    await finishAnimations(tester);

    expect(await first, isNull);
    expect(find.text('#second:example.org'), findsOneWidget);
  });

  testWidgets('a dismissed sheet whose join ends late leaves the next one', (
    tester,
  ) async {
    final context = await pumpApp(tester);
    final first = showSheet(context, '#first:example.org');
    await finishAnimations(tester);
    lookups['#first:example.org']!.complete(null);
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Join'));
    await tester.pump();
    await dismissAndShowNext(tester, context);

    joins['#first:example.org']!.complete('!first:example.org');
    await finishAnimations(tester);

    expect(await first, isNull);
    expect(find.text('#second:example.org'), findsOneWidget);
  });
}
