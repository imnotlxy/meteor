import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_screen_share/meteor_screen_share.dart';

const _channel = MethodChannel('cc.lxy.meteor/screen_share');

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  late List<MethodCall> calls;
  var forgets = 0;
  late Future<Object?> Function(MethodCall call) answer;

  setUp(() {
    calls = [];
    answer = (_) async => null;
    messenger.setMockMethodCallHandler(_channel, (call) {
      calls.add(call);
      if (call.method == 'forget') forgets++;
      return answer(call);
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  /// What the plugin tells Dart.
  Future<void> platformSays(String method, Map<String, Object?> arguments) =>
      messenger.handlePlatformMessage(
        _channel.name,
        _channel.codec.encodeMethodCall(MethodCall(method, arguments)),
        (_) {},
      );

  List<String> methods() => [for (final call in calls) call.method];

  Future<bool> isDone(Future<void> future) async {
    var done = false;
    unawaited(future.then((_) => done = true));
    await pumpEventQueue();
    return done;
  }

  // The first test, as the package attaches once for as long as Dart runs.
  test('attaching forgets the shares of the Dart side before, without one '
      'being opened', () async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    MeteorScreenShare.attach();
    await pumpEventQueue();
    expect(calls, isEmpty, reason: 'there is nothing to attach to');
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

    MeteorScreenShare.attach();
    await pumpEventQueue();
    expect(methods(), ['forget']);

    MeteorScreenShare.attach();
    final share = MeteorScreenShare.open();
    await pumpEventQueue();
    expect(methods(), ['forget', 'open']);
    await platformSays('picked', {'share': share.id, 'pick': 'ready'});
    expect(await share.picked, SystemScreenPick.ready);
    share.close();
  });

  test('asks the system for the share and reports what was picked', () async {
    final share = MeteorScreenShare.open();
    await pumpEventQueue();
    expect(calls.last.method, 'open');
    expect(calls.last.arguments, {'share': share.id});

    await platformSays('picked', {'share': share.id, 'pick': 'ready'});

    expect(await share.picked, SystemScreenPick.ready);
    expect(await isDone(share.ended), isFalse);
    share.close();
  });

  test('shares opened before a restart are forgotten only once', () async {
    MeteorScreenShare.open().close();
    MeteorScreenShare.open().close();
    await pumpEventQueue();
    expect(forgets, 1, reason: 'by the attaching before');
    expect(methods().where((method) => method != 'forget'), [
      'open',
      'close',
      'open',
      'close',
    ]);
  });

  for (final (told, pick) in [
    ('cancelled', SystemScreenPick.cancelled),
    ('denied', SystemScreenPick.denied),
    ('failed', SystemScreenPick.failed),
    ('something new', SystemScreenPick.failed),
  ]) {
    test('a share that is $told ends without becoming ready', () async {
      final share = MeteorScreenShare.open();
      await platformSays('picked', {'share': share.id, 'pick': told});

      expect(await share.picked, pick);
      expect(await isDone(share.ended), isTrue);
    });
  }

  test('a share the platform does not take has failed', () async {
    answer = (_) async => throw PlatformException(code: 'failed');
    final share = MeteorScreenShare.open();

    expect(await share.picked, SystemScreenPick.failed);
    expect(await isDone(share.ended), isTrue);
  });

  test(
    'captures what was picked as a local stream with a video track',
    () async {
      final share = MeteorScreenShare.open();
      await platformSays('picked', {'share': share.id, 'pick': 'ready'});
      answer = (call) async => call.method == 'capture'
          ? {'streamId': 's1', 'trackId': 't1', 'width': 1920, 'height': 1080}
          : null;

      final capture = await share.capture();

      expect(calls.last.method, 'capture');
      expect(calls.last.arguments, {'share': share.id});
      expect(capture.stream.id, 's1');
      expect(capture.stream.ownerTag, 'local');
      expect(capture.stream.getAudioTracks(), isEmpty);
      final track = capture.stream.getVideoTracks().single;
      expect(track.id, 't1');
      expect(track.kind, 'video');
      expect(track.enabled, isTrue);
      expect((capture.width, capture.height), (1920, 1080));
      share.close();
    },
  );

  for (final (code, error) in [
    ('denied', SystemScreenCaptureError.denied),
    ('ended', SystemScreenCaptureError.ended),
    ('failed', SystemScreenCaptureError.failed),
    ('something new', SystemScreenCaptureError.failed),
  ]) {
    test('a capture refused as $code throws ${error.name}', () async {
      final share = MeteorScreenShare.open();
      await platformSays('picked', {'share': share.id, 'pick': 'ready'});
      answer = (call) async =>
          call.method == 'capture' ? throw PlatformException(code: code) : null;

      await expectLater(
        share.capture(),
        throwsA(
          isA<SystemScreenCaptureException>().having(
            (exception) => exception.error,
            'error',
            error,
          ),
        ),
      );
      share.close();
    });
  }

  test('a share the system ends is over', () async {
    final share = MeteorScreenShare.open();
    await platformSays('picked', {'share': share.id, 'pick': 'ready'});
    expect(await isDone(share.ended), isFalse);

    await platformSays('ended', {'share': share.id, 'reason': 'ended'});

    expect(await share.ended, SystemScreenEnd.ended);
    expect(await share.picked, SystemScreenPick.ready);
    calls.clear();
    share.close();
    await pumpEventQueue();
    expect(methods(), isEmpty, reason: 'the system has let go of it already');
  });

  for (final (reason, end) in [
    ('denied', SystemScreenEnd.denied),
    ('failed', SystemScreenEnd.failed),
    ('something new', SystemScreenEnd.failed),
    (null, SystemScreenEnd.failed),
  ]) {
    test('a share the system ends as $reason is over as ${end.name}', () async {
      final share = MeteorScreenShare.open();
      await platformSays('picked', {'share': share.id, 'pick': 'ready'});

      await platformSays('ended', {'share': share.id, 'reason': ?reason});

      expect(await share.ended, end);
    });
  }

  test('closing tells the system once and ends the share', () async {
    final share = MeteorScreenShare.open();
    await pumpEventQueue();
    calls.clear();

    share.close();
    share.close();
    await pumpEventQueue();

    expect(calls.single.method, 'close');
    expect(calls.single.arguments, {'share': share.id});
    expect(await share.picked, SystemScreenPick.cancelled);
    expect(await share.ended, SystemScreenEnd.ended);
  });

  test('what the system says of a closed share reaches nobody', () async {
    final first = MeteorScreenShare.open()..close();
    final second = MeteorScreenShare.open();

    await platformSays('picked', {'share': first.id, 'pick': 'ready'});
    await platformSays('ended', {'share': first.id});

    expect(await first.picked, SystemScreenPick.cancelled);
    expect(await isDone(second.ended), isFalse);
    second.close();
  });

  test('opens the settings for screen recording', () async {
    await MeteorScreenShare.openSettings();
    expect(calls.single.method, 'openSettings');
  });

  test('is only there on macOS', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    expect(MeteorScreenShare.isSupported, isFalse);
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    expect(MeteorScreenShare.isSupported, isTrue);
  });
}
