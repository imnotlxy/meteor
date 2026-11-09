import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/discover_page.dart';
import 'package:meteor/pages/new_chat/own_knocks.dart';

import '../../support/test_settings.dart';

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

ChatMessage _message(String id, String body, int minute) => ChatMessage(
  id: id,
  eventId: id,
  senderId: '@bob:remote.example',
  senderName: 'Bob',
  body: body,
  timestamp: DateTime(2026, 1, 1, 10, minute),
);

void main() {
  late List<(String, List<String>)> joins;
  late List<DiscoverRoomEntry> directory;
  late List<(String, List<String>)> previews;
  late RoomPreview preview;
  late NavigatorState navigator;

  setUp(() {
    joins = [];
    directory = [];
    previews = [];
    preview = const RoomPreview();
  });

  /// Wraps what the page pops with, so awaiting the pump does not wait for
  /// the pop.
  Future<(Future<Object?>,)> pumpPage(WidgetTester tester) async {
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
            builder: (context) {
              navigator = Navigator.of(context);
              return const Scaffold();
            },
          ),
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
          previewRoom: (roomIdOrAlias, {via = const []}) async {
            previews.add((roomIdOrAlias, via));
            return preview;
          },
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

  Finder inPreview(Finder finder) =>
      find.descendant(of: find.byType(BottomSheet), matching: finder);

  testWidgets('tapping a room previews it rather than joining it', (
    tester,
  ) async {
    directory = [_remoteClub];
    preview = const RoomPreview(topic: 'Books, mostly', joinedMembers: 7);
    await pumpPage(tester);

    await tester.tap(find.widgetWithText(ListTile, 'Book Club'));
    await tester.pumpAndSettle();

    expect(joins, isEmpty);
    expect(previews.single.$1, '!club');
    expect(previews.single.$2, ['remote.example']);
    expect(inPreview(find.text('Book Club')), findsOneWidget);
    expect(inPreview(find.text('Books, mostly')), findsOneWidget);
    expect(inPreview(find.text('7 members')), findsOneWidget);
    expect(find.byKey(const ValueKey('room-preview-history')), findsNothing);
  });

  testWidgets('a room from another directory is joined from its preview '
      'through its server and then opened', (tester) async {
    directory = [_remoteClub];
    final (opened,) = await pumpPage(tester);

    await tester.tap(find.widgetWithText(ListTile, 'Book Club'));
    await tester.pumpAndSettle();
    await tester.tap(inPreview(find.widgetWithText(FilledButton, 'Join')));
    await tester.pumpAndSettle();

    expect(joins.single.$1, '!club');
    expect(joins.single.$2, ['remote.example']);
    expect(find.byType(SnackBar), findsNothing);
    expect(await opened, '!club:remote.example');
  });

  testWidgets('a room anyone may read shows its recent messages read-only', (
    tester,
  ) async {
    directory = [_remoteClub];
    preview = RoomPreview(
      joinedMembers: 2,
      history: [
        _message(r'$one', 'First words', 0),
        _message(r'$two', 'Second words', 1),
      ],
    );
    await pumpPage(tester);

    await tester.tap(find.widgetWithText(ListTile, 'Book Club'));
    await tester.pumpAndSettle();

    final history = find.byKey(const ValueKey('room-preview-history'));
    expect(history, findsOneWidget);
    expect(
      find.descendant(
        of: history,
        matching: find.textContaining('First words', findRichText: true),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: history,
        matching: find.textContaining('Second words', findRichText: true),
      ),
      findsOneWidget,
    );
    expect(
      tester
          .getTopLeft(find.textContaining('First words', findRichText: true))
          .dy,
      lessThan(
        tester
            .getTopLeft(find.textContaining('Second words', findRichText: true))
            .dy,
      ),
    );

    await tester.longPress(
      find.textContaining('Second words', findRichText: true),
    );
    await tester.pumpAndSettle();
    expect(find.text('Reply'), findsNothing);
    expect(find.text('Copy text'), findsNothing);
    expect(inPreview(find.byType(TextField)), findsNothing);
  });

  testWidgets('a room joined before offers opening it', (tester) async {
    directory = [_joinedLounge];
    final (opened,) = await pumpPage(tester);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Open'));
    await tester.pumpAndSettle();
    expect(await opened, '!lounge:localhost');
  });
}
