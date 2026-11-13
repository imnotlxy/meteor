import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_log.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/calls/calls_pane.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';

const _lounge = '!lounge:localhost';
const _bob = '!bob:localhost';
const _me = '@me:localhost';

final _today = DateTime.now();

Map<String, Object?> _entry(
  String eventId, {
  String roomId = _bob,
  String outcome = 'missed',
  bool outgoing = false,
  String intent = 'audio',
  int minutesAgo = 0,
  int? lastedSeconds,
  bool open = false,
  List<String>? participants,
}) {
  participants ??= [if (outcome == 'ended') _me, '@bob:localhost'];
  final startedAt = DateTime(
    _today.year,
    _today.month,
    _today.day,
  ).add(Duration(hours: 12, minutes: -minutesAgo));
  return {
    'roomId': roomId,
    'eventId': eventId,
    'call': {
      'intent': intent,
      'outcome': outcome,
      'isOutgoing': outgoing,
      'isOpen': open,
      'startedAtMillis': startedAt.millisecondsSinceEpoch,
      if (lastedSeconds != null)
        'endedAtMillis': startedAt
            .add(Duration(seconds: lastedSeconds))
            .millisecondsSinceEpoch,
      'participants': [
        for (final userId in participants)
          {
            'userId': userId,
            'name': userId.substring(1, 4),
            'isMe': userId == _me,
          },
      ],
      'decliners': <Object>[],
    },
  };
}

Map<String, Object?> _session(
  String roomId, {
  List<String> participants = const [],
  String own = 'idle',
}) => {
  'roomId': roomId,
  'slot': {'status': 'open', 'canOpen': false},
  'mediaEncrypted': true,
  'participants': [
    for (final userId in participants)
      {
        'userId': userId,
        'deviceId': 'DEVICE',
        'memberId': '$userId:DEVICE',
        'intent': 'audio',
        'livekitIdentities': <String>[],
        'isOwnDevice': false,
        'joinedAtMillis': _today.millisecondsSinceEpoch,
      },
  ],
  'own': {'state': own},
  'canJoin': true,
  'membership': {
    'mayPublish': true,
    'membersMayPublish': true,
    'canOpenToMembers': false,
  },
};

const _rooms = {
  _bob: RoomSummary(id: _bob, name: 'Bob', isDirect: true),
  _lounge: RoomSummary(id: _lounge, name: 'Lounge'),
};

