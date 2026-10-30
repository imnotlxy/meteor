import 'dart:async';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_service.dart';

/// Like the Linux plugin, a notification only becomes cancellable once
/// `show` has returned with its system ID.
class _FakePlugin implements FlutterLocalNotificationsPlugin {
  final List<String?> shownBodies = [];
  final Set<int> visibleIds = {};

  /// Holds `show` back while set, like a `Notify` D-Bus call in flight.
  Completer<void>? showGate;

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async => true;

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
}
