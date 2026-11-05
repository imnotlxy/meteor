import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/linux_notifications.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_service.dart';

import '../support/fake_notification_server.dart';

/// Like the Linux plugin, a notification only becomes cancellable once
/// `show` has returned with its system ID.
class _FakePlugin implements FlutterLocalNotificationsPlugin {
  final List<String?> shownBodies = [];
  final Set<int> visibleIds = {};

  /// Holds `show` back while set, like a `Notify` D-Bus call in flight.
  Completer<void>? showGate;

  DidReceiveNotificationResponseCallback? onResponse;

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async {
    onResponse = onDidReceiveNotificationResponse;
    return true;
  }

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    await showGate?.future;
    shownBodies.add(body);
    visibleIds.add(id);
  }

  @override
  Future<void> cancel({required int id, String? tag}) async {
    visibleIds.remove(id);
  }

  @override
  Future<void> cancelAll() async {
    visibleIds.clear();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Holds every avatar until the test releases it, like a first-time avatar
/// download that is still in flight.
class _SlowAvatars implements NotificationAvatarLoader {
  final List<Completer<PreparedNotificationAvatar?>> pending = [];

  @override
  Future<PreparedNotificationAvatar?> prepare({
    required String roomId,
    required String? avatarUrl,
  }) {
    final completer = Completer<PreparedNotificationAvatar?>();
    pending.add(completer);
    return completer.future;
  }

  void releaseAll() {
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.complete(null);
      }
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Knows the avatar [loadedUrl] as already shown in the app, and answers
/// every download with the avatar [downloadedUrl].
class _KnownAvatars implements NotificationAvatarLoader {
  _KnownAvatars({this.loadedUrl, this.downloadedUrl});

  final String? loadedUrl;
  final String? downloadedUrl;
  final List<String?> downloads = [];

  static PreparedNotificationAvatar _avatar(int width) =>
      PreparedNotificationAvatar(
        width: width,
        height: 1,
        rgbaBytes: Uint8List(width * 4),
        pngBytes: Uint8List(0),
      );

  static final loaded = _avatar(1);
  static final downloaded = _avatar(2);

  @override
  Future<PreparedNotificationAvatar?> prepareLoaded({
    required String roomId,
    required String? avatarUrl,
  }) async => avatarUrl == loadedUrl ? loaded : null;

  @override
  Future<PreparedNotificationAvatar?> prepare({
    required String roomId,
    required String? avatarUrl,
  }) async {
    downloads.add(avatarUrl);
    return avatarUrl == downloadedUrl ? downloaded : null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakePlugin plugin;
  late _SlowAvatars avatars;
  late NotificationService service;

  setUp(() async {
    plugin = _FakePlugin();
    avatars = _SlowAvatars();
    service = NotificationService.forTesting(plugin: plugin, avatars: avatars);
    await service.init();
  });

  test('a click opens the room and raises the window', () async {
    var raised = 0;
    final clickable = NotificationService.forTesting(
      plugin: plugin,
      avatars: avatars,
      raiseWindow: () async => raised++,
    );
    await clickable.init();
    final opened = <String>[];
    final subscription = clickable.onNotificationTapped.listen(opened.add);
    addTearDown(subscription.cancel);

    plugin.onResponse!(
      const NotificationResponse(
        notificationResponseType: NotificationResponseType.selectedNotification,
        payload: '!a:localhost',
      ),
    );
    await pumpEventQueue();

    expect(opened, ['!a:localhost']);
    expect(raised, 1);
  });

  Future<void> show(String roomId, String body) {
    return service.showMessage(
      roomId: roomId,
      roomName: 'Room',
      body: body,
      isMention: false,
      avatarUrl: 'mxc://localhost/avatar',
    );
  }

  test('a room cancelled while its avatar loads stays hidden', () async {
    final shown = show('!a:localhost', 'hello');
    await pumpEventQueue();

    await service.cancelRoom('!a:localhost');
    avatars.releaseAll();
    await shown;

    expect(plugin.shownBodies, isEmpty);
  });

  test('cancelling everything drops shows that are still loading', () async {
    final shown = show('!a:localhost', 'hello');
    await pumpEventQueue();

    await service.cancelAll();
    avatars.releaseAll();
    await shown;

    expect(plugin.shownBodies, isEmpty);
  });

  test('an older show finishing late does not replace a newer one', () async {
    final older = show('!a:localhost', 'older');
    await pumpEventQueue();
    final newer = show('!a:localhost', 'newer');
    await pumpEventQueue();

    avatars.pending[1].complete(null);
    await newer;
    avatars.pending[0].complete(null);
    await older;

    expect(plugin.shownBodies, ['newer']);
  });

  test('cancelling one room leaves other rooms alone', () async {
    final shown = show('!b:localhost', 'other room');
    await pumpEventQueue();

    await service.cancelRoom('!a:localhost');
    avatars.releaseAll();
    await shown;

    expect(plugin.shownBodies, ['other room']);
  });

  group('a cancel while the plugin is still showing', () {
    late Future<void> shown;

    setUp(() async {
      plugin.showGate = Completer<void>();
      shown = show('!a:localhost', 'hello');
      await pumpEventQueue();
      avatars.releaseAll();
      await pumpEventQueue();
    });

    test('removes the room notification once it is up', () async {
      final cancelled = service.cancelRoom('!a:localhost');
      plugin.showGate!.complete();
      await Future.wait([shown, cancelled]);

      expect(plugin.shownBodies, ['hello']);
      expect(plugin.visibleIds, isEmpty);
    });

    test('removes it when everything is cancelled', () async {
      final cancelled = service.cancelAll();
      plugin.showGate!.complete();
      await Future.wait([shown, cancelled]);

      expect(plugin.shownBodies, ['hello']);
      expect(plugin.visibleIds, isEmpty);
    });
  });

  group('on Linux', () {
    const senderUrl = 'mxc://localhost/sender';
    const roomUrl = 'mxc://localhost/room';

    late Directory socketDir;
    late DBusServer bus;
    late FakeNotificationServer server;
    late LinuxNotifications linux;

    setUp(() async {
      socketDir = await Directory.systemTemp.createTemp('meteor-dbus');
      bus = DBusServer();
      final address = await bus.listenAddress(DBusAddress.unix(dir: socketDir));
      server = await FakeNotificationServer.start(DBusClient(address));
      linux = LinuxNotifications(connect: () => DBusClient(address));
    });

    tearDown(() async {
      await bus.close();
      await socketDir.delete(recursive: true);
    });

    Future<NotificationService> startService(_KnownAvatars avatars) async {
      final service = NotificationService.forTesting(
        plugin: plugin,
        avatars: avatars,
        linux: linux,
      );
      // In the app, the launch's connection is up long before any message.
      await linux.start(onOpened: (_) {});
      await service.init();
      return service;
    }

    Future<void> showFrom(NotificationService service) => service.showMessage(
      roomId: '!a:localhost',
      roomName: 'Room',
      body: 'hello',
      isMention: false,
      avatarUrl: roomUrl,
      senderAvatarUrl: senderUrl,
    );

    int? imageWidth() {
      final image = server.received.last.hints['image-data'];
      return image?.asStruct().first.asInt32();
    }

    test('shows the sender as the app has already loaded them', () async {
      final avatars = _KnownAvatars(loadedUrl: senderUrl);
      await showFrom(await startService(avatars));

      expect(imageWidth(), 1);
      expect(avatars.downloads, isEmpty);
      expect(plugin.shownBodies, isEmpty);
    });

    test('downloads no sender but falls back on the room avatar', () async {
      final avatars = _KnownAvatars(downloadedUrl: roomUrl);
      await showFrom(await startService(avatars));

      expect(imageWidth(), 2);
      expect(avatars.downloads, [roomUrl]);
    });

    test('labels the action in the current language', () async {
      final service = await startService(_KnownAvatars());
      await service.setLocalizations(
        appLocalizationsFor(AppLanguage.simplifiedChinese),
      );
      await showFrom(service);

      expect(server.received.last.actions, ['default', '打开']);
    });

    test('a message right after the launch is not lost', () async {
      final service = NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(),
        linux: linux,
      );
      await service.init();

      final arrived = server.arrivals.first;
      await showFrom(service);

      expect((await arrived).body, 'hello');
    });

    test('a bus that never answers does not hold up the launch', () async {
      final socket = await ServerSocket.bind(
        InternetAddress(
          '${socketDir.path}/silent',
          type: InternetAddressType.unix,
        ),
        0,
      );
      addTearDown(socket.close);
      final accepted = socket.first;
      final silent = DBusAddress.unix(path: '${socketDir.path}/silent');

      await NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(),
        linux: LinuxNotifications(connect: () => DBusClient(silent)),
      ).init();
      await accepted;
    });

    test('a click reaches the tap stream', () async {
      final service = await startService(_KnownAvatars());
      final tapped = service.onNotificationTapped.first;
      await showFrom(service);

      await server.click(server.received.single.id);

      expect(await tapped, '!a:localhost');
    });

    test('clicks on the last account\'s notification are ignored', () async {
      final service = await startService(_KnownAvatars());
      final taps = <String>[];
      final subscription = service.onNotificationTapped.listen(taps.add);
      addTearDown(subscription.cancel);
      server.replyGate = Completer();
      final shown = showFrom(service);
      final sent = await server.arrivals.first;

      await service.cancelAll();
      await server.click(sent.id);
      final closed = server.closes.first;
      server.replyGate!.complete();
      await shown;
      expect(await closed, sent.id);
      await server.click(sent.id);

      server.replyGate = null;
      await service.showMessage(
        roomId: '!next:localhost',
        roomName: 'Next account',
        body: 'hello',
        isMention: false,
      );
      final tapped = service.onNotificationTapped.first;
      await server.click(server.received.last.id);
      await tapped;

      expect(taps, ['!next:localhost']);
    });

    test('cancelling closes the room notification once', () async {
      final service = await startService(_KnownAvatars());
      await showFrom(service);
      final id = server.received.single.id;

      final closed = server.closes.first;
      await service.cancelRoom('!a:localhost');
      expect(await closed, id);
      await service.cancelAll();

      await showFrom(service);
      final nextId = server.received.last.id;
      final nextClosed = server.closes.first;
      await service.cancelRoom('!a:localhost');
      await nextClosed;
      expect(server.closedIds, [id, nextId]);
    });
  });
}
