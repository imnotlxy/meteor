import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/calls/start_call_page.dart';
import 'package:meteor/services/native/hub.dart';

const _rooms = [
  RoomSummary(id: '!lounge:localhost', name: 'Lounge'),
  RoomSummary(id: '!bob:localhost', name: 'Bob', isDirect: true),
  RoomSummary(id: '!club:localhost', name: 'Club', isSpace: true),
  RoomSummary(id: '!invite:localhost', name: 'Invite', isInvited: true),
];

const _carol = DirectChatUserEntry(
  displayName: 'Carol',
  mxid: '@carol:localhost',
);

void main() {
  late List<String> directChats;
  late CallTarget? picked;

  Future<void> pumpPage(
    WidgetTester tester, {
    Future<String> Function(String userId)? directChatWith,
  }) async {
    directChats = [];
    picked = null;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                picked = await Navigator.of(context).push<CallTarget>(
                  MaterialPageRoute(
                    builder: (_) => StartCallPage(
                      rooms: _rooms,
                      searchUsers: (query, {cancellation}) async => [_carol],
                      lookupUser: (query) async => null,
                      directChatWith:
                          directChatWith ??
                          (userId) async {
                            directChats.add(userId);
                            return '!carol:localhost';
                          },
                    ),
                  ),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('lists the chats to call in, not spaces nor invites', (
    tester,
  ) async {
    await pumpPage(tester);

    expect(find.text('Lounge'), findsOneWidget);
    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('Club'), findsNothing);
    expect(find.text('Invite'), findsNothing);
  });

  testWidgets('a chat row calls with the voice, its camera button with video', (
    tester,
  ) async {
    await pumpPage(tester);
    await tester.tap(find.text('Lounge'));
    await tester.pumpAndSettle();
    expect(picked, (roomId: '!lounge:localhost', video: false));

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Bob'),
        matching: find.byTooltip('Video call'),
      ),
    );
    await tester.pumpAndSettle();
    expect(picked, (roomId: '!bob:localhost', video: true));
  });

  testWidgets('a search finds chats by name and people in the directory', (
    tester,
  ) async {
    await pumpPage(tester);
    await tester.enterText(find.byType(SearchBar), 'lou');
    await tester.pumpAndSettle();

    expect(find.text('Lounge'), findsOneWidget);
    expect(find.text('Bob'), findsNothing);
    expect(find.text('Carol'), findsOneWidget);
  });

  testWidgets('calling a person calls in the direct chat with them', (
    tester,
  ) async {
    await pumpPage(tester);
    await tester.enterText(find.byType(SearchBar), 'carol');
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Carol'),
        matching: find.byTooltip('Video call'),
      ),
    );
    await tester.pumpAndSettle();

    expect(directChats, ['@carol:localhost']);
    expect(picked, (roomId: '!carol:localhost', video: true));
  });

  testWidgets('a direct chat that cannot be had keeps the page open', (
    tester,
  ) async {
    await pumpPage(
      tester,
      directChatWith: (userId) async => throw const HubException('no'),
    );
    await tester.enterText(find.byType(SearchBar), 'carol');
    await tester.pumpAndSettle();

    await tester.tap(find.text('Carol'));
    await tester.pumpAndSettle();

    expect(find.byType(StartCallPage), findsOneWidget);
    expect(picked, isNull);
  });
}
