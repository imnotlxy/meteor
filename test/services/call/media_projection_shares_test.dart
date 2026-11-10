import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/media_projection_shares.dart';
import 'package:meteor/services/call/screen_cast_capture.dart';
import 'package:meteor/services/call/screen_cast_portal.dart';
import 'package:meteor/services/call/screen_share_platform.dart';
import 'package:meteor_telecom/meteor_telecom.dart';

class _FakeSystem implements MediaProjectionSystem {
  final log = <String>[];
  final asked = <Completer<bool>>[];
  final holds = <Completer<bool>>[];
  final _ended = StreamController<int>.broadcast(sync: true);
  final _unanswered = StreamController<int>.broadcast(sync: true);

  /// Whether the app's screen is there to ask on, or the answer to that
  /// when it takes its time.
  Object canAskNow = true;

  @override
  Future<bool> canAsk(int share) async => switch (canAskNow) {
    final Completer<bool> later => later.future,
    final now => now as bool,
  };

  @override
  Stream<int> get unanswered => _unanswered.stream;

  void loseQuestion(int share) => _unanswered.add(share);

  @override
  Future<bool> askUser() {
    log.add('ask');
    asked.add(Completer());
    return asked.last.future;
  }

  @override
  Future<bool> hold(int share) {
    log.add('hold $share');
    holds.add(Completer());
    return holds.last.future;
  }

  @override
  Future<void> release(int share) async => log.add('release $share');

  @override
  Stream<int> get ended => _ended.stream;

  void end(int share) => _ended.add(share);
}

