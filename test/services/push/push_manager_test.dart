import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/services/push/disabled_push_provider.dart';
import 'package:meteor/services/push/push_manager.dart';
import 'package:meteor/services/push/push_provider.dart';

/// Hands out the launch notification once, the way
/// `FirebaseMessaging.getInitialMessage` does on a cold start.
class _LaunchedFromPushProvider implements PushProvider {
  _LaunchedFromPushProvider(this._launchRoomId);

  String? _launchRoomId;

  @override
  PushProviderKind get kind => PushProviderKind.fcm;

  @override
  Future<void> start() async {}

  @override
  Future<String?> takeLaunchRoomId() async {
    final roomId = _launchRoomId;
    _launchRoomId = null;
    return roomId;
  }

  @override
  Future<PushEndpoint?> currentEndpoint() async => null;

  @override
  Stream<PushEndpoint> get endpointChanges => const Stream.empty();

  @override
  Stream<String> get openedRoomIds => const Stream.empty();

  @override
  Future<void> invalidateEndpoint() async {}

  @override
  Future<void> stop() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dataDir;
  late AppSettingsController settings;

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('meteor_push_test');
    settings = AppSettingsController(dataDir: dataDir.path);
    await settings.setPushProviderKind(PushProviderKind.fcm);
  });

  tearDown(() async {
    settings.dispose();
    await dataDir.delete(recursive: true);
  });

  late List<String> openedRoomIds;

  PushManager launchedManager() {
    final manager = PushManager.forTesting(
      settings: settings,
      dataDir: dataDir.path,
      createProvider: (kind) => switch (kind) {
        PushProviderKind.fcm => _LaunchedFromPushProvider('!launch:localhost'),
        PushProviderKind.disabled => DisabledPushProvider(),
      },
    );
    addTearDown(manager.dispose);
    openedRoomIds = [];
    manager.onOpenRoom = openedRoomIds.add;
    return manager;
  }

  test('opens the room of the push that cold-launched the app', () async {
    final manager = launchedManager();

    await manager.start();
    manager.setAuthenticated(true);
    await pumpEventQueue();

    expect(openedRoomIds, ['!launch:localhost']);
  });

  test('drops the launch push when its session cannot be restored', () async {
    final manager = launchedManager();

    await manager.start();
    await pumpEventQueue();
    manager.setAuthenticated(false);
    await pumpEventQueue();
    manager.setAuthenticated(true);
    await pumpEventQueue();

    expect(openedRoomIds, isEmpty);
  });

  test('drops the launch push when restore fails before it is read', () async {
    final manager = launchedManager()..setAuthenticated(false);

    await manager.start();
    await pumpEventQueue();
    manager.setAuthenticated(true);
    await pumpEventQueue();

    expect(openedRoomIds, isEmpty);
  });
}
