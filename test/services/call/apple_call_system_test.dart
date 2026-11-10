import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/apple_call_system.dart';
import 'package:meteor/services/call/call_system.dart';

class _FakeSession implements AppleAudioSession {
  final log = <String>[];
  void Function(List<TelecomRoute>, String? current)? told;

  /// Holds [hold] back until completed.
  Completer<void>? holding;

  /// The call's audio still runs until this completes.
  Completer<void>? sounding;

  Exception? refusal;

  @override
  Future<void> reset() async => log.add('reset');

  @override
  Future<void> hold() async {
    log.add('hold');
    await holding?.future;
  }

  @override
  Future<void> whenSilent() async => sounding?.future;

  @override
  Future<void> letGo() async => log.add('let go');

  @override
  Future<void> watch(
    void Function(List<TelecomRoute>, String? current) told,
  ) async {
    log.add('watch');
    this.told = told;
  }

  @override
  Future<void> unwatch() async {
    log.add('unwatch');
    told = null;
  }

  @override
  Future<void> setAloud(bool aloud, {bool evenWorn = false}) async {
    log.add('aloud $aloud${evenWorn ? ' even worn' : ''}');
    final refusal = this.refusal;
    if (refusal != null) throw refusal;
  }

  @override
  Future<void> select(String id) async {
    log.add('select $id');
    final refusal = this.refusal;
    if (refusal != null) throw refusal;
  }
}

