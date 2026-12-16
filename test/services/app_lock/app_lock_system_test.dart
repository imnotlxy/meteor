import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor_app_lock/meteor_app_lock.dart';

void main() {
  const channel = MethodChannel('cc.lxy.meteor/app_lock');
  final calls = <String>[];
  final coverings = <Object?>[];

  Future<void> covered(int covering) => TestDefaultBinaryMessengerBinding
      .instance
      .defaultBinaryMessenger
      .handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall('covered', covering)),
        (_) {},
      );

  setUp(() {
    calls.clear();
    coverings.clear();
    MeteorAppLock.forgetCovering();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          if (call.method == 'showContent') {
            coverings.add((call.arguments as Map)['covering']);
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets('the cover stays until a second frame after the return', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    var finished = false;
    await const AppLockSystem().hideFromAppSwitcher(true);
    await covered(1);
    calls.clear();

    const AppLockSystem().showContent().whenComplete(() => finished = true);
    await tester.idle();
    expect(calls, isEmpty);
    expect(tester.binding.hasScheduledFrame, isTrue);

    await tester.pump();
    expect(calls, isEmpty);
    expect(tester.binding.hasScheduledFrame, isTrue);

    await tester.pump();
    expect(calls, ['showContent']);
    expect(coverings, [1]);
    expect(finished, isTrue);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('a return does not take off the cover of the next time away', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await const AppLockSystem().hideFromAppSwitcher(true);
    await covered(1);

    unawaited(const AppLockSystem().showContent());
    await tester.pump();
    await covered(2);
    await tester.pump();
    expect(coverings, [1]);

    unawaited(const AppLockSystem().showContent());
    await tester.pump();
    await tester.pump();
    expect(coverings, [1, 2]);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('where nothing was covered there is nothing to take off', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await const AppLockSystem().hideFromAppSwitcher(true);
    calls.clear();

    await const AppLockSystem().showContent();

    expect(calls, isEmpty);
    expect(tester.binding.hasScheduledFrame, isFalse);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('a platform without a cover is not asked and not waited for', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;

    await const AppLockSystem().showContent();

    expect(calls, isEmpty);
    expect(tester.binding.hasScheduledFrame, isFalse);
    debugDefaultTargetPlatformOverride = null;
  });
}