void main() {
  late _FakeSystem system;
  late MediaProjectionShares shares;
  setUp(() {
    system = _FakeSystem();
    shares = MediaProjectionShares(system);
  });

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  group('a share', () {
    test('is ready once the user agreed and the service holds the screen, '
        'in that order', () async {
      final share = shares.open();
      await settle();
      var picked = false;
      unawaited(share.picked.then((_) => picked = true));
      await settle();
      expect(system.log, ['ask']);

      system.asked.single.complete(true);
      await settle();
      expect(system.log, ['ask', 'hold 1']);
      expect(picked, isFalse);

      system.holds.single.complete(true);
      expect(await share.picked, ScreenCastPick.ready);
    });

    test('of a user who says no is cancelled, and holds nothing', () async {
      final share = shares.open();
      await settle();
      system.asked.single.complete(false);

      expect(await share.picked, ScreenCastPick.cancelled);
      await share.ended;
      expect(system.log, ['ask']);
    });

    test('fails when the service does not get the screen', () async {
      final share = shares.open();
      await settle();
      system.asked.single.complete(true);
      await settle();
      system.holds.single.complete(false);

      expect(await share.picked, ScreenCastPick.failed);
      await share.ended;
      expect(system.log, ['ask', 'hold 1']);
    });

    test('fails when the system cannot ask', () async {
      final share = shares.open();
      await settle();
      system.asked.single.completeError(PlatformException(code: 'gone'));

      expect(await share.picked, ScreenCastPick.failed);
      expect(system.log, ['ask']);
    });

    test('closed while the user is asked drops their answer', () async {
      final share = shares.open();
      await settle();
      share.close();
      expect(await share.picked, ScreenCastPick.cancelled);

      system.asked.single.complete(true);
      await settle();
      expect(system.log, ['ask']);
    });

    test('closed while the service takes the screen lets go of it', () async {
      final share = shares.open();
      await settle();
      system.asked.single.complete(true);
      await settle();
      share.close();
      expect(await share.picked, ScreenCastPick.cancelled);

      system.holds.single.complete(true);
      await settle();
      expect(system.log, ['ask', 'hold 1', 'release 1']);
    });

    test('closed lets go of the screen once', () async {
      final share = shares.open();
      await settle();
      system.asked.single.complete(true);
      await settle();
      system.holds.single.complete(true);
      await share.picked;

      share
        ..close()
        ..close();
      await share.ended;
      expect(system.log, ['ask', 'hold 1', 'release 1']);
    });

    test('the system ends has nothing left to let go of', () async {
      final share = shares.open();
      await settle();
      system.asked.single.complete(true);
      await settle();
      system.holds.single.complete(true);
      await share.picked;
      var ended = false;
      unawaited(share.ended.then((_) => ended = true));

      system.end(2);
      await settle();
      expect(ended, isFalse);

      system.end(1);
      await share.ended;
      share.close();
      expect(system.log, ['ask', 'hold 1']);
    });

    test('stopped from the notification before it was ready is cancelled, '
        'not failed', () async {
      final share = shares.open();
      await settle();
      system.asked.single.complete(true);
      await settle();
      system.end(1);
      expect(await share.picked, ScreenCastPick.cancelled);

      system.holds.single.complete(true);
      await settle();
      expect(system.log, ['ask', 'hold 1']);
    });

    test('is cancelled without asking when the screen is not there to ask '
        'on', () async {
      system.canAskNow = false;
      final share = shares.open();

      expect(await share.picked, ScreenCastPick.cancelled);
      await share.ended;
      expect(system.log, isEmpty);
    });

    test('closed before it came to ask does not ask', () async {
      final later = Completer<bool>();
      system.canAskNow = later;
      final share = shares.open()..close();
      later.complete(true);
      await settle();

      expect(await share.picked, ScreenCastPick.cancelled);
      expect(system.log, isEmpty);
    });

    test('is cancelled when its question got lost, which WebRTC never '
        'answers', () async {
      final share = shares.open();
      await settle();
      var picked = false;
      unawaited(share.picked.then((_) => picked = true));

      system.loseQuestion(2);
      await settle();
      expect(picked, isFalse);

      system.loseQuestion(1);
      expect(await share.picked, ScreenCastPick.cancelled);
      await share.ended;
      expect(system.log, ['ask']);
    });

    test('drops the answer to a question it took for lost', () async {
      final share = shares.open();
      await settle();
      system.loseQuestion(1);
      await share.ended;

      system.asked.single.complete(true);
      await settle();
      expect(system.log, ['ask']);
    });

    test('goes on when told its question is over after the answer', () async {
      final share = shares.open();
      await settle();
      system.asked.single.complete(true);
      await settle();
      system.loseQuestion(1);
      system.holds.single.complete(true);

      expect(await share.picked, ScreenCastPick.ready);
    });

    test('asks anew each time', () async {
      final first = shares.open();
      await settle();
      first.close();
      final second = shares.open();
      await settle();
      system.asked.last.complete(true);
      await settle();
      system.holds.single.complete(true);

      expect(await second.picked, ScreenCastPick.ready);
      expect(system.log, ['ask', 'ask', 'hold 2']);
    });
  });

  group('a room', () {
    late List<String> log;
    late RoomScreenShare<String> room;
    setUp(() {
      log = system.log;
      room = RoomScreenShare(
        portal: shares,
        publish: (tracks) async => log.add('publish $tracks'),
        unpublish: (tracks) async => log.add('unpublish $tracks'),
        release: (tracks) async => log.add('stop $tracks'),
      );
    });

    Future<void> share() async {
      final started = room.start((source) async {
        log.add('capture');
        return 'screen';
      });
      await settle();
      system.asked.last.complete(true);
      await settle();
      system.holds.last.complete(true);
      await started;
    }

    test('captures only once the service holds the screen', () async {
      await share();
      expect(log, ['ask', 'hold 1', 'capture', 'publish screen']);
      expect(room.sharing, isTrue);
    });

    test('that stops sharing stops capturing, then lets go', () async {
      await share();
      await room.stop();
      expect(log.skip(4), ['unpublish screen', 'release 1']);
      expect(room.sharing, isFalse);
    });

    test('stops sending a share the system ended', () async {
      await share();
      system.end(1);
      await settle();
      expect(log.skip(4), ['unpublish screen']);
      expect(room.sharing, isFalse);
    });

    test('shares nothing, and fails nothing, when the user says no', () async {
      final started = room.start((source) async => 'screen');
      await settle();
      system.asked.single.complete(false);
      await started;
      expect(log, ['ask']);
      expect(room.sharing, isFalse);
    });

    test('that closes while the user is asked captures nothing when they '
        'agree', () async {
      final started = room.start((source) async {
        log.add('capture');
        return 'screen';
      });
      await settle();
      await room.close();
      await started;
      system.asked.single.complete(true);
      await settle();
      expect(log, ['ask']);
    });

    test('fails the start when the service does not get the screen', () async {
      final started = room.start((source) async => 'screen');
      await settle();
      system.asked.single.complete(true);
      await settle();
      system.holds.single.complete(false);
      await expectLater(started, throwsA(isA<ScreenCastFailed>()));
      expect(log, ['ask', 'hold 1']);
    });
  });

  test('Android lets the system ask what to share, without its sound', () {
    final android = ScreenSharePlatform.detect(
      linux: false,
      android: true,
      environment: const {},
      portal: false,
    );
    expect(android.picker, ScreenSharePicker.system);
    expect(android.systemAudio, isFalse);
    expect(
      ScreenSharePlatform.detect(
        linux: false,
        environment: const {},
        portal: false,
      ).supported,
      isFalse,
    );
  });

  group('the telecom channel', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('cc.lxy.meteor/telecom');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('names the share to hold the screen for and to let go of', () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'stopScreenShare' ? null : true;
      });

      expect(await MeteorTelecom.instance.startScreenConsent(7), isTrue);
      expect(await MeteorTelecom.instance.startScreenShare(7), isTrue);
      await MeteorTelecom.instance.stopScreenShare(7);
      expect(
        [for (final call in calls) '${call.method} ${call.arguments}'],
        ['startScreenConsent 7', 'startScreenShare 7', 'stopScreenShare 7'],
      );
    });

    test('tells which share ended outside the app', () async {
      final ended = <int>[];
      final listening = MeteorTelecom.instance.screenSharesEnded.listen(
        ended.add,
      );
      addTearDown(listening.cancel);

      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(const MethodCall('screenShareEnded', 3)),
        (_) {},
      );
      expect(ended, [3]);
    });

    test('tells which share has its question over', () async {
      final over = <int>[];
      final listening = MeteorTelecom.instance.screenConsentsOver.listen(
        over.add,
      );
      addTearDown(listening.cancel);

      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(
          const MethodCall('screenConsentOver', 4),
        ),
        (_) {},
      );
      expect(over, [4]);
    });
  });
}
