import 'dart:async';
import 'dart:io';

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/push/disabled_push_provider.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/push/push_manager.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/services/push/push_registration_store.dart';

/// Hands out the launch notification once, the way
/// `FirebaseMessaging.getInitialMessage` does on a cold start.
class _LaunchedFromPushProvider implements PushProvider {
  _LaunchedFromPushProvider(String? launchRoomId, {String? accountId})
    : _launchPush = launchRoomId == null
          ? null
          : _push(launchRoomId, accountId: accountId);

  PushMessage? _launchPush;
  final StreamController<PushMessage> opened = StreamController.broadcast();
  final StreamController<void> losses = StreamController.broadcast();

  @override
  Future<void> start() async {}

  @override
  Future<PushMessage?> takeLaunchPush() async {
    final push = _launchPush;
    _launchPush = null;
    return push;
  }

  @override
  Future<PushEndpoint?> currentEndpoint() async => null;

  @override
  Stream<PushEndpoint> get endpointChanges => const Stream.empty();

  @override
  Stream<PushMessage> get openedPushes => opened.stream;

  @override
  Stream<void> get endpointLosses => losses.stream;

  @override
  Future<void> invalidateEndpoint() async {}

  @override
  Future<void> stop() async {}
}

/// Already holds a transport token, like FCM after its first launch.
class _RegisteredProvider extends _LaunchedFromPushProvider {
  _RegisteredProvider(this.endpoint) : super(null);

  final PushEndpoint endpoint;

  @override
  Future<PushEndpoint?> currentEndpoint() async => endpoint;
}

/// Hands out the launch notification only once [launchPush] completes,
/// like `getInitialMessage` waiting on a slow Firebase initialization.
class _SlowLaunchProvider extends _LaunchedFromPushProvider {
  _SlowLaunchProvider() : super(null);

  final Completer<void> launchPushRequested = Completer<void>();
  final Completer<PushMessage?> launchPush = Completer<PushMessage?>();

  @override
  Future<PushMessage?> takeLaunchPush() {
    launchPushRequested.complete();
    return launchPush.future;
  }
}

/// Finishes [start] only once [started] completes, like FCM waiting on the
/// permission prompt, and records its lifecycle calls.
class _SlowStartProvider extends _RegisteredProvider {
  _SlowStartProvider(super.endpoint);

  final Completer<void> startCalled = Completer<void>();
  final Completer<void> started = Completer<void>();
  final List<String> calls = [];

  @override
  Future<void> start() async {
    calls.add('start');
    startCalled.complete();
    await started.future;
    calls.add('started');
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
  }
}

/// Records the pusher commands sent to Rust.
class _PusherNative extends MeteorNative {
  _PusherNative() : super.forTesting();

  final List<String> commands = [];

  /// Turns down every `set_pusher`, like a homeserver that is down.
  bool refusePushers = false;

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    commands.add('$name ${args['pushkey']}');
    if (refusePushers && name == 'set_pusher') {
      return NativeCommandResult(
        ok: false,
        error: 'down',
        json: null,
        bytes: null,
      );
    }
    return NativeCommandResult(ok: true, error: null, json: null, bytes: null);
  }
}

/// Finds [stored] only once [loaded] completes, like a slow disk.
class _SlowStore extends PushRegistrationStore {
  _SlowStore(String dataDir, this.stored) : super(dataDir: dataDir);

  final PushRegistration stored;
  final Completer<void> loaded = Completer<void>();

  @override
  Future<PushRegistration?> load() async {
    await loaded.future;
    return stored;
  }
}

/// Lets the events given to [manager] arrive, then waits for the work they
/// queued, which writes to the disk and takes as long as the disk takes.
Future<void> _settled(PushManager manager) async {
  await pumpEventQueue();
  await manager.idle;
}

/// Disposes [manager] once its queued work is done, so that none of it is
/// still writing when the test's data directory goes.
void _disposeWhenIdle(PushManager manager) => addTearDown(() async {
  await manager.idle;
  manager.dispose();
});

PushMessage _push(String roomId, {String? accountId}) =>
    PushMessage(roomId: roomId, eventId: r'$event', accountId: accountId);

