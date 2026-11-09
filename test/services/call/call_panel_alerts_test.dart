import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Brightness, ColorScheme;
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/call/call_panel_alerts.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../pages/call/call_fakes.dart';
import '../../support/fake_native.dart';

/// An account in the background, besides the harness's own.
const other = 'other';

/// A directory whose look-ups end only when the test completes them, in
/// whatever order it likes.
class _HeldDirectory extends FakeDirectory {
  _HeldDirectory(super.log);

  final memberAnswers = <Completer<RoomMemberProfile?>>[];
  final avatarAnswers = <Completer<Uint8List?>>[];

  @override
  Future<RoomMemberProfile?> member(String roomId, String userId) {
    final answer = Completer<RoomMemberProfile?>();
    memberAnswers.add(answer);
    return answer.future;
  }

  @override
  Future<Uint8List?> avatar(String roomId, String avatarUrl, int size) {
    log.add('avatar $roomId $avatarUrl $size');
    final answer = Completer<Uint8List?>();
    avatarAnswers.add(answer);
    return answer.future;
  }
}

RoomMemberProfile profile(String name, {String? avatarUrl}) =>
    RoomMemberProfile(userId: bob, displayName: name, avatarUrl: avatarUrl);

void main() {
  late CallHarness calls;
  late AlertHarness outlets;
  late FakeAccountsRinging accounts;
  late FakeCallPanel panel;
  late List<String> pressed;
  late NotifiedCall? shownInApp;
  late ColorScheme colors;
  late CallPanelAlerts alerts;

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  List<String> panelLog() =>
      outlets.log.where((line) => line.contains('panel')).toList();

  setUp(() async {
    calls = CallHarness();
    outlets = AlertHarness();
    accounts = FakeAccountsRinging(outlets.log);
    panel = outlets.panel;
    pressed = [];
    shownInApp = null;
    colors = ColorScheme.fromSeed(seedColor: const Color(0xFF6750A4));
    await calls.center.start();
    alerts = CallPanelAlerts(
      panel: panel,
      accounts: accounts,
      localizations: () => lookupAppLocalizations(const Locale('en')),
      colors: () => colors,
      shownInApp: () => shownInApp,
      handlers: CallNotificationHandlers(
        onOpened: (call, token) => pressed.add('open $call'),
        onAnswered: (call, token) => pressed.add('answer $call'),
        onDeclined: (call) => pressed.add('decline $call'),
      ),
    )..center = calls.center;
  });

  tearDown(() => alerts.dispose());

  group('the account in front', () {
    test('tells who calls where, in the app\'s words and colors', () async {
      calls.directory.rooms['!group:x'] = const CallRoomInfo(
        name: 'Team',
        isDirect: false,
      );
      calls.directory.ring([incoming(roomId: '!group:x', eventId: r'$group')]);
      await settle();

      expect(panelLog(), [r'panel $group']);
      final shown = panel.shown!;
      expect(shown.call, notified(r'$group', roomId: '!group:x'));
      expect(
        (shown.title, shown.subtitle, shown.initial),
        ('Bob', 'Incoming voice call · Call in Team', 'B'),
      );
      expect((shown.answer, shown.decline), ('Answer', 'Decline'));
      expect(shown.colors, same(colors));
      expect(shown.avatar, isNull);
    });

    test('shows the caller\'s picture once it is fetched', () async {
      final picture = Uint8List.fromList([1, 2, 3]);
      calls.directory.members[bob] = profile('Bob', avatarUrl: 'mxc://x/bob');
      calls.directory.avatars['mxc://x/bob'] = picture;
      calls.directory.ring([incoming()]);
      await settle();

      expect(calls.directory.log, contains('avatar $dm mxc://x/bob 96'));
      expect(panelLog(), [r'panel $ring', r'panel $ring']);
      expect(panel.shown!.avatar, same(picture));
    });

    test('a call without a profile picture shows the room\'s', () async {
      calls.directory.rooms[dm] = const CallRoomInfo(
        name: 'Bob',
        avatarUrl: 'mxc://x/dm',
        isDirect: true,
      );
      calls.directory.ring([incoming()]);
      await settle();

      expect(calls.directory.log, contains('avatar $dm mxc://x/dm 96'));
    });

    test(
      'shows the first call ringing, as the app does, then the next',
      () async {
        calls.directory.ring([incoming(), incoming(eventId: r'$second')]);
        await settle();
        expect(panel.shown!.call.callId, r'$ring');

        calls.directory.ring([incoming(eventId: r'$second')]);
        await settle();
        expect(panel.shown!.call.callId, r'$second');
      },
    );

    test('closes once the call stops ringing, however it does', () async {
      calls.directory.ring([incoming()]);
      await settle();
      outlets.log.clear();

      calls.directory.ring([]);
      await settle();

      expect(panelLog(), ['close panel']);
      expect(panel.shown, isNull);
    });

    test('closes once the call is answered here', () async {
      calls.directory.ring([incoming()]);
      await settle();
      outlets.log.clear();

      await calls.center.answer(calls.center.ringing.single);

      expect(panelLog(), ['close panel']);
    });

    test('stays away while the app shows the call, and comes back once it '
        'leaves the front', () async {
      shownInApp = notified(r'$ring');
      calls.directory.ring([incoming()]);
      await settle();
      expect(panelLog(), isEmpty);

      shownInApp = null;
      alerts.reconsider();
      await settle();
      expect(panelLog(), [r'panel $ring']);

      shownInApp = notified(r'$ring');
      alerts.reconsider();
      await settle();
      expect(panelLog(), [r'panel $ring', 'close panel']);
    });

    test('follows a change of theme, and only a change', () async {
      calls.directory.ring([incoming()]);
      await settle();
      alerts.reconsider();
      expect(panelLog(), [r'panel $ring']);

      colors = ColorScheme.fromSeed(
        seedColor: const Color(0xFF6750A4),
        brightness: Brightness.dark,
      );
      alerts.reconsider();

      expect(panelLog(), [r'panel $ring', r'panel $ring']);
      expect(panel.shown!.colors, same(colors));
    });

    test('a call that stops ringing while its caller is looked up shows no '
        'panel, nor fetches the caller\'s picture', () async {
      calls.directory.members[bob] = profile('Bob', avatarUrl: 'mxc://x/bob');
      final gate = calls.directory.memberGate = Completer<void>();
      calls.directory.ring([incoming()]);
      await settle();
      calls.directory.ring([]);
      await settle();
      gate.complete();
      await settle();

      expect(panelLog(), isEmpty);
      expect(
        calls.directory.log.where((line) => line.startsWith('avatar')),
        isEmpty,
      );
    });

    test('a call that rings again is looked up anew', () async {
      calls.directory.ring([incoming()]);
      await settle();
      calls.directory.ring([]);
      await settle();
      calls.directory.members[bob] = profile('Robert');

      calls.directory.ring([incoming()]);
      await settle();

      expect(panel.shown!.title, 'Robert');
    });
  });

  group('accounts in the background', () {
    test('a call of one alone shows, looked up in its account', () async {
      final directory = accounts.directory(other)
        ..members[bob] = profile('Bobby');
      accounts.ring(other, [incoming(eventId: r'$theirs')]);
      await settle();

      expect(panelLog(), [r'panel $theirs']);
      expect(panel.shown!.call, notified(r'$theirs', accountId: other));
      expect(panel.shown!.title, 'Bobby');
      expect(directory.log, isNot(contains(startsWith('avatar'))));
    });

    test('both ringing, the other account\'s call shows once the call in '
        'front stops', () async {
      calls.directory.ring([incoming()]);
      await settle();
      accounts.ring(other, [incoming(eventId: r'$theirs')]);
      await settle();
      expect(panel.shown!.call, notified(r'$ring'));

      calls.directory.ring([]);
      await settle();

      expect(panel.shown!.call, notified(r'$theirs', accountId: other));
    });

    test(
      'of the calls left, the one of the account in front comes next',
      () async {
        accounts.ring(other, [incoming(eventId: r'$first')]);
        await settle();
        calls.directory.ring([incoming()]);
        accounts.ring(other, [
          incoming(eventId: r'$first'),
          incoming(eventId: r'$theirs'),
        ]);
        await settle();
        expect(panel.shown!.call, notified(r'$first', accountId: other));

        accounts.ring(other, [incoming(eventId: r'$theirs')]);
        await settle();

        expect(panel.shown!.call, notified(r'$ring'));
      },
    );

    test('a call shown first stays shown while another rings', () async {
      accounts.ring(other, [incoming(eventId: r'$theirs')]);
      await settle();
      calls.directory.ring([incoming()]);
      await settle();

      expect(panel.shown!.call, notified(r'$theirs', accountId: other));
    });

    test(
      'the app showing the call in front leaves the panel to the other',
      () async {
        shownInApp = notified(r'$ring');
        calls.directory.ring([incoming()]);
        accounts.ring(other, [incoming(eventId: r'$theirs')]);
        await settle();

        expect(panelLog(), [r'panel $theirs']);
      },
    );

    test('the account in front leaves out the call this device is in, '
        'which the background list of its account still has', () async {
      accounts.ring(me, [incoming()]);
      calls.directory.ring([incoming()]);
      await settle();
      outlets.log.clear();

      await calls.center.answer(calls.center.ringing.single);

      expect(panelLog(), ['close panel']);
    });

    test('a switch between accounts keeps the panel up', () async {
      // The account in front rings; Rust tells of it in the background too.
      accounts.ring(me, [incoming()]);
      calls.directory.ring([incoming()]);
      await settle();
      outlets.log.clear();
      final lookUps = calls.directory.log.length;

      alerts.center = null;
      final switched = CallHarness(accountId: other);
      switched.directory.ring([incoming(eventId: r'$theirs')]);
      accounts.ring(other, [incoming(eventId: r'$theirs')]);
      await switched.center.start();
      alerts.center = switched.center;
      await settle();

      expect(panelLog(), isEmpty);
      expect(panel.shown!.call, notified(r'$ring'));
      expect(calls.directory.log, hasLength(lookUps));

      accounts.ring(me, []);
      await settle();
      expect(panel.shown!.call, notified(r'$theirs', accountId: other));
      switched.center.dispose();
    });

    test('an account just come in front, its calls not loaded yet, still '
        'has them shown from the background', () async {
      final switched = CallHarness(accountId: other);
      alerts.center = switched.center;
      accounts.ring(other, [incoming(eventId: r'$theirs')]);
      await settle();

      expect(panel.shown!.call, notified(r'$theirs', accountId: other));
      switched.center.dispose();
    });

    test(
      'a switch to the account of the call shown keeps the panel up',
      () async {
        accounts.ring(other, [incoming(eventId: r'$theirs')]);
        await settle();
        outlets.log.clear();

        final switched = CallHarness(accountId: other);
        switched.directory.ring([incoming(eventId: r'$theirs')]);
        await switched.center.start();
        alerts.center = switched.center;
        await settle();

        expect(panelLog(), isEmpty);
        switched.center.dispose();
      },
    );
  });

  group('look-ups finishing late', () {
    late _HeldDirectory directory;

    setUp(() => directory = accounts.directories[other] = _HeldDirectory([]));

    test('those of a call that stopped and rings again do not overwrite '
        'the new ones', () async {
      accounts.ring(other, [incoming()]);
      await settle();
      accounts.ring(other, []);
      await settle();
      accounts.ring(other, [incoming()]);
      await settle();
      expect(directory.memberAnswers, hasLength(2));

      directory.memberAnswers[1].complete(profile('Robert'));
      await settle();
      directory.memberAnswers[0].complete(
        profile('Bob', avatarUrl: 'mxc://x/old'),
      );
      await settle();

      expect(panel.shown!.title, 'Robert');
      expect(directory.log, isNot(contains(startsWith('avatar'))));
    });

    test(
      'a picture of a call that stopped and rings again goes unused',
      () async {
        accounts.ring(other, [incoming()]);
        await settle();
        directory.memberAnswers[0].complete(
          profile('Bob', avatarUrl: 'mxc://x/bob'),
        );
        await settle();
        accounts.ring(other, []);
        await settle();
        accounts.ring(other, [incoming()]);
        await settle();
        directory.memberAnswers[1].complete(
          profile('Bob', avatarUrl: 'mxc://x/bob'),
        );
        await settle();
        expect(directory.avatarAnswers, hasLength(2));

        directory.avatarAnswers[0].complete(Uint8List.fromList([1]));
        await settle();
        expect(panel.shown!.avatar, isNull);

        final picture = Uint8List.fromList([2]);
        directory.avatarAnswers[1].complete(picture);
        await settle();
        expect(panel.shown!.avatar, same(picture));
      },
    );

    test(
      'a picture arriving after the call stopped brings no panel back',
      () async {
        accounts.ring(other, [incoming()]);
        await settle();
        directory.memberAnswers[0].complete(
          profile('Bob', avatarUrl: 'mxc://x/bob'),
        );
        await settle();
        accounts.ring(other, []);
        await settle();
        outlets.log.clear();

        directory.avatarAnswers[0].complete(Uint8List.fromList([1]));
        await settle();

        expect(panelLog(), isEmpty);
        expect(panel.shown, isNull);
      },
    );

    test('a picture arriving after the panel went on to another call stays '
        'off it', () async {
      accounts.ring(other, [incoming()]);
      await settle();
      directory.memberAnswers[0].complete(
        profile('Bob', avatarUrl: 'mxc://x/bob'),
      );
      await settle();
      accounts.ring(other, [incoming(eventId: r'$next', caller: '@eve:x')]);
      await settle();
      directory.memberAnswers[1].complete(
        const RoomMemberProfile(userId: '@eve:x', displayName: 'Eve'),
      );
      await settle();
      outlets.log.clear();

      directory.avatarAnswers[0].complete(Uint8List.fromList([1]));
      await settle();

      expect(panelLog(), isEmpty);
      expect((panel.shown!.title, panel.shown!.avatar), ('Eve', null));
    });
  });

  test('its buttons do what it was given to do', () {
    panel.callHandlers!.onAnswered(notified(r'$ring'), null);
    panel.callHandlers!.onDeclined(notified(r'$theirs', accountId: other));

    expect(pressed, [
      'answer ${notified(r'$ring')}',
      'decline ${notified(r'$theirs', accountId: other)}',
    ]);
  });

  test('closes and lets go of its buttons when it ends', () async {
    calls.directory.ring([incoming()]);
    await settle();
    outlets.log.clear();

    alerts.dispose();
    calls.directory.ring([incoming(eventId: r'$after')]);
    accounts.ring(other, [incoming(eventId: r'$theirs')]);
    await settle();

    expect(panelLog(), ['close panel']);
    expect(panel.callHandlers, isNull);
  });

  group('the calls of the signed-in accounts as Rust tells them', () {
    late FakeNative native;
    late ValueNotifier<List<AccountSummary>> signedIn;
    late HubAccountsRinging ringing;

    Map<String, Object?> call(String eventId) => {
      'roomId': dm,
      'eventId': eventId,
      'caller': bob,
      'kind': 'ring',
      'intent': 'audio',
      'expiresAtMillis': 1900000000000,
    };

    AccountSummary account(String id, {bool needsSignIn = false}) =>
        AccountSummary(
          id: id,
          userId: '@$id:x',
          homeserverUrl: 'https://x',
          needsSignIn: needsSignIn,
        );

    List<String> eventIds(String accountId) => [
      for (final call in ringing.ringing[accountId] ?? const <IncomingCall>[])
        call.eventId,
    ];

    setUp(() {
      native = _PerAccountNative({
        'a': [call(r'$a')],
        'b': [call(r'$b')],
      });
      MeteorNative.instanceForTesting = native;
      signedIn = ValueNotifier([
        account('a'),
        account('b'),
        account('c', needsSignIn: true),
      ]);
      ringing = HubAccountsRinging(signedIn);
    });

    tearDown(() {
      ringing.dispose();
      MeteorNative.instanceForTesting = null;
    });

    test('loads each running account\'s calls and follows them', () async {
      await settle();
      expect(ringing.ringing.keys, unorderedEquals(['a', 'b']));
      expect(eventIds('a'), [r'$a']);
      expect(eventIds('b'), [r'$b']);
      expect(
        native.commands
            .where((c) => c.name == 'incoming_calls')
            .map((c) => c.accountId),
        unorderedEquals(['a', 'b']),
      );

      native.emit('incoming_calls', [call(r'$b2')], 'b');
      await settle();
      expect(eventIds('a'), [r'$a']);
      expect(eventIds('b'), [r'$b2']);
    });

    test('an account gone while its calls load stays gone', () async {
      ringing.dispose();
      final hold = (native as _PerAccountNative).held['b'] = Completer();
      ringing = HubAccountsRinging(signedIn);
      await settle();

      signedIn.value = [account('a')];
      hold.complete();
      await settle();

      expect(ringing.ringing.keys, ['a']);
    });

    test('lets go of an account that is gone', () async {
      await settle();
      var changes = 0;
      ringing.addListener(() => changes++);

      signedIn.value = [account('a')];
      native.emit('incoming_calls', [call(r'$b2')], 'b');
      await settle();

      expect(ringing.ringing.keys, ['a']);
      expect(changes, 1);
    });
  });
}

/// Answers `incoming_calls` with each account's own list.
class _PerAccountNative extends FakeNative {
  _PerAccountNative(this.calls);

  final Map<String, List<Object?>> calls;

  /// Holds back an account's list until completed.
  final held = <String, Completer<void>>{};

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) {
    if (name != 'incoming_calls') {
      return super.command(name, args, payload, accountId);
    }
    commands.add((
      name: name,
      args: args,
      payload: payload,
      accountId: accountId,
    ));
    return (held[accountId]?.future ?? Future<void>.value()).then(
      (_) => NativeCommandResult(
        ok: true,
        error: null,
        json: jsonEncode(calls[accountId] ?? const <Object?>[]),
        bytes: null,
      ),
    );
  }
}
