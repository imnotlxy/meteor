import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';

void main() {
  const channel = MethodChannel('cc.lxy.meteor/app_lock');
  final calls = <String>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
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
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    var finished = false;

    const AppLockSystem().showContent().whenComplete(() => finished = true);
    await tester.idle();
    expect(calls, isEmpty);
    expect(tester.binding.hasScheduledFrame, isTrue);

    await tester.pump();
    expect(calls, isEmpty);
    expect(tester.binding.hasScheduledFrame, isTrue);

    await tester.pump();
    expect(calls, ['showContent']);
    expect(finished, isTrue);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('a platform without a cover is not asked and not waited for', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;

    await const AppLockSystem().showContent();

    expect(calls, isEmpty);
    expect(tester.binding.hasScheduledFrame, isFalse);
    debugDefaultTargetPlatformOverride = null;
  });
}
