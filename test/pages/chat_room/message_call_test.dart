import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/chat_call.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/call/call_scope.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../call/call_fakes.dart' show CallHarness;

const _roomId = '!room:localhost';
const _me = ChatCallParticipant(
  userId: '@me:localhost',
  name: 'Me',
  isMe: true,
);
const _carol = ChatCallParticipant(userId: '@carol:localhost', name: 'Carol');
const _dave = ChatCallParticipant(userId: '@dave:localhost', name: 'Dave');

final _startedAt = DateTime(2026, 11, 8, 14, 5);

ChatMessage _message(ChatCall call, {bool isMe = false}) => ChatMessage(
  id: 'call',
  eventId: r'$call',
  senderId: isMe ? _me.userId : _carol.userId,
  senderName: isMe ? 'Me' : 'Carol',
  body: '',
  timestamp: call.startedAt,
  isMe: isMe,
  content: CallContent(call),
);

Map<String, Object?> _session({
  List<String> participants = const [],
  OwnCallState own = OwnCallState.idle,
}) => {
  'roomId': _roomId,
  'slot': {'status': 'open', 'canOpen': false},
  'mediaEncrypted': false,
  'participants': [
    for (final userId in participants)
      {
        'userId': userId,
        'deviceId': 'DEVICE',
        'memberId': '$userId:DEVICE',
        'livekitIdentities': <String>[],
        'isOwnDevice': false,
        'joinedAtMillis': _startedAt.millisecondsSinceEpoch,
      },
  ],
  'own': {'state': own.name},
  'canJoin': true,
  'membership': {
    'mayPublish': true,
    'membersMayPublish': true,
    'canOpenToMembers': false,
  },
};

