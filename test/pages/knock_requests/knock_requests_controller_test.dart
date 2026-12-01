import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/pages/knock_requests/knock_requests_controller.dart';
import 'package:meteor/services/native/hub.dart';

const _roomId = '!room:localhost';
const _refused = HubException('refused', code: HubErrorCode.forbidden);

KnockRequest _request(String name, {bool isSeen = false}) => KnockRequest(
  eventId: '\$$name',
  userId: '@$name:localhost',
  isSeen: isSeen,
  canAccept: true,
  canDecline: true,
  canBan: true,
);

KnockRequests _requests(
  List<KnockRequest> requests, {
  String roomId = _roomId,
}) => KnockRequests(roomId: roomId, requests: requests);

void main() {
  late StreamController<KnockRequests> updates;
  late Completer<KnockRequests> loading;
  late List<String> sent;
  late Future<void> Function() answering;
  late Future<void> Function() markingSeen;
  late KnockRequestsController controller;
  late int notifications;

  setUp(() {
    updates = StreamController.broadcast(sync: true);
    loading = Completer();
    sent = [];
    answering = () async {};
    markingSeen = () async {};
    notifications = 0;
    controller = KnockRequestsController(
      _roomId,
      source: KnockRequestsSource(
        load: (roomId) => loading.future,
        updates: () => updates.stream,
        accept: (roomId, userId) {
          sent.add('accept $userId');
          return answering();
        },
        decline: (roomId, userId, {reason, ban = false}) {
          sent.add('${ban ? 'ban' : 'decline'} $userId ${reason ?? ''}'.trim());
          return answering();
        },
        markSeen: (roomId, userIds) {
          sent.add('seen ${userIds.join(',')}');
          return markingSeen();
        },
      ),
    )..addListener(() => notifications++);
  });
  tearDown(() async {
    controller.dispose();
    await updates.close();
  });

  List<String> shown() => [
    for (final request in controller.requests) request.eventId,
  ];

  test('shows what Rust has as it opens', () async {
    expect(shown(), isEmpty);
    loading.complete(_requests([_request('alice'), _request('bob')]));
    await pumpEventQueue();

    expect(shown(), [r'$alice', r'$bob']);
  });

  test('a load that failed leaves the list to the next update', () async {
    loading.completeError(_refused);
    await pumpEventQueue();
    expect(shown(), isEmpty);

    updates.add(_requests([_request('alice')]));
    expect(shown(), [r'$alice']);
  });

  test('follows the updates of its room, and of no other', () async {
    loading.complete(_requests([_request('alice')]));
    await pumpEventQueue();

    updates.add(_requests([_request('mallory')], roomId: '!other:localhost'));
    expect(shown(), [r'$alice']);
    updates.add(_requests([_request('bob')]));
    expect(shown(), [r'$bob']);
  });

  test('what was loaded does not replace an update that came first', () async {
    updates.add(_requests([_request('bob')]));
    loading.complete(_requests([_request('alice')]));
    await pumpEventQueue();

    expect(shown(), [r'$bob']);
  });

  test('an answered request is hidden until the update that drops it, and '
      'a new one by the same user shows', () async {
    loading.complete(_requests([_request('alice'), _request('bob')]));
    await pumpEventQueue();

    expect(
      await controller.answer(_request('alice'), KnockAnswer.accept),
      isNull,
    );
    expect(sent, ['accept @alice:localhost']);
    expect(shown(), [r'$bob']);

    // A slow sync still has it.
    updates.add(_requests([_request('alice'), _request('bob')]));
    expect(shown(), [r'$bob']);

    updates.add(_requests([_request('bob')]));
    updates.add(_requests([_request('alice'), _request('bob')]));
    expect(shown(), [r'$alice', r'$bob']);
  });

  test(
    'a request is busy while it is answered, and is answered once',
    () async {
      loading.complete(_requests([_request('alice'), _request('bob')]));
      await pumpEventQueue();
      final answer = Completer<void>();
      answering = () => answer.future;

      final first = controller.answer(_request('alice'), KnockAnswer.accept);
      expect(controller.isBusy(_request('alice')), isTrue);
      expect(controller.isBusy(_request('bob')), isFalse);
      expect(
        await controller.answer(_request('alice'), KnockAnswer.decline),
        isNull,
      );
      answer.complete();
      await first;

      expect(sent, ['accept @alice:localhost']);
      expect(controller.isBusy(_request('alice')), isFalse);
    },
  );

  test('declining and banning carry the reason', () async {
    loading.complete(_requests([_request('alice'), _request('bob')]));
    await pumpEventQueue();

    await controller.answer(
      _request('alice'),
      KnockAnswer.decline,
      reason: 'no',
    );
    await controller.answer(_request('bob'), KnockAnswer.ban, reason: 'spam');

    expect(sent, ['decline @alice:localhost no', 'ban @bob:localhost spam']);
  });

  test('a failed answer stays with its request until answered again or '
      'the request goes', () async {
    loading.complete(_requests([_request('alice')]));
    await pumpEventQueue();
    answering = () async => throw _refused;

    expect(
      await controller.answer(_request('alice'), KnockAnswer.decline),
      same(_refused),
    );
    expect(shown(), [r'$alice']);
    expect(controller.failureOf(_request('alice')), (
      KnockAnswer.decline,
      _refused,
    ));

    final answer = Completer<void>();
    answering = () => answer.future;
    final again = controller.answer(_request('alice'), KnockAnswer.accept);
    expect(controller.failureOf(_request('alice')), isNull);
    answer.complete();
    await again;
    expect(shown(), isEmpty);
  });

  test(
    'marks unseen requests as seen once, and forgets that when it failed',
    () async {
      loading.complete(
        _requests([_request('alice'), _request('bob', isSeen: true)]),
      );
      await pumpEventQueue();
      expect(
        [for (final request in controller.unseen) request.eventId],
        [r'$alice'],
      );

      await controller.markSeen(controller.requests);
      expect(sent, ['seen @alice:localhost']);
      expect(controller.unseen, isEmpty);
      await controller.markSeen(controller.requests);
      expect(sent, hasLength(1));

      updates.add(_requests([_request('carol')]));
      markingSeen = () async => throw _refused;
      final before = notifications;
      await controller.markSeen(controller.requests);
      expect(
        [for (final request in controller.unseen) request.eventId],
        [r'$carol'],
      );
      // Told only of the optimistic mark, so the page showing them does not
      // try again in a loop.
      expect(notifications, before + 1);
    },
  );

  test('what was loaded too late to count forgets nothing of what the user '
      'did meanwhile', () async {
    updates.add(_requests([_request('bob')]));
    await controller.answer(_request('bob'), KnockAnswer.accept);
    expect(shown(), isEmpty);

    // The list from before Bob asked comes only now.
    loading.complete(_requests([]));
    await pumpEventQueue();

    expect(shown(), isEmpty, reason: 'Bob is answered, not to be asked again');
  });

  test('an answer the end of the session cut short is no failure of the '
      'request', () async {
    updates.add(_requests([_request('bob')]));
    answering = () async =>
        throw const HubException('over', code: HubErrorCode.sessionEnded);

    final failure = await controller.answer(
      _request('bob'),
      KnockAnswer.accept,
    );

    expect(failure, isNull);
    expect(controller.failureOf(_request('bob')), isNull);
  });

  test('once disposed, an answer and an update change nothing', () async {
    loading.complete(_requests([_request('alice')]));
    await pumpEventQueue();
    final answer = Completer<void>();
    answering = () => answer.future;
    final answered = controller.answer(_request('alice'), KnockAnswer.accept);
    final before = notifications;
    controller.dispose();

    answer.complete();
    expect(await answered, isNull);
    expect(updates.hasListener, isFalse);
    expect(notifications, before);

    controller = KnockRequestsController(
      _roomId,
      source: KnockRequestsSource(
        load: (roomId) async => _requests(const []),
        updates: () => updates.stream,
        accept: (roomId, userId) async {},
        decline: (roomId, userId, {reason, ban = false}) async {},
        markSeen: (roomId, userIds) async {},
      ),
    );
  });
}
