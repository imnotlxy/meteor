import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/models/user_presence.dart';
import 'package:meteor/services/own_presence_reporter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OwnPresenceReporter.presenceFor', () {
    PresenceState presenceFor({
      bool sharingEnabled = true,
      bool isInForeground = true,
      bool isIdle = false,
    }) => OwnPresenceReporter.presenceFor(
      sharingEnabled: sharingEnabled,
      isInForeground: isInForeground,
      isIdle: isIdle,
    );

    test('is online in the foreground', () {
      expect(presenceFor(), PresenceState.online);
    });

    test('is idle in the background or without input', () {
      expect(presenceFor(isInForeground: false), PresenceState.unavailable);
      expect(presenceFor(isIdle: true), PresenceState.unavailable);
    });

    test('is offline whenever sharing is off', () {
      expect(presenceFor(sharingEnabled: false), PresenceState.offline);
      expect(
        presenceFor(sharingEnabled: false, isInForeground: false),
        PresenceState.offline,
      );
    });
  });

  group('OwnPresenceReporter', () {
    late Directory dataDir;
    late AppSettingsController settings;
    late List<PresenceState> sent;
    late DateTime now;
    late OwnPresenceReporter reporter;

    setUp(() async {
      dataDir = await Directory.systemTemp.createTemp('meteor_presence_test');
      settings = AppSettingsController(dataDir: dataDir.path);
      sent = [];
      now = DateTime(2026, 10, 28, 12);
      reporter = OwnPresenceReporter(
        settings: settings,
        idleTimeout: const Duration(minutes: 5),
        send: (presence) async => sent.add(presence),
        now: () => now,
      );
    });

    tearDown(() async {
      settings.dispose();
      await dataDir.delete(recursive: true);
    });

    test('waits for settings before reporting', () async {
      reporter.start();
      addTearDown(reporter.dispose);
      expect(sent, isEmpty);

      await settings.load();
      expect(sent, [PresenceState.online]);
    });

    test('reports lifecycle changes once each', () async {
      await settings.load();
      reporter.start();
      addTearDown(reporter.dispose);

      reporter.setLifecycle(AppLifecycleState.inactive);
      reporter.setLifecycle(AppLifecycleState.hidden);
      reporter.setLifecycle(AppLifecycleState.paused);
      reporter.setLifecycle(AppLifecycleState.resumed);

      expect(sent, [
        PresenceState.online,
        PresenceState.unavailable,
        PresenceState.online,
      ]);
    });

    test('reports offline when sharing is turned off', () async {
      await File('${dataDir.path}/settings.json')
          .writeAsString(jsonEncode({'shareOnlineStatus': false}));
      await settings.load();
      reporter.start();
      addTearDown(reporter.dispose);
      reporter.setLifecycle(AppLifecycleState.paused);

      expect(sent, [PresenceState.offline]);

      await settings.setShareOnlineStatus(true);
      expect(sent, [PresenceState.offline, PresenceState.unavailable]);
    });

    test('resends after a new session starts', () async {
      await settings.load();
      reporter.start();
      addTearDown(reporter.dispose);
      reporter.sessionStarted();

      expect(sent, [PresenceState.online, PresenceState.online]);
    });

    testWidgets('becomes idle without input and online on input', (
      tester,
    ) async {
      await tester.runAsync(settings.load);
      reporter.start();

      now = now.add(const Duration(minutes: 3));
      await tester.pump(const Duration(minutes: 3));
      expect(sent, [PresenceState.online]);

      now = now.add(const Duration(minutes: 2));
      await tester.pump(const Duration(minutes: 2));
      expect(sent, [PresenceState.online, PresenceState.unavailable]);

      await tester.sendKeyEvent(LogicalKeyboardKey.shiftLeft);
      expect(sent, [
        PresenceState.online,
        PresenceState.unavailable,
        PresenceState.online,
      ]);
      reporter.dispose();
    });
  });
}