void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative(responses: {'call_session': _session()});
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpTile(
    WidgetTester tester,
    ChatCall call, {
    bool isMe = false,
    Locale locale = const Locale('en'),
    CallHarness? calls,
    VoidCallback? showCallScreen,
  }) async {
    Widget tile = MessageCallTile(
      roomId: _roomId,
      message: _message(call, isMe: isMe),
      call: call,
      textStyle: const TextStyle(fontSize: 13),
    );
    if (calls != null) {
      tile = CallScope(
        center: calls.center,
        showCallScreen: showCallScreen ?? () {},
        placement: CallScreenPlacement(),
        offersCalls: calls.center.enabled,
        child: tile,
      );
    }
    await tester.pumpWidget(
      MaterialApp(
        locale: locale,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: Scaffold(body: tile),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('an answered call tells who started it, when and how long', (
    tester,
  ) async {
    await pumpTile(
      tester,
      ChatCall(
        intent: CallIntent.video,
        outcome: ChatCallOutcome.ended,
        startedAt: _startedAt,
        endedAt: _startedAt.add(const Duration(minutes: 3, seconds: 7)),
        participants: const [_carol, _me, _dave],
      ),
    );

    expect(find.text('Video call'), findsOneWidget);
    expect(find.textContaining('Started by Carol · 14:05 · 3:07'), findsOne);
    expect(find.text('With You, Dave'), findsOneWidget);
    expect(find.text('Join'), findsNothing);
    expect(native.commandNames, isNot(contains('call_session')));
  });

  testWidgets('a missed call is told apart from the others', (tester) async {
    await pumpTile(
      tester,
      ChatCall(
        intent: CallIntent.audio,
        outcome: ChatCallOutcome.missed,
        startedAt: _startedAt,
        endedAt: _startedAt.add(const Duration(seconds: 30)),
        participants: const [_carol],
      ),
    );

    expect(find.text('Missed voice call'), findsOneWidget);
    expect(find.text('Started by Carol · 14:05'), findsOneWidget);
    expect(find.byIcon(Icons.call_missed_rounded), findsOneWidget);
    final title = tester.widget<Text>(find.text('Missed voice call'));
    final context = tester.element(find.text('Missed voice call'));
    expect(title.style?.color, Theme.of(context).colorScheme.error);
  });

  testWidgets('a call the user declined reads as declined', (tester) async {
    await pumpTile(
      tester,
      ChatCall(
        intent: CallIntent.video,
        outcome: ChatCallOutcome.declined,
        startedAt: _startedAt,
      ),
      locale: const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );

    expect(find.text('已拒绝视频通话'), findsOneWidget);
    expect(find.textContaining('由 Carol 发起'), findsOneWidget);
  });

  testWidgets('a call the others declined names them', (tester) async {
    await pumpTile(
      tester,
      ChatCall(
        intent: CallIntent.audio,
        outcome: ChatCallOutcome.declinedByOthers,
        isOutgoing: true,
        startedAt: _startedAt,
        participants: const [_me],
        decliners: const [_carol],
      ),
      isMe: true,
    );

    expect(find.text('Voice call declined'), findsOneWidget);
    expect(find.textContaining('Started by you'), findsOneWidget);
    expect(find.text('Declined by Carol'), findsOneWidget);
  });

  testWidgets('an open call nobody is in any more shows how it went', (
    tester,
  ) async {
    await pumpTile(
      tester,
      ChatCall(
        intent: CallIntent.audio,
        outcome: ChatCallOutcome.missed,
        isOpen: true,
        startedAt: _startedAt,
        participants: const [_carol],
      ),
    );

    expect(native.argsOf('call_session'), [
      {'roomId': _roomId},
    ]);
    expect(find.text('Missed voice call'), findsOneWidget);
    expect(find.text('Join'), findsNothing);
  });

  for (final (why, calls) in [
    ('without calls set up', null),
    ('with calls off', CallHarness()..center.enabled = false),
  ]) {
    testWidgets('$why, an ongoing call reads as one but offers no joining', (
      tester,
    ) async {
      native.responses['call_session'] = _session(
        participants: [_carol.userId],
      );
      await pumpTile(
        tester,
        ChatCall(
          intent: CallIntent.video,
          outcome: ChatCallOutcome.missed,
          isOpen: true,
          startedAt: _startedAt,
          participants: const [_carol],
        ),
        calls: calls,
      );

      expect(find.text('Video call in progress'), findsOneWidget);
      expect(find.text('Join'), findsNothing);
      expect(find.byType(FilledButton), findsNothing);
    });
  }

  testWidgets('with calls off, the call this device is still in can be '
      'hung up', (tester) async {
    final calls = CallHarness()..center.enabled = false;
    native.responses['call_session'] = _session(
      participants: [_carol.userId, _me.userId],
      own: OwnCallState.joined,
    );
    await pumpTile(
      tester,
      ChatCall(
        intent: CallIntent.audio,
        outcome: ChatCallOutcome.ended,
        isOpen: true,
        startedAt: _startedAt,
        participants: const [_carol],
      ),
      calls: calls,
    );

    expect(find.text('Hang up'), findsOneWidget);
  });

  testWidgets('the live call decides when the call goes on', (tester) async {
    await pumpTile(
      tester,
      calls: CallHarness(),
      ChatCall(
        intent: CallIntent.audio,
        outcome: ChatCallOutcome.ended,
        isOpen: true,
        startedAt: _startedAt,
        participants: const [_carol],
      ),
    );
    expect(find.text('Join'), findsNothing);

    native.emit(
      'call_session',
      _session(participants: [_carol.userId, _me.userId]),
    );
    await tester.pumpAndSettle();
    expect(find.text('Voice call in progress'), findsOneWidget);
    expect(find.text('Join'), findsOneWidget);

    native.emit(
      'call_session',
      _session(
        participants: [_carol.userId, _me.userId],
        own: OwnCallState.joined,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hang up'));
    await tester.pumpAndSettle();
    expect(native.argsOf('leave_call'), [
      {'roomId': _roomId},
    ]);

    native.emit('call_session', _session());
    await tester.pumpAndSettle();
    expect(find.text('Voice call'), findsOneWidget);
    expect(find.text('Hang up'), findsNothing);
  });

  testWidgets('signed in, joining and hanging up go through the call '
      'center and bring up the call screen', (tester) async {
    final calls = CallHarness();
    var screens = 0;
    native.responses['call_session'] = _session(participants: [_carol.userId]);
    await pumpTile(
      tester,
      ChatCall(
        intent: CallIntent.video,
        outcome: ChatCallOutcome.missed,
        isOpen: true,
        startedAt: _startedAt,
        participants: const [_carol],
      ),
      calls: calls,
      showCallScreen: () => screens++,
    );

    await tester.tap(find.text('Join'));
    await tester.pumpAndSettle();
    expect(screens, 1);
    expect(calls.center.active?.roomId, _roomId);
    expect(calls.log, contains('join $_roomId audio mic=true camera=false'));
    expect(native.argsOf('join_call'), isEmpty);

    native.emit(
      'call_session',
      _session(participants: [_carol.userId], own: OwnCallState.joined),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hang up'));
    await tester.pumpAndSettle();
    expect(
      calls.log,
      containsAllInOrder(['leave $_roomId', 'dispose $_roomId']),
    );
    expect(calls.center.active, isNull);
    expect(native.argsOf('leave_call'), isEmpty);
  });

  testWidgets('another room\'s call does not change the tile', (tester) async {
    await pumpTile(
      tester,
      ChatCall(
        outcome: ChatCallOutcome.ended,
        isOpen: true,
        startedAt: _startedAt,
      ),
    );

    native.emit('call_session', {
      ..._session(participants: [_carol.userId]),
      'roomId': '!other:localhost',
    });
    await tester.pumpAndSettle();
    expect(find.text('Join'), findsNothing);
  });

  test('durations read as minutes and seconds, hours from an hour on', () {
    expect(formatCallDuration(const Duration(seconds: 5)), '0:05');
    expect(
      formatCallDuration(const Duration(minutes: 12, seconds: 30)),
      '12:30',
    );
    expect(
      formatCallDuration(const Duration(hours: 1, minutes: 2, seconds: 3)),
      '1:02:03',
    );
  });
}
