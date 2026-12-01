import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/chat_room/message_search_sender_picker.dart';
import 'package:meteor/pages/global_search_page.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/room_member_profiles.dart';

import '../support/fake_native.dart';
import '../support/fixed_rooms.dart';
import '../support/silent_native.dart';
import '../support/test_settings.dart';
import '../support/app_harness.dart';
import '../support/builders.dart';

typedef _Request = ({
  String query,
  MessageSearchFilter filter,
  bool useServerSearch,
  String? cursor,
});

GlobalMessageSearchResult _found(
  String id, {
  String room = '!tea:test',
  String sender = 'Bob',
}) => GlobalMessageSearchResult(
  roomId: room,
  message: chatMessage(
    id: id,
    senderId: '@${sender.toLowerCase()}:test',
    senderName: sender,
    body: 'meteor shower $id',
    timestamp: DateTime(2026, 1, 1),
  ),
);

GlobalMessageSearchPage _page(
  List<GlobalMessageSearchResult> results, {
  String? cursor,
  bool stored = false,
  bool skipped = false,
  bool restarted = false,
}) => GlobalMessageSearchPage(
  results: results,
  cursor: cursor,
  searchedStoredMessages: stored,
  skippedEncryptedRooms: skipped,
  restarted: restarted,
);

Finder _hit(String id) => find.textContaining(id, findRichText: true);

const _indexScope =
    'Encrypted rooms: only messages decrypted on this device are searched';
const _storedScope =
    'Other rooms: only messages loaded on this device are searched';
const _encryptedSkipped =
    'Encrypted rooms were not searched: their index cannot look for this';

RoomMemberProfile _person(String name) =>
    RoomMemberProfile(userId: '@${name.toLowerCase()}:test', displayName: name);

/// The people of the rooms in the order the device gives them, and a
/// directory that knows Carol too and one person no room has.
final _senders = MessageSearchSenders(
  load: (search) async => [
    for (final person in [_person('Carol'), _person('Bob'), _person('Me')])
      if (person.userId.contains(search.toLowerCase())) person,
  ],
  directory: (
    search: (query, cancellation) async => [
      for (final name in ['Carol', 'Caspar'])
        if (name.toLowerCase().contains(query.toLowerCase()))
          DirectChatUserEntry(
            displayName: name,
            mxid: '@${name.toLowerCase()}:test',
          ),
    ],
    lookup: (query) async => null,
  ),
);

/// The people of every room as the device answers: someone who spoke in
/// the tea room, whose membership lazy loading left out, and Carol.
MessageSearchSenders _sendersWithUnnamed(
  SyncEventsNative native,
  SearchSenderProfiles profiles,
) {
  native.responses['message_senders'] = (args) => [
    {
      'userId': '@quiet:test',
      'displayName': 'quiet',
      'avatarUrl': null,
      'profileRoomId': '!tea:test',
    },
    {
      'userId': '@carol:test',
      'displayName': 'Carol',
      'avatarUrl': null,
      'profileRoomId': null,
    },
  ];
  return MessageSearchSenders.ofAllRooms(AccountScope.forTesting.hub, profiles);
}

/// Holds the profile lookups back until the returned completer completes,
/// then finds the quiet one's name.
Completer<void> _lookUpQuiet(_Search search) {
  search.native.responses['room_member_profiles'] = (args) => {
    'profiles': [
      for (final userId in args['userIds']! as List)
        if (userId == '@quiet:test')
          {'userId': userId, 'displayName': 'Quinn', 'avatarUrl': null},
    ],
    'failedUserIds': <String>[],
  };
  return search.native.gates['room_member_profiles'] = Completer<void>();
}

Finder _offered(String name) => find.widgetWithText(CheckboxListTile, name);

Finder _chip(String label) => find.widgetWithText(FilterChip, label);

List<String> _senderIds(_Request request) => [
  for (final sender in request.filter.senders) sender.userId,
];

/// What the page asked of the native side, and what came of it.
class _Search {
  _Search(this.native);

  final SyncEventsNative native;
  final List<_Request> requests = [];
  int cancellations = 0;
  GlobalMessageSearchResult? opened;
  bool closed = false;

  /// The rooms the page names its results after.
  late final FixedRooms rooms;
}

