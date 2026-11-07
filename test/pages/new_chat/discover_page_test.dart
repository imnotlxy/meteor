import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/discover_page.dart';
import 'package:meteor/pages/new_chat/own_knocks.dart';

const _remoteClub = DiscoverRoomEntry(
  roomId: '!club',
  name: 'Book Club',
  alias: '!club',
  joinRule: SpaceJoinRule.public,
  via: ['remote.example'],
);

const _joinedLounge = DiscoverRoomEntry(
  roomId: '!lounge:localhost',
  name: 'Lounge',
  alias: '#lounge:localhost',
  joinRule: SpaceJoinRule.public,
  membership: SpaceRoomMembership.joined,
);

void main() {
  late List<(String, List<String>)> joins;
  late List<DiscoverRoomEntry> directory;
  late NavigatorState navigator;

  setUp(() {
    joins = [];
    directory = [];
  });

  /// Wraps what the page pops with, so awaiting the pump does not wait for
  /// the pop.
  Future<(Future<Object?>,)> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: Builder(
          builder: (context) {
            navigator = Navigator.of(context);
            return const Scaffold();
          },
        ),
      ),
    );
    final result = navigator.push<Object>(
      MaterialPageRoute(
        builder: (context) => DiscoverPage(
          discoverRooms: ({
            required String homeserver,
            required String query,
            required bool spacesOnly,
            CommandCancellation? cancellation,
          }) async => directory,
          lookupRoomAddress: (query) async => null,
          joinRoom: (roomIdOrAlias, {via = const []}) async {
            joins.add((roomIdOrAlias, via));
            return '!club:remote.example';
          },
          ownKnocks: () => OwnKnocks(changes: const Stream.empty()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (result,);
  }

  testWidgets('an empty directory explains what else to try', (tester) async {
    await pumpPage(tester);

    expect(find.text('No public rooms in this directory'), findsOneWidget);
    await tester.tap(find.text('Browse another server'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('homeserver-field')), findsOneWidget);
  });

  testWidgets('a search without matches says so', (tester) async {
    await pumpPage(tester);
    await tester.enterText(find.byType(SearchBar), 'chess');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(find.text('No rooms match “chess”'), findsOneWidget);
  });

  testWidgets('a room from another directory is joined through its server '
      'and then opened', (tester) async {
    directory = [_remoteClub];
    final (opened,) = await pumpPage(tester);

    await tester.tap(find.widgetWithText(FilledButton, 'Join'));
    await tester.pumpAndSettle();
    expect(joins.single.$1, '!club');
    expect(joins.single.$2, ['remote.example']);
    expect(find.byType(SnackBar), findsNothing);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Open'));
    await tester.pumpAndSettle();
    expect(await opened, '!club:remote.example');
  });

  testWidgets('a room joined before offers opening it', (tester) async {
    directory = [_joinedLounge];
    final (opened,) = await pumpPage(tester);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Open'));
    await tester.pumpAndSettle();
    expect(await opened, '!lounge:localhost');
  });
}
