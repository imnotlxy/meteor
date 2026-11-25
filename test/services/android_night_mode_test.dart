import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/android_night_mode.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('cc.lxy.meteor/night_mode');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> received;

  setUp(() {
    received = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      received.add(call);
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('reports each theme mode chosen on Android by name', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final nightMode = AndroidNightMode();

    await nightMode.follow(ThemeMode.system);
    await nightMode.follow(ThemeMode.dark);
    await nightMode.follow(ThemeMode.light);

    expect(received.map((call) => (call.method, call.arguments)), [
      ('set', 'system'),
      ('set', 'dark'),
      ('set', 'light'),
    ]);
  });

  test('reports a theme mode once while it stays', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final nightMode = AndroidNightMode();

    await nightMode.follow(ThemeMode.dark);
    await nightMode.follow(ThemeMode.dark);

    expect(received, hasLength(1));
  });

  test('reports a theme mode again after reporting it failed', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    var failing = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      received.add(call);
      if (failing) {
        throw PlatformException(code: 'unavailable');
      }
      return null;
    });
    final nightMode = AndroidNightMode();

    await nightMode.follow(ThemeMode.dark);
    failing = false;
    await nightMode.follow(ThemeMode.dark);
    await nightMode.follow(ThemeMode.dark);

    expect(received, hasLength(2));
  });

  test('reports a theme mode again where the runner had no channel', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(channel, null);
    final nightMode = AndroidNightMode();

    await nightMode.follow(ThemeMode.dark);
    messenger.setMockMethodCallHandler(channel, (call) async {
      received.add(call);
      return null;
    });
    await nightMode.follow(ThemeMode.dark);

    expect(received, hasLength(1));
  });

  test('reports nothing on other platforms', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;

    await AndroidNightMode().follow(ThemeMode.dark);

    expect(received, isEmpty);
  });
}
