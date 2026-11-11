import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_screen_share/screen_source_watch.dart';

const _channel = MethodChannel('cc.lxy.meteor/screen_sources');

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) answer;

  setUp(() {
    calls = [];
    answer = (call) async => call.method == 'watch' ? true : null;
    messenger.setMockMethodCallHandler(_channel, (call) {
      calls.add(call);
      return answer(call);
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  /// What the plugin tells Dart.
  Future<void> platformSays(String method, Object? arguments) =>
      messenger.handlePlatformMessage(
        _channel.name,
        _channel.codec.encodeMethodCall(MethodCall(method, arguments)),
        (_) {},
      );

  Future<bool> isDone(Future<void> future) async {
    var done = false;
    unawaited(future.then((_) => done = true));
    await pumpEventQueue();
    return done;
  }

  // The first test, as the package attaches once for as long as Dart runs.
  test('attaching forgets the watches of the Dart side before, on Windows '
      'only', () async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    ScreenSourceWatch.attach();
    await pumpEventQueue();
    expect(calls, isEmpty);

    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    ScreenSourceWatch.attach();
    ScreenSourceWatch.attach();
    await pumpEventQueue();
    expect([for (final call in calls) call.method], ['forget']);
  });

  test('watches the source by the id flutter_webrtc lists it under', () async {
    final watch = ScreenSourceWatch.watch('263412');
    await pumpEventQueue();

    expect(calls.single.method, 'watch');
    expect(calls.single.arguments, {'watch': watch.id, 'source': '263412'});
    expect(await isDone(watch.gone), isFalse);
  });

  test('is gone once the platform says so, and not before', () async {
    final watch = ScreenSourceWatch.watch('1');
    final other = ScreenSourceWatch.watch('2');
    await pumpEventQueue();

    await platformSays('gone', {'watch': watch.id});

    expect(await isDone(watch.gone), isTrue);
    expect(await isDone(other.gone), isFalse);
    other.close();
  });

  test('is gone at once for a source that is not there', () async {
    answer = (_) async => false;
    final watch = ScreenSourceWatch.watch('0');

    expect(await isDone(watch.gone), isTrue);
  });

  test('a platform side that fails to watch leaves the source be', () async {
    answer = (_) async => throw PlatformException(code: 'arguments');
    final watch = ScreenSourceWatch.watch('0');

    expect(await isDone(watch.gone), isFalse);
    watch.close();
  });

  test('closing stops watching once, and is gone', () async {
    final watch = ScreenSourceWatch.watch('7');
    await pumpEventQueue();

    watch.close();
    watch.close();
    await pumpEventQueue();

    expect(await isDone(watch.gone), isTrue);
    expect([for (final call in calls) call.method], ['watch', 'unwatch']);
    expect(calls.last.arguments, {'watch': watch.id});
  });

  test(
    'what the platform says of a watch closed or unknown is dropped',
    () async {
      final watch = ScreenSourceWatch.watch('7');
      await pumpEventQueue();
      watch.close();

      await platformSays('gone', {'watch': watch.id});
      await platformSays('gone', {'watch': 999999});
      await platformSays('gone', 'nonsense');

      expect(await isDone(watch.gone), isTrue);
    },
  );
}