void main() {
  const room = '!room:x';
  const call = TelecomCall(roomId: room, accountId: '@me:x', name: 'Bob');
  const earpiece = TelecomRoute(
    id: 'mic',
    name: 'iPhone Microphone',
    kind: TelecomRouteKind.earpiece,
  );
  const speaker = TelecomRoute(
    id: 'speaker',
    name: '',
    kind: TelecomRouteKind.speaker,
  );
  const buds = TelecomRoute(
    id: 'buds',
    name: 'Buds',
    kind: TelecomRouteKind.bluetooth,
  );

  late _FakeSession session;
  late AppleCallSystem system;
  late List<TelecomAction> actions;

  setUp(() {
    session = _FakeSession();
    system = AppleCallSystem(session);
    actions = [];
    system.actions.listen(actions.add);
  });

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  test('what a session before left is undone first', () async {
    await settle();
    expect(session.log, ['reset']);
  });

  group('in a call', () {
    setUp(() async {
      await settle();
      session.log.clear();
    });

    test('the session is held for the call, with its routes told', () async {
      expect(await system.dial(call), isTrue);
      expect(session.log, ['hold', 'watch']);
      session.told!(const [earpiece, speaker], 'mic');
      await settle();
      final told = actions.single as TelecomRoutes;
      expect(told.accountId, '@me:x');
      expect(told.roomId, room);
      expect(told.routes, const [earpiece, speaker]);
      expect(told.current, 'mic');
    });

    test('an answered call has its routes as a dialed one', () async {
      expect(await system.answer(call), isTrue);
      expect(session.log, ['hold', 'watch']);
    });

    test('routes the session lost are told, as none', () async {
      await system.dial(call);
      session.told!(const [earpiece, speaker], 'mic');
      session.told!(const [], null);
      await settle();
      final told = actions.last as TelecomRoutes;
      expect(told.routes, isEmpty);
      expect(told.current, isNull);
    });

    test('the speaker is forced only over a headset', () async {
      await system.dial(call);
      session.told!(const [earpiece, speaker], 'mic');
      session.log.clear();
      await system.route('@me:x', room, 'speaker');
      expect(session.log, ['aloud true']);

      session.told!(const [earpiece, buds, speaker], 'buds');
      session.log.clear();
      await system.route('@me:x', room, 'speaker');
      expect(session.log, ['aloud true even worn']);
    });

    test('any other route is chosen with the speaker let go', () async {
      await system.dial(call);
      session.told!(const [earpiece, buds, speaker], 'speaker');
      session.log.clear();
      await system.route('@me:x', room, 'mic');
      await system.route('@me:x', room, 'buds');
      expect(session.log, [
        'aloud false',
        'select mic',
        'aloud false',
        'select buds',
      ]);
    });

    test('a route the session does not list is gone', () async {
      await system.dial(call);
      session.told!(const [earpiece, speaker], 'mic');
      session.log.clear();
      await expectLater(
        system.route('@me:x', room, 'gone'),
        throwsA(isA<CallRouteGone>()),
      );
      await system.route('@me:x', '!other:x', 'speaker');
      expect(session.log, isEmpty);
    });

    test('what the session answers a route with is passed on', () async {
      await system.dial(call);
      session.told!(const [earpiece, buds, speaker], 'speaker');
      session.refusal = const CallRouteRefused();
      await expectLater(
        system.route('@me:x', room, 'speaker'),
        throwsA(isA<CallRouteRefused>()),
      );
      session.refusal = const CallRouteGone();
      await expectLater(
        system.route('@me:x', room, 'buds'),
        throwsA(isA<CallRouteGone>()),
      );
    });

    test('the routes are told until the call ends', () async {
      await system.dial(call);
      final told = session.told!;
      await system.end('@me:x', '!other:x', TelecomEnd.local);
      expect(session.log.last, 'watch');
      await system.end('@me:x', room, TelecomEnd.local);
      expect(session.log, ['hold', 'watch', 'unwatch', 'let go']);
      told(const [earpiece, speaker], 'mic');
      await settle();
      expect(actions, isEmpty);
    });

    test('a call ended while the session is taken is not told of', () async {
      session.holding = Completer();
      final begun = system.dial(call);
      await settle();
      final ended = system.end('@me:x', room, TelecomEnd.local);
      await settle();
      expect(session.log, ['hold']);
      session.holding!.complete();
      expect(await begun, isFalse);
      await ended;
      expect(session.log, ['hold', 'unwatch', 'let go']);
      expect(session.told, isNull);
    });

    test('a call ended before the session was asked for takes none', () async {
      final begun = system.dial(call);
      final ended = system.end('@me:x', room, TelecomEnd.local);
      expect(await begun, isFalse);
      await ended;
      expect(session.log, ['unwatch']);
    });

    test('each call takes the session anew', () async {
      await system.dial(call);
      await system.end('@me:x', room, TelecomEnd.local);
      session.log.clear();
      await system.dial(call);
      await system.end('@me:x', room, TelecomEnd.local);
      expect(session.log, ['hold', 'watch', 'unwatch', 'let go']);
    });

    test('the session is given back once the call is silent', () async {
      session.sounding = Completer();
      await system.dial(call);
      final ended = system.end('@me:x', room, TelecomEnd.local);
      await settle();
      expect(session.log, ['hold', 'watch', 'unwatch']);
      session.sounding!.complete();
      await ended;
      expect(session.log.last, 'let go');
    });

    test('a call begun before the last is silent keeps the session', () async {
      session.sounding = Completer();
      await system.dial(call);
      final ended = system.end('@me:x', room, TelecomEnd.local);
      await settle();
      session.log.clear();
      const next = TelecomCall(
        roomId: '!next:x',
        accountId: '@me:x',
        name: 'C',
      );
      expect(await system.dial(next), isTrue);
      expect(session.log, ['aloud false', 'watch']);
      session.sounding!.complete();
      await ended;
      expect(session.log, ['aloud false', 'watch']);

      session.sounding = null;
      await system.end('@me:x', '!next:x', TelecomEnd.local);
      expect(session.log, ['aloud false', 'watch', 'unwatch', 'let go']);
    });

    test('the routes of the call before are not told as the next', () async {
      await system.dial(call);
      final told = session.told!;
      await system.end('@me:x', room, TelecomEnd.local);
      const next = TelecomCall(
        roomId: '!next:x',
        accountId: '@me:x',
        name: 'C',
      );
      await system.dial(next);
      told(const [earpiece, speaker], 'mic');
      await settle();
      expect(actions, isEmpty);
    });
  });

  test('the session names what went wrong by its code', () {
    expect(appleRouteErrorOf('route_gone'), isA<CallRouteGone>());
    expect(appleRouteErrorOf('session_failed'), isA<CallRouteRefused>());
    expect(appleRouteErrorOf('else'), isNull);
  });
}