/// Opens the page from a button, so that what it pops can be told, and
/// answers each search with the next of [answers]: a page, a [HubException]
/// to throw, or a [Completer] of either to answer later.
Future<_Search> _open(
  WidgetTester tester,
  List<Object> answers, {
  String initialQuery = 'meteor',
  bool useServerSearch = true,
  Future<void> Function()? cancel,
  bool staysSearching = false,
  double width = 800,
  MessageSearchSenders? senders,
  SyncEventsNative? native,
}) async {
  useViewSize(tester, Size(width, 600));
  native ??= SyncEventsNative();
  MeteorNative.instanceForTesting = native;
  addTearDown(() => MeteorNative.instanceForTesting = null);
  final settings = testSettings();
  if (!useServerSearch) {
    await tester.runAsync(() => settings.setUseServerMessageSearch(false));
  }
  final search = _Search(native);
  final rooms = search.rooms = FixedRooms(const {
    '!tea:test': RoomSummary(id: '!tea:test', name: 'Tea room'),
  });
  addTearDown(rooms.dispose);
  await pumpApp(
    tester,
    Builder(
      builder: (context) => TextButton(
        child: const Text('open'),
        onPressed: () async {
          search.opened = await Navigator.of(context)
              .push<GlobalMessageSearchResult>(
                MaterialPageRoute(
                  builder: (context) => GlobalSearchPage(
                    initialQuery: initialQuery,
                    rooms: rooms,
                    senders: senders ?? _senders,
                    cancelSearch: cancel ?? () async => search.cancellations++,
                    searchMessages:
                        ({
                          required String query,
                          required MessageSearchFilter filter,
                          required int limit,
                          required bool useServerSearch,
                          String? cursor,
                        }) async {
                          var answer = answers[search.requests.length];
                          search.requests.add((
                            query: query,
                            filter: filter,
                            useServerSearch: useServerSearch,
                            cursor: cursor,
                          ));
                          if (answer is Completer<Object>) {
                            answer = await answer.future;
                          }
                          return switch (answer) {
                            final GlobalMessageSearchPage page => page,
                            final HubException exception => throw exception,
                            _ => throw StateError('$answer is no answer'),
                          };
                        },
                  ),
                ),
              );
          search.closed = true;
        },
      ),
    ),
    settings: settings,
  );
  await tester.tap(find.text('open'));
  if (staysSearching) {
    // The progress indicator never settles.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  } else {
    await tester.pumpAndSettle();
  }
  return search;
}

const _serverDown = HubException('down', code: HubErrorCode.server);
const _offline = HubException('offline', code: HubErrorCode.network);