PushEndpoint _endpoint(String pushkey) => PushEndpoint(
  pushkey: pushkey,
  appId: 'cc.lxy.meteor',
  gatewayUrl: 'https://push.example.org/_matrix/push/v1/notify',
);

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
  late NotificationTapRouter taps;

  /// Drives both like `MainApp` does.
  void setAuthenticated(PushManager manager, bool authenticated) {
    manager.setAuthenticated(authenticated);
    taps.setAuthenticated(authenticated);
  }

  PushManager launchedManager() {
    openedRoomIds = [];
    taps = NotificationTapRouter()
      ..onOpen = (target) => openedRoomIds.add(target.roomId);
    final manager = PushManager.forTesting(
      settings: settings,
      taps: taps,
      dataDir: dataDir.path,
      createProvider: (kind) => switch (kind) {
        PushProviderKind.fcm => _LaunchedFromPushProvider('!launch:localhost'),
        PushProviderKind.disabled ||
        PushProviderKind.unifiedPush => DisabledPushProvider(),
      },
    );
    addTearDown(manager.dispose);
    return manager;
  }

  test('opens the room of the push that cold-launched the app', () async {
    final manager = launchedManager();

    await manager.start();
    setAuthenticated(manager, true);
    await pumpEventQueue();

    expect(openedRoomIds, ['!launch:localhost']);
  });

  test('drops the launch push when its session cannot be restored', () async {
    final manager = launchedManager();

    await manager.start();
    await pumpEventQueue();
    setAuthenticated(manager, false);
    await pumpEventQueue();
    setAuthenticated(manager, true);
    await pumpEventQueue();

    expect(openedRoomIds, isEmpty);
  });

  test('drops the launch push when restore fails before it is read', () async {
    final manager = launchedManager();
    setAuthenticated(manager, false);

    await manager.start();
    await pumpEventQueue();
    setAuthenticated(manager, true);
    await pumpEventQueue();

    expect(openedRoomIds, isEmpty);
  });

  test(
    'drops a launch push read only after another account signs in',
    () async {
      openedRoomIds = [];
      taps = NotificationTapRouter()
        ..onOpen = (target) => openedRoomIds.add(target.roomId);
      final provider = _SlowLaunchProvider();
      final manager = PushManager.forTesting(
        settings: settings,
        taps: taps,
        dataDir: dataDir.path,
        createProvider: (kind) => switch (kind) {
          PushProviderKind.fcm => provider,
          PushProviderKind.disabled ||
          PushProviderKind.unifiedPush => DisabledPushProvider(),
        },
      );
      addTearDown(manager.dispose);

      unawaited(manager.start());
      await provider.launchPushRequested.future;
      setAuthenticated(manager, false);
      setAuthenticated(manager, true);
      provider.launchPush.complete(_push('!launch:localhost'));
      await pumpEventQueue();

      expect(openedRoomIds, isEmpty);
    },
  );

  test('stops a provider disposed while it was still starting', () async {
    final native = _PusherNative();
    MeteorNative.instanceForTesting = native;
    addTearDown(() => MeteorNative.instanceForTesting = null);
    final provider = _SlowStartProvider(_endpoint('token'));
    final manager = PushManager.forTesting(
      settings: settings,
      taps: NotificationTapRouter(),
      dataDir: dataDir.path,
      createProvider: (kind) => switch (kind) {
        PushProviderKind.fcm => provider,
        PushProviderKind.disabled ||
        PushProviderKind.unifiedPush => DisabledPushProvider(),
      },
    );

    unawaited(manager.start());
    manager.setAuthenticated(true);
    await provider.startCalled.future;
    expect(provider.calls, ['start']);

    manager.dispose();
    provider.started.complete();
    await pumpEventQueue();

    expect(provider.calls, ['start', 'stop', 'started', 'stop']);
    expect(native.commands, isEmpty);
  });

  test('registers no pusher before the stored one is loaded', () async {
    final native = _PusherNative();
    MeteorNative.instanceForTesting = native;
    addTearDown(() => MeteorNative.instanceForTesting = null);
    final store = _SlowStore(
      dataDir.path,
      PushRegistration(
        providerId: PushProviderKind.fcm.id,
        endpoint: _endpoint('old-token'),
      ),
    );
    final manager = PushManager.forTesting(
      settings: settings,
      taps: NotificationTapRouter(),
      dataDir: dataDir.path,
      store: store,
      createProvider: (kind) => switch (kind) {
        PushProviderKind.fcm => _RegisteredProvider(_endpoint('new-token')),
        PushProviderKind.disabled ||
        PushProviderKind.unifiedPush => DisabledPushProvider(),
      },
    );
    _disposeWhenIdle(manager);

    final started = manager.start();
    manager.setAuthenticated(true);
    await pumpEventQueue();
    expect(native.commands, isEmpty);

    store.loaded.complete();
    await started;
    await _settled(manager);

    expect(native.commands.take(2), [
      'set_pusher new-token',
      'delete_pusher old-token',
    ]);
  });

  group('with several accounts', () {
    late String runningId;
    late List<String> switches;
    late List<NotificationTarget> opened;
    late Future<void> Function(String) onSwitch;

    /// Drives the router like `MainApp` does, against accounts 'mine' (in
    /// front) and 'other'.
    PushManager managerFor(_LaunchedFromPushProvider provider) {
      runningId = 'mine';
      switches = [];
      opened = [];
      onSwitch = (accountId) async {
        if (accountId != 'mine' && accountId != 'other') {
          throw HubException('not signed in');
        }
      };
      taps = NotificationTapRouter(
        runningAccountId: () async => runningId,
        switchToAccount: (accountId) {
          switches.add(accountId);
          return onSwitch(accountId);
        },
      )..onOpen = opened.add;
      final manager = PushManager.forTesting(
        settings: settings,
        taps: taps,
        dataDir: dataDir.path,
        createProvider: (kind) => switch (kind) {
          PushProviderKind.fcm => provider,
          PushProviderKind.disabled ||
          PushProviderKind.unifiedPush => DisabledPushProvider(),
        },
      );
      addTearDown(manager.dispose);
      return manager;
    }

    Future<void> bringToFront(PushManager manager, String accountId) async {
      runningId = accountId;
      setAuthenticated(manager, false);
      setAuthenticated(manager, true);
      await pumpEventQueue();
    }

    test('the launch push of the account in front opens there', () async {
      final manager = managerFor(
        _LaunchedFromPushProvider('!launch:localhost', accountId: 'mine'),
      );

      await manager.start();
      setAuthenticated(manager, true);
      await pumpEventQueue();

      expect(switches, isEmpty);
      expect(opened, [
        const NotificationTarget(
          accountId: 'mine',
          roomId: '!launch:localhost',
          eventId: r'$event',
        ),
      ]);
    });

    test(
      'the launch push of another account switches to it and opens there',
      () async {
        final manager = managerFor(
          _LaunchedFromPushProvider('!launch:localhost', accountId: 'other'),
        );

        await manager.start();
        setAuthenticated(manager, true);
        await pumpEventQueue();

        expect(switches, ['other']);
        expect(opened, isEmpty);

        await bringToFront(manager, 'other');

        expect(opened.map((target) => (target.accountId, target.roomId)), [
          ('other', '!launch:localhost'),
        ]);
      },
    );

    test(
      'a push tapped while running switches to its account and opens there',
      () async {
        final provider = _LaunchedFromPushProvider(null);
        final manager = managerFor(provider);
        await manager.start();
        setAuthenticated(manager, true);
        await pumpEventQueue();

        provider.opened.add(_push('!tapped:localhost', accountId: 'other'));
        await pumpEventQueue();

        expect(switches, ['other']);
        expect(opened, isEmpty);

        await bringToFront(manager, 'other');

        expect(opened, [
          const NotificationTarget(
            accountId: 'other',
            roomId: '!tapped:localhost',
            eventId: r'$event',
          ),
        ]);
      },
    );

    test('the push of an account no longer signed in is dropped', () async {
      final provider = _LaunchedFromPushProvider(null);
      final manager = managerFor(provider);
      await manager.start();
      setAuthenticated(manager, true);
      await pumpEventQueue();

      provider.opened.add(_push('!tapped:localhost', accountId: 'gone'));
      await pumpEventQueue();
      await bringToFront(manager, 'mine');

      expect(switches, ['gone']);
      expect(opened, isEmpty);
    });
  });

  test('removes the pusher of an endpoint the provider lost', () async {
    final native = _PusherNative();
    MeteorNative.instanceForTesting = native;
    addTearDown(() => MeteorNative.instanceForTesting = null);
    final provider = _RegisteredProvider(_endpoint('endpoint'));
    final manager = PushManager.forTesting(
      settings: settings,
      taps: NotificationTapRouter(),
      dataDir: dataDir.path,
      createProvider: (kind) => switch (kind) {
        PushProviderKind.fcm => provider,
        PushProviderKind.disabled ||
        PushProviderKind.unifiedPush => DisabledPushProvider(),
      },
    );
    _disposeWhenIdle(manager);
    await manager.start();
    manager.setAuthenticated(true);
    await _settled(manager);
    expect(native.commands, ['set_pusher endpoint']);

    provider.losses.add(null);
    await _settled(manager);

    expect(native.commands, ['set_pusher endpoint', 'delete_pusher endpoint']);
    expect(await PushRegistrationStore(dataDir: dataDir.path).load(), isNull);
  });

  test('a lost endpoint leaves the pusher of another provider', () async {
    final native = _PusherNative();
    MeteorNative.instanceForTesting = native;
    addTearDown(() => MeteorNative.instanceForTesting = null);
    await PushRegistrationStore(dataDir: dataDir.path).save(
      PushRegistration(
        providerId: PushProviderKind.unifiedPush.id,
        endpoint: _endpoint('other'),
      ),
    );
    final provider = _LaunchedFromPushProvider(null);
    final manager = PushManager.forTesting(
      settings: settings,
      taps: NotificationTapRouter(),
      dataDir: dataDir.path,
      createProvider: (kind) => switch (kind) {
        PushProviderKind.fcm => provider,
        PushProviderKind.disabled ||
        PushProviderKind.unifiedPush => DisabledPushProvider(),
      },
    );
    _disposeWhenIdle(manager);
    await manager.start();
    await _settled(manager);

    provider.losses.add(null);
    await _settled(manager);

    expect(native.commands, isEmpty);
    expect(
      (await PushRegistrationStore(dataDir: dataDir.path).load())?.providerId,
      PushProviderKind.unifiedPush.id,
    );
  });

  test('does not try again to register an endpoint lost meanwhile', () async {
    final native = _PusherNative()..refusePushers = true;
    MeteorNative.instanceForTesting = native;
    addTearDown(() => MeteorNative.instanceForTesting = null);
    final provider = _RegisteredProvider(_endpoint('endpoint'));
    final manager = PushManager.forTesting(
      settings: settings,
      taps: NotificationTapRouter(),
      dataDir: dataDir.path,
      createProvider: (kind) => switch (kind) {
        PushProviderKind.fcm => provider,
        PushProviderKind.disabled ||
        PushProviderKind.unifiedPush => DisabledPushProvider(),
      },
    );
    _disposeWhenIdle(manager);
    await manager.start();
    manager.setAuthenticated(true);
    await _settled(manager);
    expect(native.commands, ['set_pusher endpoint']);
    expect(manager.retryPending, isTrue);

    provider.losses.add(null);
    await _settled(manager);

    expect(manager.retryPending, isFalse);
  });

  test('a loss told of before the endpoint was registered leaves the '
      'registration', () async {
    final native = _PusherNative();
    MeteorNative.instanceForTesting = native;
    addTearDown(() => MeteorNative.instanceForTesting = null);
    final provider = _LosingOnStartProvider(_endpoint('endpoint'));
    final manager = PushManager.forTesting(
      settings: settings,
      taps: NotificationTapRouter(),
      dataDir: dataDir.path,
      createProvider: (kind) => switch (kind) {
        PushProviderKind.fcm => provider,
        PushProviderKind.disabled ||
        PushProviderKind.unifiedPush => DisabledPushProvider(),
      },
    );
    _disposeWhenIdle(manager);

    await manager.start();
    manager.setAuthenticated(true);
    await _settled(manager);

    expect(native.commands, ['set_pusher endpoint']);
    expect(
      (await PushRegistrationStore(
        dataDir: dataDir.path,
      ).load())?.endpoint.pushkey,
      'endpoint',
    );
  });
}

/// Tells on starting that the endpoint of an earlier run is gone, as the
/// UnifiedPush provider does before its distributor gave a new one.
class _LosingOnStartProvider extends _RegisteredProvider {
  _LosingOnStartProvider(super.endpoint);

  @override
  Future<void> start() async => losses.add(null);
}
