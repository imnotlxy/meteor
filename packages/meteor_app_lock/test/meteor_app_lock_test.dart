import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_app_lock/meteor_app_lock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('cc.lxy.meteor/app_lock');
  final calls = <MethodCall>[];
  Object? answer;

  setUp(() {
    calls.clear();
    answer = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return answer;
        });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('GNU/Linux has no channel and is never asked', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;

    expect(await MeteorAppLock.biometricKind(), isNull);
    expect(
      await MeteorAppLock.authenticate(reason: 'Unlock', cancelLabel: 'Cancel'),
      BiometricOutcome.unavailable,
    );
    await MeteorAppLock.hideFromAppSwitcher(true);

    expect(calls, isEmpty);
  });

  test('reads the kind the platform names', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

    answer = 'faceId';
    expect(await MeteorAppLock.biometricKind(), BiometricKind.faceId);
    answer = null;
    expect(await MeteorAppLock.biometricKind(), isNull);
  });

  test('an outcome it does not know is not a success', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;

    answer = 'success';
    expect(
      await MeteorAppLock.authenticate(reason: 'Unlock', cancelLabel: 'Cancel'),
      BiometricOutcome.success,
    );
    expect(calls.single.arguments, {
      'reason': 'Unlock',
      'cancelLabel': 'Cancel',
    });
    answer = 'something new';
    expect(
      await MeteorAppLock.authenticate(reason: 'Unlock', cancelLabel: 'Cancel'),
      BiometricOutcome.unavailable,
    );
  });

  test('passes on whether the app switcher may show the app', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;

    await MeteorAppLock.hideFromAppSwitcher(true);

    expect(calls.single.method, 'hideFromAppSwitcher');
    expect(calls.single.arguments, {'hidden': true});
  });

  test('only asks to show content where the plugin covers it', () async {
    for (final platform in [
      TargetPlatform.linux,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(MeteorAppLock.coversContent, isFalse);
      await MeteorAppLock.showContent(covering: 1);
    }
    expect(calls, isEmpty);

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      debugDefaultTargetPlatformOverride = platform;
      calls.clear();
      expect(MeteorAppLock.coversContent, isTrue);
      await MeteorAppLock.showContent(covering: 4);
      expect(calls.single.method, 'showContent');
      expect(calls.single.arguments, {'covering': 4});
    }
  });

  test('knows the covering the plugin began last', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    Future<void> covered(int covering) => TestDefaultBinaryMessengerBinding
        .instance
        .defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall('covered', covering)),
          (_) {},
        );
    MeteorAppLock.forgetCovering();
    expect(MeteorAppLock.covering, isNull);

    await MeteorAppLock.hideFromAppSwitcher(true);
    await covered(1);
    expect(MeteorAppLock.covering, 1);
    await covered(2);
    expect(MeteorAppLock.covering, 2);
  });
}