void main() {
  testWidgets('a result names its room and sender and marks the word', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one'), _found(r'$two', room: '!gone:test')]),
    ]);

    expect(search.requests.single, (
      query: 'meteor',
      filter: MessageSearchFilter.none,
      useServerSearch: true,
      cursor: null,
    ));
    expect(find.text('Tea room'), findsOneWidget);
    expect(find.text('!gone:test'), findsOneWidget);
    expect(find.text('Bob'), findsNWidgets(2));
    final snippet = tester.widget<RichText>(_hit(r'$one')).text as TextSpan;
    final marked = snippet.children!.cast<TextSpan>().firstWhere(
      (span) => span.text == 'meteor',
    );
    expect(marked.style?.backgroundColor, isNotNull);
    expect(find.text(_indexScope), findsOneWidget);
    expect(find.text(_storedScope), findsNothing);
  });

  testWidgets('a result follows its room: renamed, it shows the new name, '
      'and one that gets listed shows its name', (tester) async {
    final search = await _open(tester, [
      _page([_found(r'$one'), _found(r'$two', room: '!gone:test')]),
    ]);

    search.rooms.put(const RoomSummary(id: '!tea:test', name: 'Tea house'));
    await tester.pump();
    expect(find.text('Tea house'), findsOneWidget);
    expect(find.text('Tea room'), findsNothing);

    search.rooms.put(const RoomSummary(id: '!gone:test', name: 'Back again'));
    await tester.pump();
    expect(find.text('Back again'), findsOneWidget);
    expect(find.text('!gone:test'), findsNothing);
  });

  testWidgets('tapping a result closes the page with it', (tester) async {
    final search = await _open(tester, [
      _page([_found(r'$one'), _found(r'$two')]),
    ]);

    await tester.tap(_hit(r'$two'));
    await tester.pumpAndSettle();

    expect(search.opened?.roomId, '!tea:test');
    expect(search.opened?.message.id, r'$two');
    expect(search.cancellations, 0);
  });

  testWidgets('the arrow keys and Enter open a result', (tester) async {
    final search = await _open(tester, [
      _page([_found(r'$one'), _found(r'$two')]),
    ]);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(search.opened?.message.id, r'$two');
  });

  testWidgets('the cursor of a page gets the next, which is appended', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one')], cursor: 'run1'),
      _page([_found(r'$two')]),
    ]);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();

    expect(search.requests.map((request) => request.cursor), [null, 'run1']);
    expect(_hit(r'$one'), findsOneWidget);
    expect(_hit(r'$two'), findsOneWidget);
    expect(find.text('Continue searching'), findsNothing);
  });

  testWidgets('a page of the search started over replaces what was found', (
    tester,
  ) async {
    await _open(tester, [
      _page([for (var i = 0; i < 25; i++) _found('\$a$i')], cursor: 'run1'),
      _page([
        _found(r'$first'),
        for (var i = 0; i < 25; i++) _found('\$b$i'),
      ], restarted: true),
    ]);

    await tester.drag(find.byType(ListView), const Offset(0, -5000));
    await tester.pumpAndSettle();

    expect(_hit(r'$a'), findsNothing);
    expect(_hit(r'$first'), findsOneWidget);
  });

  testWidgets('a search started over forgets the result the keys chose', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one')], cursor: 'run1'),
      _page([_found(r'$other')], restarted: true),
    ]);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(_hit(r'$other'), findsOneWidget);
    expect(search.closed, isFalse);
  });

  testWidgets('scrolling to the end loads the next page', (tester) async {
    final search = await _open(tester, [
      _page([for (var i = 0; i < 25; i++) _found('\$a$i')], cursor: 'run1'),
      _page([_found(r'$last')]),
    ]);

    await tester.drag(find.byType(ListView), const Offset(0, -5000));
    await tester.pumpAndSettle();

    expect(search.requests.map((request) => request.cursor), [null, 'run1']);
  });

  testWidgets('a page that failed is asked for again with its cursor', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one')], cursor: 'run1'),
      _offline,
      _page([_found(r'$two')]),
    ]);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();
    expect(_hit(r'$one'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(search.requests.map((request) => request.cursor), [
      null,
      'run1',
      'run1',
    ]);
    expect(_hit(r'$two'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a search the server cannot run can go on on the device', (
    tester,
  ) async {
    final search = await _open(tester, [
      _serverDown,
      _page([_found(r'$one')], stored: true),
    ]);

    await tester.tap(find.text('Search on this device'));
    await tester.pumpAndSettle();

    expect(search.requests.map((request) => request.useServerSearch), [
      true,
      false,
    ]);
    expect(_hit(r'$one'), findsOneWidget);
    expect(find.text(_storedScope), findsOneWidget);
  });

  testWidgets('being offline does not offer the device instead', (
    tester,
  ) async {
    await _open(tester, [_offline]);

    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Search on this device'), findsNothing);
  });

  testWidgets('with server search off the server is not asked', (tester) async {
    final search = await _open(tester, [
      _page([], stored: true),
    ], useServerSearch: false);

    expect(search.requests.single.useServerSearch, isFalse);
    expect(find.text('No messages found'), findsOneWidget);
    expect(find.text('Search on this device'), findsNothing);
    expect(find.text(_storedScope), findsOneWidget);
  });

  testWidgets('nothing found on the server offers the device', (tester) async {
    await _open(tester, [_page([])]);

    expect(find.text('No messages found'), findsOneWidget);
    expect(find.text('Search on this device'), findsOneWidget);
  });

  testWidgets('encrypted rooms left out are told of', (tester) async {
    await _open(tester, [
      _page([_found(r'$one')], skipped: true),
    ]);

    expect(find.text(_encryptedSkipped), findsOneWidget);
    expect(find.text(_indexScope), findsNothing);
  });

  testWidgets('without a query nothing is searched', (tester) async {
    final search = await _open(tester, [], initialQuery: '');

    expect(search.requests, isEmpty);
    expect(
      find.text('Type a keyword to search the messages of all your rooms'),
      findsOneWidget,
    );
    expect(find.text('Sender'), findsOneWidget);
    expect(find.text('Date'), findsOneWidget);
    expect(
      tester.testTextInput.hasAnyClients,
      isTrue,
      reason: 'the query can be typed right away',
    );
  });

  testWidgets('a new query stops the search in flight before it starts', (
    tester,
  ) async {
    final first = Completer<Object>();
    final cancelled = Completer<void>();
    var cancellations = 0;
    final search = await _open(
      tester,
      [
        first,
        _page([_found(r'$comet')]),
      ],
      cancel: () {
        cancellations++;
        return cancelled.future;
      },
      staysSearching: true,
    );
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'comet');
    await tester.pump(const Duration(milliseconds: 300));
    expect(cancellations, 1);
    expect(search.requests, hasLength(1));

    cancelled.complete();
    await tester.pumpAndSettle();
    expect(search.requests.last.query, 'comet');

    first.complete(_page([_found(r'$stale')]));
    await tester.pumpAndSettle();
    expect(_hit(r'$comet'), findsOneWidget);
    expect(_hit(r'$stale'), findsNothing);
  });

  group('a new query while results show', () {
    /// The word marked in the snippet of [id].
    List<String> markedIn(WidgetTester tester, String id) {
      final snippet = tester.widget<RichText>(_hit(id)).text as TextSpan;
      return [
        for (final span in snippet.children!.cast<TextSpan>())
          if (span.style?.backgroundColor != null) span.text!,
      ];
    }

    double barOpacity(WidgetTester tester) => tester
        .widget<FadeTransition>(
          find
              .ancestor(
                of: find.byType(LinearProgressIndicator),
                matching: find.byType(FadeTransition),
              )
              .first,
        )
        .opacity
        .value;

    testWidgets('keeps them, marked for the query they answer, under a bar '
        'that waits before it shows, until its own arrive', (tester) async {
      final comet = Completer<Object>();
      final search = await _open(tester, [
        _page([_found(r'$one')]),
        comet,
      ]);

      await tester.enterText(find.byType(TextField), 'comet');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(search.requests.last.query, 'comet');
      expect(_hit(r'$one'), findsOneWidget);
      expect(markedIn(tester, r'$one'), ['meteor']);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(barOpacity(tester), 0);

      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 100));
      expect(barOpacity(tester), greaterThan(0));
      expect(_hit(r'$one'), findsOneWidget);

      comet.complete(
        _page([
          GlobalMessageSearchResult(
            roomId: '!tea:test',
            message: chatMessage(
              id: r'$c1',
              senderId: '@bob:test',
              senderName: 'Bob',
              body: r'a comet $c1',
              timestamp: DateTime(2026, 1, 1),
            ),
          ),
        ]),
      );
      await tester.pumpAndSettle();
      expect(_hit(r'$one'), findsNothing);
      expect(markedIn(tester, r'$c1'), ['comet']);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    });

    testWidgets('keeps them while the query is typed on, and drops what a '
        'query typed over answers late', (tester) async {
      final come = Completer<Object>();
      final comet = Completer<Object>();
      final search = await _open(tester, [
        _page([_found(r'$one')]),
        come,
        comet,
      ]);

      await tester.enterText(find.byType(TextField), 'come');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'comet');
      await tester.pump();
      expect(_hit(r'$one'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(search.requests.map((request) => request.query), [
        'meteor',
        'come',
        'comet',
      ]);
      expect(_hit(r'$one'), findsOneWidget);

      come.complete(_page([_found(r'$late')]));
      await tester.pump();
      expect(_hit(r'$late'), findsNothing);
      expect(_hit(r'$one'), findsOneWidget);

      comet.complete(_page([_found(r'$two')]));
      await tester.pumpAndSettle();
      expect(_hit(r'$one'), findsNothing);
      expect(_hit(r'$two'), findsOneWidget);
    });

    testWidgets('says when it finds nothing', (tester) async {
      await _open(tester, [
        _page([_found(r'$one')]),
        _page(const []),
      ]);

      await tester.enterText(find.byType(TextField), 'comet');
      await tester.pumpAndSettle();
      expect(_hit(r'$one'), findsNothing);
      expect(find.text('No messages found'), findsOneWidget);
    });

    testWidgets('says when it fails', (tester) async {
      await _open(tester, [
        _page([_found(r'$one')]),
        _offline,
      ]);

      await tester.enterText(find.byType(TextField), 'comet');
      await tester.pumpAndSettle();
      expect(_hit(r'$one'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.byIcon(Icons.refresh_rounded), findsOneWidget);
    });

    testWidgets('an emptied query drops them', (tester) async {
      await _open(tester, [
        _page([_found(r'$one')]),
      ]);

      await tester.enterText(find.byType(TextField), '');
      await tester.pumpAndSettle();
      expect(_hit(r'$one'), findsNothing);
      expect(
        find.text('Type a keyword to search the messages of all your rooms'),
        findsOneWidget,
      );
    });
  });

  testWidgets('closing the page stops the search in flight', (tester) async {
    final search = await _open(tester, [
      Completer<Object>(),
    ], staysSearching: true);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(search.closed, isTrue);
    expect(search.opened, isNull);
    expect(search.cancellations, 1);
  });

  testWidgets('a search that ended is not cancelled on closing', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one')]),
    ]);

    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(search.cancellations, 0);
  });

  testWidgets('the senders picked are searched for and named on the chip', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one')]),
      _page([_found(r'$two', sender: 'Carol')]),
      _page([_found(r'$three')]),
      _page([_found(r'$four')]),
    ]);

    await tester.tap(find.text('Sender'));
    await tester.pumpAndSettle();
    expect(
      tester.widgetList<CheckboxListTile>(find.byType(CheckboxListTile)).map((
        tile,
      ) {
        return (tile.title! as Text).data;
      }),
      ['Carol', 'Bob', 'Me'],
      reason: 'in the order the device tells of, the user among them',
    );
    await tester.tap(_offered('Carol'));
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();

    expect(_senderIds(search.requests.last), ['@carol:test']);
    expect(search.requests.last.cursor, isNull);
    expect(_hit(r'$one'), findsNothing);
    expect(_hit(r'$two'), findsOneWidget);
    expect(
      find.descendant(of: _chip('Carol'), matching: find.byType(Avatar)),
      findsOneWidget,
      reason: 'one person is shown with their avatar',
    );

    await tester.tap(_chip('Carol'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<CheckboxListTile>(_offered('Carol')).value,
      isTrue,
      reason: 'the picker opens with who is picked',
    );
    await tester.tap(_offered('Me'));
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();

    expect(_senderIds(search.requests.last), ['@carol:test', '@me:test']);
    expect(_chip('Carol +1'), findsOneWidget);
    expect(
      find.descendant(of: _chip('Carol +1'), matching: find.byType(Avatar)),
      findsNothing,
    );

    await tester.tap(find.text('Clear filters'));
    await tester.pumpAndSettle();

    expect(search.requests, hasLength(4));
    expect(search.requests.last.filter.isEmpty, isTrue);
    expect(_chip('Sender'), findsOneWidget);
  });

  testWidgets('the directory adds who no room has, each person once', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one')]),
      _page([]),
    ]);
    await tester.tap(find.text('Sender'));
    await tester.pumpAndSettle();
    expect(_offered('Caspar'), findsNothing);

    await tester.enterText(
      find.descendant(
        of: find.byType(MessageSearchSenderPicker),
        matching: find.byType(TextField),
      ),
      'ca',
    );
    await tester.pumpAndSettle(const Duration(milliseconds: 300));

    expect(_offered('Carol'), findsOneWidget);
    expect(_offered('Caspar'), findsOneWidget);
    expect(_offered('Bob'), findsNothing);

    await tester.tap(_offered('Caspar'));
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();

    expect(_senderIds(search.requests.last), ['@caspar:test']);

    await tester.tap(_chip('Caspar'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<CheckboxListTile>(_offered('Caspar')).value,
      isTrue,
      reason: 'who was picked stays offered without a search',
    );
  });

  testWidgets('who is known only by user id is named once looked up', (
    tester,
  ) async {
    final native = SyncEventsNative();
    final profiles = SearchSenderProfiles(AccountScope.forTesting);
    addTearDown(profiles.dispose);
    final search = await _open(
      tester,
      [
        _page([_found(r'$one')]),
        _page([_found(r'$two')]),
      ],
      senders: _sendersWithUnnamed(native, profiles),
      native: native,
    );
    final lookup = _lookUpQuiet(search);

    await tester.tap(find.text('Sender'));
    await tester.pumpAndSettle();
    expect(_offered('quiet'), findsOneWidget);
    expect(search.native.argsOf('room_member_profiles'), [
      {
        'roomId': '!tea:test',
        'userIds': ['@quiet:test'],
      },
    ], reason: 'only the one without a membership, where they spoke');

    lookup.complete();
    await tester.pumpAndSettle();
    expect(_offered('Quinn'), findsOneWidget);
    await tester.tap(_offered('Quinn'));
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(_chip('Quinn'), findsOneWidget);

    await tester.tap(_chip('Quinn'));
    await tester.pumpAndSettle();
    expect(_offered('Quinn'), findsOneWidget);
    expect(
      search.native.argsOf('room_member_profiles'),
      hasLength(1),
      reason: 'the page keeps what it looked up',
    );
  });

  testWidgets('a lookup that failed is not asked again by the page', (
    tester,
  ) async {
    final native = SyncEventsNative();
    final profiles = SearchSenderProfiles(AccountScope.forTesting);
    addTearDown(profiles.dispose);
    final search = await _open(
      tester,
      [
        _page([_found(r'$one')]),
      ],
      senders: _sendersWithUnnamed(native, profiles),
      native: native,
    );
    native.responses['room_member_profiles'] = commandFailure(
      'offline',
      'network',
    );

    await tester.tap(find.text('Sender'));
    await tester.pumpAndSettle();
    expect(native.argsOf('room_member_profiles'), hasLength(1));

    await tester.enterText(
      find.descendant(
        of: find.byType(MessageSearchSenderPicker),
        matching: find.byType(TextField),
      ),
      'q',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sender'));
    await tester.pumpAndSettle();

    expect(_offered('quiet'), findsOneWidget);
    expect(
      search.native.argsOf('room_member_profiles'),
      hasLength(1),
      reason: 'neither searching nor opening the picker again asks again',
    );
  });

  testWidgets('the chip names a sender picked before the lookup ended', (
    tester,
  ) async {
    final native = SyncEventsNative();
    final profiles = SearchSenderProfiles(AccountScope.forTesting);
    addTearDown(profiles.dispose);
    final search = await _open(
      tester,
      [
        _page([_found(r'$one')]),
        _page([_found(r'$two')]),
      ],
      senders: _sendersWithUnnamed(native, profiles),
      native: native,
    );
    final lookup = _lookUpQuiet(search);

    await tester.tap(find.text('Sender'));
    await tester.pumpAndSettle();
    await tester.tap(_offered('quiet'));
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(_chip('quiet'), findsOneWidget);

    lookup.complete();
    await tester.pumpAndSettle();
    expect(_chip('Quinn'), findsOneWidget);
    expect(search.requests, hasLength(2), reason: 'a name is no new search');
  });

  testWidgets('the senders are picked in a sheet when narrow, else a dialog', (
    tester,
  ) async {
    await _open(tester, [
      _page([_found(r'$one')]),
    ], width: 500);
    await tester.tap(find.text('Sender'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    tester.view.physicalSize = const Size(1000, 600);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sender'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);
  });

  testWidgets('the menu of a result searches for its sender only', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one'), _found(r'$two', sender: 'Carol')]),
      _page([_found(r'$two', sender: 'Carol')]),
    ]);

    await tester.tap(_hit(r'$two'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Only messages from this person'));
    await tester.pumpAndSettle();

    expect(search.closed, isFalse);
    expect(search.requests, hasLength(2));
    expect(_senderIds(search.requests.last), ['@carol:test']);
    expect(search.requests.last.query, 'meteor');
    expect(_chip('Carol'), findsOneWidget);

    await tester.tap(_hit(r'$two'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(
      find.text('Only messages from this person'),
      findsNothing,
      reason: 'the search is already for them alone',
    );
    expect(search.closed, isFalse);
  });

  testWidgets('a long press on a result opens its menu too', (tester) async {
    final search = await _open(tester, [
      _page([_found(r'$one')]),
      _page([_found(r'$one')]),
    ]);

    await tester.longPress(_hit(r'$one'));
    await tester.pumpAndSettle();
    expect(search.closed, isFalse);
    await tester.tap(find.text('Only messages from this person'));
    await tester.pumpAndSettle();

    expect(_senderIds(search.requests.last), ['@bob:test']);
  });

  testWidgets('a sender picked stops the search in flight before the next', (
    tester,
  ) async {
    final cancelled = Completer<void>();
    final search = await _open(
      tester,
      [
        Completer<Object>(),
        _page([_found(r'$two', sender: 'Carol')]),
      ],
      cancel: () => cancelled.future,
      staysSearching: true,
    );

    await tester.tap(find.text('Sender'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(_offered('Carol'));
    await tester.tap(find.text('Apply'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(search.requests, hasLength(1));

    cancelled.complete();
    await tester.pumpAndSettle();
    expect(_senderIds(search.requests.last), ['@carol:test']);
    expect(_hit(r'$two'), findsOneWidget);
  });
}
