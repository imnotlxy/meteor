import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/screen_cast_portal.dart';
import 'package:meteor/services/call/system_screen_picker.dart';

const _channel = MethodChannel('cc.lxy.meteor/screen_share');

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) answer;
  late SystemScreenPicker picker;

  setUp(() {
    calls = [];
    answer = (_) async => null;
    picker = SystemScreenPicker();
    messenger.setMockMethodCallHandler(_channel, (call) {
      calls.add(call);
      return answer(call);
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  int idOf(ScreenCastShare share) => int.parse(share.sourceId.split('-').last);

  Future<void> systemSays(
    String method,
    ScreenCastShare share, [
    String? pick,
    String? reason,
  ]) => messenger.handlePlatformMessage(
    _channel.name,
    _channel.codec.encodeMethodCall(
      MethodCall(method, {
        'share': idOf(share),
        'pick': ?pick,
        'reason': ?reason,
      }),
    ),
    (_) {},
  );

  /// Answers captures with [answer], and everything else with nothing.
  void capturesAnswer(Object? Function() answer_) {
    answer = (call) async => call.method == 'capture' ? answer_() : null;
  }

  test('each share is one the system asks the user for', () async {
    final first = picker.open();
    final second = picker.open();
    await pumpEventQueue();

    expect(first.sourceId, isNot(second.sourceId));
    expect(
      [
        for (final call in calls)
          if (call.method == 'open') (call.arguments as Map)['share'],
      ],
      [idOf(first), idOf(second)],
    );
    first.close();
    second.close();
  });

  for (final (told, pick) in [
    ('ready', ScreenCastPick.ready),
    ('cancelled', ScreenCastPick.cancelled),
    ('denied', ScreenCastPick.denied),
    ('failed', ScreenCastPick.failed),
  ]) {
    test('a share the system calls $told is ${pick.name}', () async {
      final share = picker.open();
      await systemSays('picked', share, told);

      expect(await share.picked, pick);
      share.close();
    });
  }

  test('captures the share under its source', () async {
    final share = picker.open();
    await systemSays('picked', share, 'ready');
    capturesAnswer(
      () => {'streamId': 's', 'trackId': 't', 'width': 1280, 'height': 720},
    );

    final captured = await picker.capture(share.sourceId);

    expect(calls.last.arguments, {'share': idOf(share)});
    expect(captured.stream.getVideoTracks().single.id, 't');
    expect((captured.width, captured.height), (1280, 720));
    share.close();
  });

  test('a capture the system does not allow is a denial', () async {
    final share = picker.open();
    await systemSays('picked', share, 'ready');
    capturesAnswer(() => throw PlatformException(code: 'denied'));

    await expectLater(
      picker.capture(share.sourceId),
      throwsA(isA<ScreenShareDenied>()),
    );
    share.close();
  });

  for (final code in ['failed', 'ended']) {
    test('a capture that $code is a failure', () async {
      final share = picker.open();
      await systemSays('picked', share, 'ready');
      capturesAnswer(() => throw PlatformException(code: code));

      await expectLater(
        picker.capture(share.sourceId),
        throwsA(isA<ScreenCastFailed>()),
      );
      share.close();
    });
  }

  test('a share the system ended has nothing to capture', () async {
    final share = picker.open();
    await systemSays('picked', share, 'ready');
    var ended = false;
    unawaited(share.ended.then((_) => ended = true));

    await systemSays('ended', share);
    await pumpEventQueue();
    expect(ended, isTrue);
    calls.clear();

    await expectLater(
      picker.capture(share.sourceId),
      throwsA(isA<ScreenCastFailed>()),
    );
    expect(calls, isEmpty);
  });

  for (final (reason, end) in [
    ('ended', ScreenCastEnd.ended),
    ('denied', ScreenCastEnd.denied),
    ('failed', ScreenCastEnd.failed),
  ]) {
    test('a share the system ended as $reason ended as ${end.name}', () async {
      final share = picker.open();
      await systemSays('picked', share, 'ready');

      await systemSays('ended', share, null, reason);

      expect(await share.ended, end);
    });
  }

  test('a share the app closed just ended', () async {
    final share = picker.open();
    await systemSays('picked', share, 'ready');

    share.close();

    expect(await share.ended, ScreenCastEnd.ended);
  });

  test('closing a share closes it at the system', () async {
    final share = picker.open();
    await pumpEventQueue();
    calls.clear();

    share.close();
    await pumpEventQueue();

    expect(calls.single.method, 'close');
    expect(calls.single.arguments, {'share': idOf(share)});
    expect(await share.picked, ScreenCastPick.cancelled);
    await expectLater(
      picker.capture(share.sourceId),
      throwsA(isA<ScreenCastFailed>()),
    );
  });
}