void main() {
  late FakeNative native;
  late List<Object?> log;
  late List<Object?> ongoing;
  late List<(String, bool)> calls;
  late List<CallLogEntry> opened;
  late List<String> openedRooms;
  late int startCalls;

  setUp(() {
    log = [];
    ongoing = [];
    calls = [];
    opened = [];
    openedRooms = [];
    startCalls = 0;
    native = FakeNative(
      responses: {
        'call_log': (Map<String, Object?> args) => {
          'entries': [
            for (final entry in log.cast<Map<String, Object?>>())
              if (args['missedOnly'] != true ||
                  (entry['call']! as Map)['outcome'] == 'missed')
                entry,
          ],
          'hasMore': false,
        },
        'ongoing_calls': (Map<String, Object?> args) => ongoing,
        'room_member_profiles': {
          'profiles': <Object>[],
          'failedUserIds': <String>[],
        },
      },
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPane(WidgetTester tester, {bool dark = false}) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        theme: ThemeData(brightness: dark ? Brightness.dark : Brightness.light),
        home: Scaffold(
          body: CallsPane(
            roomOf: (roomId) => _rooms[roomId],
            isTwoPane: false,
            startsFromHeader: true,
            onOpenCall: opened.add,
            onOpenRoom: openedRooms.add,
            onStartCall: () => startCalls++,
            onOpenSettings: () {},
            call: (context, roomId, video) async => calls.add((roomId, video)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('calls in a row that repeat each other show as one row', (
    tester,
  ) async {
    log = [
      _entry(r'$m2', minutesAgo: 1),
      _entry(r'$m1', minutesAgo: 5),
      _entry(r'$in', outcome: 'ended', minutesAgo: 30, lastedSeconds: 65),
    ];
    await pumpPane(tester);

    expect(find.text('Today'), findsOneWidget);
    expect(find.text('Bob (2)'), findsOneWidget);
    expect(find.text('Bob'), findsOneWidget);
    expect(find.textContaining('Missed voice call'), findsOneWidget);
    expect(find.textContaining('Incoming voice call'), findsOneWidget);
    expect(find.textContaining('1:05'), findsOneWidget);
  });

  testWidgets('a missed call reads in the error color', (tester) async {
    log = [
      _entry(r'$missed'),
      _entry(r'$ended', outcome: 'ended', roomId: _lounge, minutesAgo: 9),
    ];
    await pumpPane(tester);
    final error = Theme.of(tester.element(find.byType(CallsPane)))
        .colorScheme
        .error;

    Color? colorOf(String text) =>
        tester.widget<Text>(find.textContaining(text)).style?.color;
    expect(colorOf('Missed voice call'), error);
    expect(colorOf('Incoming voice call'), isNot(error));
  });

  testWidgets('a call still ringing is not missed yet', (tester) async {
    log = [
      _entry(r'$ringing', open: true),
      _entry(
        r'$calling',
        outcome: 'noAnswer',
        outgoing: true,
        open: true,
        participants: [_me],
      ),
    ];
    await pumpPane(tester);
    final error = Theme.of(tester.element(find.byType(CallsPane)))
        .colorScheme
        .error;

    expect(find.textContaining('Missed voice call'), findsNothing);
    final ringing = find.textContaining('Voice call in progress');
    expect(tester.widget<Text>(ringing).style?.color, isNot(error));
    expect(find.textContaining('Outgoing voice call'), findsOneWidget);
  });

  testWidgets('a call the user was not in reads as a call', (tester) async {
    log = [
      _entry(r'$theirs', outcome: 'ended', participants: ['@bob:localhost']),
    ];
    await pumpPane(tester);

    expect(find.textContaining('Incoming'), findsNothing);
    expect(find.textContaining('Voice call'), findsOneWidget);
    expect(find.byIcon(Icons.call_received), findsNothing);
  });

  testWidgets('a group call tells how many took part', (tester) async {
    log = [
      _entry(
        r'$group',
        roomId: _lounge,
        outcome: 'ended',
        participants: ['@ann:localhost', '@bob:localhost', '@cat:localhost'],
      ),
      _entry(r'$direct', outcome: 'ended', minutesAgo: 9),
    ];
    await pumpPane(tester);

    expect(find.textContaining('3 people'), findsOneWidget);
    expect(find.textContaining('1 person'), findsNothing);
  });

  testWidgets('the missed filter and the search ask the log for them', (
    tester,
  ) async {
    log = [
      _entry(r'$missed'),
      _entry(r'$ended', outcome: 'ended', roomId: _lounge, minutesAgo: 9),
    ];
    await pumpPane(tester);

    await tester.tap(find.text('Missed'));
    await tester.pumpAndSettle();
    expect(native.argsOf('call_log').last['missedOnly'], isTrue);
    expect(find.text('Lounge'), findsNothing);

    await tester.enterText(find.byType(SearchBar), 'loun');
    await tester.pumpAndSettle();
    expect(native.argsOf('call_log').last['query'], 'loun');
    expect(native.argsOf('call_log').last['missedOnly'], isTrue);

    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    expect(native.argsOf('call_log').last['missedOnly'], isFalse);
  });

  testWidgets('a row opens its call, and its button calls back', (
    tester,
  ) async {
    log = [
      _entry(r'$video', intent: 'video', outcome: 'ended', outgoing: true),
    ];
    await pumpPane(tester);

    await tester.tap(find.text('Bob'));
    expect(opened.single.eventId, r'$video');

    await tester.tap(find.byTooltip('Call back'));
    expect(calls, [(_bob, true)]);
  });

  testWidgets('the menu of a row removes all its calls from the log', (
    tester,
  ) async {
    log = [_entry(r'$m2'), _entry(r'$m1', minutesAgo: 5)];
    await pumpPane(tester);

    final gesture = await tester.startGesture(
      tester.getCenter(find.text('Bob (2)')),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('Call back (voice)'), findsOneWidget);
    expect(find.text('Call back (video)'), findsOneWidget);
    expect(find.text('Open room'), findsOneWidget);
    await tester.tap(find.text('Remove from call log'));
    await tester.pumpAndSettle();

    expect(native.argsOf('hide_call_log_entry'), [
      {'roomId': _bob, 'eventId': r'$m2'},
      {'roomId': _bob, 'eventId': r'$m1'},
    ]);
    expect(find.text('Bob (2)'), findsNothing);
  });

  testWidgets('the menu calls back with the camera and opens the room', (
    tester,
  ) async {
    log = [_entry(r'$m')];
    await pumpPane(tester);

    Future<void> choose(String action) async {
      await tester.longPress(find.text('Bob'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
    }

    await choose('Call back (video)');
    await choose('Open room');
    expect(calls, [(_bob, true)]);
    expect(openedRooms, [_bob]);
  });

  testWidgets('calls going on show on top, the own one first', (tester) async {
    ongoing = [
      _session(_bob, participants: ['@ann:localhost', '@cat:localhost']),
      _session(_lounge, participants: ['@bob:localhost'], own: 'joined'),
    ];
    log = [_entry(r'$m', minutesAgo: 30)];
    await pumpPane(tester);

    expect(find.text('Ongoing'), findsOneWidget);
    expect(find.text('Voice call · 2 people'), findsOneWidget);
    final returnButton = find.text('Return to call');
    final join = find.text('Join');
    expect(returnButton, findsOneWidget);
    expect(
      tester.getTopLeft(returnButton).dy,
      lessThan(tester.getTopLeft(join).dy),
    );

    await tester.tap(join);
    expect(calls, [(_bob, false)]);
  });

  testWidgets('a call that ends leaves the calls going on', (tester) async {
    ongoing = [
      _session(_lounge, participants: ['@ann:localhost']),
    ];
    await pumpPane(tester);
    expect(find.text('Ongoing'), findsOneWidget);

    native.emit('call_session', _session(_lounge));
    await tester.pumpAndSettle();

    expect(find.text('Ongoing'), findsNothing);
  });

  testWidgets('a change of the log reads it again', (tester) async {
    await pumpPane(tester);
    expect(find.text('No calls yet'), findsOneWidget);

    log = [_entry(r'$new')];
    native.emit('call_log_changed', {'unseenMissed': 1});
    await tester.pumpAndSettle();

    expect(find.text('Bob'), findsOneWidget);
  });

  testWidgets('an empty log offers to start a call', (tester) async {
    await pumpPane(tester);

    expect(find.text('No calls yet'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Start a call'));
    await tester.tap(find.byTooltip('Start a call'));
    expect(startCalls, 2);
  });
}
