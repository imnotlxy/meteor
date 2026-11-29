import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/app_icon_badge.dart';
import 'package:meteor/services/linux_notifications.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../support/fake_native.dart';
import '../support/fake_notification_server.dart';
import '../support/room_notifications.dart';

class _FakeAppIconBadge implements AppIconBadge {
  final List<int> counts = [];

  @override
  bool isSetByPushes = false;

  @override
  Future<void> show(int count, {required String description}) async {
    counts.add(count);
  }
}

class _ShownMessage {
  const _ShownMessage({required this.body, required this.isMention});

  final String body;
  final bool isMention;
}

class _FakeNotificationService implements NotificationService {
  _FakeNotificationService({this.launchRoomId, this.initGate});

  /// Reported from `init()`, the way launch details are on a cold start.
  final String? launchRoomId;

  /// Holds `init()` back, like a slow plugin initialization.
  final Future<void>? initGate;
  final List<_ShownMessage> shown = [];
  final List<RoomNotification> shownNotifications = [];
  final List<RoomNotification> replaced = [];
  final List<RoomNotification> withdrawn = [];
  final List<Map<String, ReadRoom>> cancelledReadRooms = [];

  @override
  void watchBackgroundReplies() {}

  @override
  Future<void> cancelReadRooms(Map<String, ReadRoom> readRooms) async {
    cancelledReadRooms.add(readRooms);
  }

  @override
  bool keepsNotificationsUp = true;

  @override
  Future<void> cancelReadRoom(String roomId) => cancelRoom(roomId);

  final List<String> cancelledRoomIds = [];
  final List<String> localeNames = [];
  final StreamController<NotificationTarget> _tappedTargets =
      StreamController.broadcast();

  @override
  Stream<NotificationTarget> get onNotificationTapped => _tappedTargets.stream;

  @override
  Future<void> init() async {
    await initGate;
    final roomId = launchRoomId;
    if (roomId != null) {
      _tappedTargets.add(NotificationTarget(roomId: roomId));
    }
  }

  @override
  Future<bool> requestPermission() async => true;

  @override
  Future<void> setLocalizations(AppLocalizations l10n) async {
    localeNames.add(l10n.localeName);
  }

  @override
  Future<void> showMessage(
    RoomNotification notification, {
    bool inPlaceOfWithdrawn = false,
  }) async {
    shown.add(
      _ShownMessage(
        body: notification.line.body,
        isMention: notification.isMention,
      ),
    );
    shownNotifications.add(notification);
  }

  @override
  Future<void> replaceMessage(RoomNotification notification) async {
    replaced.add(notification);
  }

  @override
  Future<void> withdrawMessage(RoomNotification notification) async {
    withdrawn.add(notification);
  }

  @override
  Future<void> cancelRoom(String roomId) async {
    cancelledRoomIds.add(roomId);
  }

  @override
  Future<void> cancelAll() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Keeps the plugin's tap callback so a test can report a tap the way launch
/// details do.
class _TapReportingPlugin implements FlutterLocalNotificationsPlugin {
  DidReceiveNotificationResponseCallback? _onTap;

  void tap(String roomId) {
    _onTap!(
      NotificationResponse(
        notificationResponseType: NotificationResponseType.selectedNotification,
        payload: roomId,
      ),
    );
  }

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async {
    _onTap = onDidReceiveNotificationResponse;
    return true;
  }

  @override
  Future<void> cancelAll() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, Object?> _room({
  required int unread,
  required int mentions,
  String? body,
  Map<String, Object?>? preview,
  String? eventId,
  String senderName = 'tpl2',
  bool isSystem = false,
  bool isDirect = false,
  int timestamp = 0,
  bool isMention = false,
  bool isReplacement = false,
  bool awaitsKey = false,
  String? ringing,
  String id = '!room:localhost',
  String notificationMode = 'allMessages',
  bool isOutdatedVersion = false,
}) {
  return {
    'id': id,
    'name': 'Room',
    'avatarUrl': null,
    'isInvited': false,
    'isEncrypted': false,
    'isEncryptionKnown': true,
    'isPinned': false,
    'isLowPriority': false,
    'isDirect': isDirect,
    'isSpace': false,
    'activeMembersCount': 3,
    'joinedMembersCount': 3,
    'lastMessage': body == null && preview == null
        ? null
        : {
            'eventId': eventId,
            'preview': preview ?? {'type': 'text', 'body': body},
            'timestampMillis': timestamp,
            'senderId': '@tpl2:localhost',
            'senderName': senderName,
            'isOwnMessage': false,
            'isSystem': isSystem,
            'isMention': isMention,
            'isReplacement': isReplacement,
            if (awaitsKey) 'awaitsKey': true,
            'ringing': ?ringing,
          },
    'unreadCount': unread,
    'unreadMentionsCount': mentions,
    'isMarkedUnread': false,
    'isOutdatedVersion': isOutdatedVersion,
    'showsMediaPreviews': true,
    'canSendMessages': true,
    'directUserId': null,
    'aliases': <String>[],
    'folders': <String>[],
    'heroNames': <String>[],
    'notificationMode': notificationMode,
  };
}

const _syncIdle = {'state': 'idle'};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dataDir;
  late AppSettingsController settings;
  late FakeNative native;
  late _FakeNotificationService notifications;
  late _FakeAppIconBadge badge;
  late NotificationCoordinator coordinator;

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('meteor_notif_test');
    settings = AppSettingsController(dataDir: dataDir.path);
    native = FakeNative(responses: {'sync_state': _syncIdle});
    MeteorNative.instanceForTesting = native;
    notifications = _FakeNotificationService();
    badge = _FakeAppIconBadge();
    coordinator = NotificationCoordinator(
      settings: settings,
      taps: NotificationTapRouter(),
      notificationService: notifications,
      appIconBadge: badge,
      // As on Android, where only a ring rings in the system.
      callAlertsTellOf: (kind) => kind == IncomingCallKind.ring,
    );
    await coordinator.start();
    coordinator
      ..setAuthenticated(true)
      ..setLifecycle(AppLifecycleState.paused);
    native.emitRooms([_room(unread: 0, mentions: 0)], wholeList: true);
    await pumpEventQueue();
  });

  tearDown(() async {
    await coordinator.stop();
    MeteorNative.instanceForTesting = null;
    settings.dispose();
    await dataDir.delete(recursive: true);
  });

  Future<void> receive(Map<String, Object?> room) async {
    native.emitRoom(room);
    await pumpEventQueue();
  }

  group('what a message notification carries', () {
    test(
      'its event, sender and the words with and without the sender',
      () async {
        await receive(_room(unread: 0, mentions: 0));
        await receive(
          _room(
            unread: 1,
            mentions: 0,
            body: 'hello',
            eventId: r'$new',
            senderName: 'Ann',
            timestamp: 5,
          ),
        );

        final notification = notifications.shownNotifications.single;
        expect(notification.eventId, r'$new');
        expect(notification.isDirect, isFalse);
        expect(notification.line.senderName, 'Ann');
        expect(notification.line.text, 'hello');
        expect(notification.line.body, contains('Ann'));
        expect(notification.line.body, contains('hello'));
        expect(notification.line.timestamp.millisecondsSinceEpoch, 5);
      },
    );

    test('of the open room goes when the app comes back to it', () async {
      coordinator.setActiveRoom('!room:localhost');
      await pumpEventQueue();
      notifications.cancelledRoomIds.clear();

      coordinator.setLifecycle(AppLifecycleState.resumed);

      expect(notifications.cancelledRoomIds, ['!room:localhost']);
    });

    group('of rooms found read at launch', () {
      Future<void> launchWithCachedRooms() async {
        native.responses['sync_state'] = {'state': 'updating'};
        coordinator.setAuthenticated(false);
        coordinator.setAuthenticated(true);
        notifications.cancelledReadRooms.clear();
        notifications.cancelledRoomIds.clear();
        native.emitRooms([
          _room(
            unread: 0,
            mentions: 0,
            body: 'read',
            eventId: r'$latest',
            timestamp: 7,
          ),
          _room(id: '!unread:localhost', unread: 2, mentions: 0),
        ], wholeList: true);
        await pumpEventQueue();
      }

      test('stay while sync has not caught up, as a push may have put them '
          'up since the rooms were cached', () async {
        await launchWithCachedRooms();
        await receive(_room(unread: 0, mentions: 0));

        expect(notifications.cancelledReadRooms, isEmpty);
        expect(notifications.cancelledRoomIds, isEmpty);
      });

      test(
        'go once sync caught up, with what the rooms are read up to',
        () async {
          await launchWithCachedRooms();

          native.emit('sync_state', _syncIdle);
          await pumpEventQueue();

          final readRooms = notifications.cancelledReadRooms.single;
          expect(readRooms.keys, ['!room:localhost']);
          expect(readRooms['!room:localhost']!.latestEventId, r'$latest');
          expect(
            readRooms['!room:localhost']!.latestTimestamp,
            DateTime.fromMillisecondsSinceEpoch(7),
          );
        },
      );

      test('go when sync caught up before the first room list', () async {
        coordinator.setAuthenticated(false);
        native.emit('sync_state', _syncIdle);
        await pumpEventQueue();
        coordinator.setAuthenticated(true);
        notifications.cancelledReadRooms.clear();

        native.emitRooms([_room(unread: 0, mentions: 0)], wholeList: true);
        await pumpEventQueue();

        expect(notifications.cancelledReadRooms, hasLength(1));
      });

      test('are looked at again once sync has reconnected', () async {
        notifications.cancelledReadRooms.clear();

        native.emit('sync_state', {'state': 'updating'});
        await pumpEventQueue();
        native.emit('sync_state', _syncIdle);
        native.emit('sync_state', _syncIdle);
        await pumpEventQueue();

        expect(notifications.cancelledReadRooms, hasLength(1));
      });

      test(
        'where nothing outlives the app, a read room needs no sync',
        () async {
          notifications.keepsNotificationsUp = false;
          await launchWithCachedRooms();

          await receive(_room(unread: 0, mentions: 0));

          expect(notifications.cancelledRoomIds, ['!room:localhost']);
        },
      );
    });
  });

  group('app icon badge', () {
    const other = '!other:localhost';

    Future<void> listRooms(List<Map<String, Object?>> rooms) async {
      native.emitRooms(rooms, wholeList: true);
      await pumpEventQueue();
    }

    test('adds up the rooms of the room list', () async {
      await listRooms([
        _room(unread: 2, mentions: 0),
        _room(id: other, unread: 3, mentions: 0),
      ]);
      expect(badge.counts.last, 5);
    });

    test('follows a single room, which sends no room list', () async {
      await listRooms([
        _room(unread: 2, mentions: 0),
        _room(id: other, unread: 3, mentions: 0),
      ]);
      await receive(_room(unread: 0, mentions: 0));
      expect(badge.counts.last, 3);
    });

    test('leaves out a room the user moved on from', () async {
      await listRooms([
        _room(unread: 2, mentions: 0),
        _room(id: other, unread: 3, mentions: 0),
      ]);
      await receive({
        ..._room(id: other, unread: 3, mentions: 0),
        'isOutdatedVersion': true,
        'showsMediaPreviews': true,
        'canSendMessages': true,
      });
      expect(badge.counts.last, 2);
    });

    test('a room that stays the same sends nothing', () async {
      await listRooms([_room(unread: 2, mentions: 0)]);
      final sent = badge.counts.length;
      await listRooms([_room(unread: 2, mentions: 0, body: 'edited')]);
      await receive(_room(unread: 2, mentions: 0, body: 'edited again'));
      expect(badge.counts, hasLength(sent));
    });

    test('switching accounts clears it and starts from the next one', () async {
      await listRooms([_room(unread: 2, mentions: 0)]);

      coordinator.setAuthenticated(false);
      expect(badge.counts.last, 0);

      native.emit('foreground_account', 'next');
      coordinator.setAuthenticated(true);
      expect(badge.counts.last, 0);

      // What the app first hears of an account is all of its rooms.
      native.emitRoom(_room(id: other, unread: 1, mentions: 0), 'next');
      await pumpEventQueue();
      expect(badge.counts.last, 1);
      native.emitRoom(_room(id: other, unread: 4, mentions: 0), 'next');
      await pumpEventQueue();
      expect(badge.counts.last, 4);
    });

    group('after pushes may have set it', () {
      Future<void> comeBack() async {
        coordinator
          ..setLifecycle(AppLifecycleState.paused)
          ..setLifecycle(AppLifecycleState.resumed);
        await pumpEventQueue();
      }

      setUp(() {
        coordinator.setLifecycle(AppLifecycleState.resumed);
        badge
          ..isSetByPushes = true
          ..counts.clear();
      });

      test('coming back restores the count, even an unchanged one', () async {
        await listRooms([_room(unread: 2, mentions: 0)]);
        await comeBack();
        expect(badge.counts, [2, 2]);
      });

      test('coming back reads the rooms, as sync may tell nothing', () async {
        await listRooms([_room(unread: 2, mentions: 0)]);
        native.setRooms([
          _room(unread: 2, mentions: 0),
          _room(id: other, unread: 3, mentions: 0),
          _room(id: '!old:localhost', unread: 9, mentions: 0)
            ..['isOutdatedVersion'] = true,
        ]);
        await comeBack();
        expect(badge.counts.last, 5);
      });

      test('without a list to read it waits for the next one', () async {
        await listRooms([_room(unread: 2, mentions: 0)]);
        native.dropRooms();
        await comeBack();
        expect(badge.counts, [2]);
        await listRooms([_room(unread: 2, mentions: 0)]);
        expect(badge.counts, [2, 2]);
      });

      test('nothing is read while signed out', () async {
        coordinator.setAuthenticated(false);
        final reads = native.roomListReads;
        await comeBack();
        expect(native.roomListReads, reads);
      });

      test('staying in the foreground reads nothing', () async {
        await listRooms([_room(unread: 2, mentions: 0)]);
        final reads = native.roomListReads;
        coordinator.setLifecycle(AppLifecycleState.resumed);
        await pumpEventQueue();
        expect(native.roomListReads, reads);
      });
    });

    test('a badge only the app sets is not sent again on return', () async {
      await listRooms([_room(unread: 2, mentions: 0)]);
      coordinator
        ..setLifecycle(AppLifecycleState.paused)
        ..setLifecycle(AppLifecycleState.resumed);
      final reads = native.roomListReads;
      await pumpEventQueue();
      expect(native.roomListReads, reads);
      expect(badge.counts, [0, 2]);
    });

    test('updates of a stopped session do not bring it back', () async {
      await listRooms([_room(unread: 2, mentions: 0)]);
      coordinator.setAuthenticated(false);
      await listRooms([_room(unread: 2, mentions: 0)]);
      await receive(_room(unread: 3, mentions: 0));
      expect(badge.counts.last, 0);
    });
  });

  group('room notification modes', () {
    Map<String, Object?> plain(String mode, {String id = '!room:localhost'}) =>
        _room(
          id: id,
          notificationMode: mode,
          unread: 1,
          mentions: 0,
          body: 'plain',
          timestamp: 1,
        );

    Map<String, Object?> mention(String mode) => _room(
      notificationMode: mode,
      unread: 1,
      mentions: 1,
      body: '@tpl1 look',
      timestamp: 2,
      isMention: true,
    );

    test('all messages notifies for plain messages', () async {
      await receive(plain('allMessages'));
      expect(notifications.shown, hasLength(1));
    });

    test('mentions only skips plain messages but notifies mentions', () async {
      await receive(plain('mentionsOnly'));
      expect(notifications.shown, isEmpty);
      await receive(mention('mentionsOnly'));
      expect(notifications.shown.single.isMention, isTrue);
    });

    test('mute skips plain messages and mentions', () async {
      await receive(plain('mute'));
      await receive(mention('mute'));
      expect(notifications.shown, isEmpty);
    });

    test('muting one room leaves other rooms notifying', () async {
      native.emitRooms([
        _room(unread: 0, mentions: 0, notificationMode: 'mute'),
        _room(id: '!other:localhost', unread: 0, mentions: 0),
      ], wholeList: true);
      await pumpEventQueue();

      await receive(plain('mute'));
      await receive(plain('allMessages', id: '!other:localhost'));

      expect(notifications.shown, hasLength(1));
    });

    test('the global switch overrides a room set to all messages', () async {
      await settings.setNotificationsEnabled(false);
      await receive(mention('allMessages'));
      expect(notifications.shown, isEmpty);
    });

    test('global mentions only narrows a room set to all messages', () async {
      await settings.setNotifyMentionsOnly(true);
      await receive(plain('allMessages'));
      expect(notifications.shown, isEmpty);
      await receive(mention('allMessages'));
      expect(notifications.shown, hasLength(1));
    });
  });

  test('a room followed to its new version stops notifying', () async {
    await receive(
      _room(
        unread: 1,
        mentions: 0,
        body: 'old room',
        timestamp: 1,
        isOutdatedVersion: true,
      ),
    );

    expect(notifications.shown, isEmpty);
    expect(notifications.cancelledRoomIds, contains('!room:localhost'));
  });

  test(
    'mentions-only notifies for the mention but not later plain messages',
    () async {
      await settings.setNotifyMentionsOnly(true);

      await receive(
        _room(
          unread: 1,
          mentions: 1,
          body: '@tpl1 look',
          timestamp: 1,
          isMention: true,
        ),
      );
      await receive(
        _room(unread: 2, mentions: 1, body: 'plain one', timestamp: 2),
      );
      await receive(
        _room(unread: 3, mentions: 1, body: 'plain two', timestamp: 3),
      );

      expect(notifications.shown, hasLength(1));
      expect(notifications.shown.single.isMention, isTrue);
      expect(notifications.shown.single.body, contains('@tpl1 look'));
    },
  );

  test(
    'plain messages after an unread mention are not styled as mentions',
    () async {
      await receive(
        _room(
          unread: 1,
          mentions: 1,
          body: '@tpl1 look',
          timestamp: 1,
          isMention: true,
        ),
      );
      await receive(
        _room(unread: 2, mentions: 1, body: 'plain one', timestamp: 2),
      );

      expect(notifications.shown.map((message) => message.isMention), [
        true,
        false,
      ]);
    },
  );

  test('switching the app language notifies nothing', () async {
    final audio = _room(
      unread: 1,
      mentions: 0,
      preview: {'type': 'audio'},
      eventId: r'$audio',
      timestamp: 1,
    );
    await receive(audio);
    expect(notifications.shown, hasLength(1));

    await settings.setLanguage(AppLanguage.simplifiedChinese);
    native.emitRooms([audio], wholeList: true);
    await pumpEventQueue();
    await receive(audio);

    expect(notifications.shown, hasLength(1));
  });

  group('a reaction shown over the latest message', () {
    Map<String, Object?> reacted(Map<String, Object?> room) {
      final covered = room['lastMessage']! as Map<String, Object?>;
      return {
        ...room,
        'lastMessage': {
          ...covered,
          'eventId': r'$reaction',
          'timestampMillis': 9,
          'preview': {
            'type': 'reaction',
            'key': '👍',
            'message': {'type': 'text', 'body': 'mine'},
          },
          'covered': covered,
        },
      };
    }

    Map<String, Object?> message(String body, String eventId, int timestamp) =>
        _room(
          unread: 1,
          mentions: 0,
          body: body,
          eventId: eventId,
          timestamp: timestamp,
        );

    test('notifies nothing', () async {
      final one = message('one', r'$one', 1);
      await receive(one);
      notifications.shown.clear();

      await receive(reacted(one));
      await receive(one);

      expect(notifications.shown, isEmpty);
    });

    test('lets a message that came with it notify', () async {
      await receive(message('one', r'$one', 1));
      notifications.shown.clear();

      await receive(reacted(message('two', r'$two', 2)));

      expect(notifications.shown.map((message) => message.body), ['tpl2: two']);
    });

    test('does not hold back a message timed before it', () async {
      final one = message('one', r'$one', 1);
      await receive(one);
      await receive(reacted(one));
      notifications.shown.clear();

      await receive(message('two', r'$two', 2));

      expect(notifications.shown.map((message) => message.body), ['tpl2: two']);
    });
  });

  test('a newer message in an unread room notifies again', () async {
    await receive(
      _room(
        unread: 1,
        mentions: 0,
        body: 'one',
        eventId: r'$one',
        timestamp: 1,
      ),
    );
    await receive(
      _room(
        unread: 1,
        mentions: 0,
        body: 'two',
        eventId: r'$two',
        timestamp: 1,
      ),
    );

    expect(notifications.shown.map((message) => message.body), [
      'tpl2: one',
      'tpl2: two',
    ]);
  });

  test(
    'a latest message that unknown events being shown reveal does not notify',
    () async {
      await receive(
        _room(
          unread: 1,
          mentions: 0,
          body: 'one',
          eventId: r'$one',
          timestamp: 1,
        ),
      );
      coordinator.rebaseline();
      await receive(
        _room(
          unread: 1,
          mentions: 0,
          body: 'Sunny',
          eventId: r'$weather',
          timestamp: 2,
        ),
      );
      await receive(
        _room(
          unread: 2,
          mentions: 0,
          body: 'two',
          eventId: r'$two',
          timestamp: 3,
        ),
      );

      expect(notifications.shown.map((message) => message.body), [
        'tpl2: one',
        'tpl2: two',
      ]);
    },
  );

  test('an edit standing in for an unread message does not notify', () async {
    await receive(
      _room(
        unread: 1,
        mentions: 0,
        body: 'typo',
        eventId: r'$original',
        timestamp: 1,
      ),
    );
    await receive(
      _room(
        unread: 1,
        mentions: 0,
        body: 'fixed',
        eventId: r'$original',
        timestamp: 2,
        isReplacement: true,
      ),
    );

    expect(notifications.shown.map((message) => message.body), ['tpl2: typo']);
  });

  group('a summary whose counts run ahead of its latest message', () {
    Map<String, Object?> message(
      String text, {
      required int unread,
      int mentions = 0,
      int? timestamp,
      bool isMention = false,
    }) => _room(
      unread: unread,
      mentions: mentions,
      body: text,
      eventId: '\$$text',
      timestamp: timestamp ?? unread,
      isMention: isMention,
    );

    Iterable<String> shownBodies() =>
        notifications.shown.map((message) => message.body);

    setUp(() async {
      await receive(message('one', unread: 1));
      notifications.shown.clear();
    });

    test('notifies once, with the message the rise was for', () async {
      await receive(message('one', unread: 2, timestamp: 1));
      expect(notifications.shown, isEmpty);

      await receive(message('two', unread: 2));

      expect(shownBodies(), ['tpl2: two']);
    });

    test('keeps the rise for a message sent earlier than the last', () async {
      await receive(message('two', unread: 2, timestamp: 5));
      notifications.shown.clear();

      await receive(message('two', unread: 3, timestamp: 5));
      await receive(message('delayed', unread: 3, timestamp: 4));

      expect(shownBodies(), ['tpl2: delayed']);
    });

    test('keeps the rise in mentions for the message it was for', () async {
      await receive(message('one', unread: 2, mentions: 1, timestamp: 1));
      await receive(message('@tpl1 look', unread: 2, mentions: 1));

      expect(notifications.shown.single.isMention, isTrue);
    });

    test('a count that drops again leaves no rise behind', () async {
      await receive(message('one', unread: 2, timestamp: 1));
      await receive(message('one', unread: 1, timestamp: 1));
      await receive(message('older', unread: 1, timestamp: 0));

      expect(notifications.shown, isEmpty);
    });

    test('a rise that no message follows shows nothing old', () async {
      await receive(message('one', unread: 5, mentions: 2, timestamp: 1));

      expect(notifications.shown, isEmpty);
    });

    test('a summary arriving out of order does not repeat a message', () async {
      await receive(message('two', unread: 2));
      await receive(message('one', unread: 2, timestamp: 1));
      await receive(message('two', unread: 2));

      expect(shownBodies(), ['tpl2: two']);
    });

    group('of a message decrypted late', () {
      Map<String, Object?> encrypted({required int unread, String? text}) =>
          _room(
            unread: unread,
            mentions: 0,
            preview: text == null
                ? {'type': 'unableToDecrypt'}
                : {'type': 'text', 'body': text},
            eventId: r'$secret',
            timestamp: 2,
          );

      group('with its key perhaps on the way', () {
        final awaiting = {
          ...encrypted(unread: 1),
          'lastMessage': {
            ...encrypted(unread: 1)['lastMessage']! as Map<String, Object?>,
            'awaitsKey': true,
          },
        };

        setUp(() async {
          await receive(
            _room(
              unread: 0,
              mentions: 0,
              body: 'old',
              eventId: r'$old',
              timestamp: 1,
            ),
          );
          notifications.shown.clear();
          await receive(awaiting);
        });

        test('counts at once and tells nothing yet', () async {
          expect(notifications.shown, isEmpty);
          expect(badge.counts.last, 1);
        });

        test('tells of the message once it reads', () async {
          await receive(encrypted(unread: 1, text: 'secret'));

          expect(shownBodies(), ['tpl2: secret']);
          expect(notifications.replaced, isEmpty);
        });

        test('tells of the message as unreadable once the wait ends', () async {
          await receive(encrypted(unread: 1));

          expect(notifications.shown, hasLength(1));
        });

        test('tells of it once however often the row goes out', () async {
          await receive(awaiting);
          await receive(encrypted(unread: 1, text: 'secret'));
          await receive(encrypted(unread: 1, text: 'secret'));

          expect(shownBodies(), ['tpl2: secret']);
        });
      });

      test('notifies when the count rises along with the content', () async {
        await receive(encrypted(unread: 1));
        notifications.shown.clear();

        await receive(encrypted(unread: 2, text: 'secret'));

        expect(shownBodies(), ['tpl2: secret']);
      });

      test('waits for the content when the count rises first', () async {
        await receive(encrypted(unread: 1));
        notifications.shown.clear();

        await receive(encrypted(unread: 2));
        expect(notifications.shown, isEmpty);

        await receive(encrypted(unread: 2, text: 'secret'));

        expect(shownBodies(), ['tpl2: secret']);
      });

      test('stays quiet when decryption adds nothing unread', () async {
        await receive(encrypted(unread: 1));
        notifications.shown.clear();

        await receive(encrypted(unread: 1, text: 'secret'));

        expect(notifications.shown, isEmpty);
      });

      test('has the notification read well once the key comes', () async {
        await receive(encrypted(unread: 1));

        await receive(encrypted(unread: 1, text: 'secret'));

        final replaced = notifications.replaced.single;
        expect(replaced.line.body, 'tpl2: secret');
        expect(replaced.eventId, r'$secret');
        expect(
          replaced.line.timestamp,
          notifications.shownNotifications.last.line.timestamp,
        );
      });

      test(
        'remembers what it told through summaries that change nothing',
        () async {
          await receive(encrypted(unread: 1));
          await receive(encrypted(unread: 1));

          await receive(encrypted(unread: 1, text: 'secret'));

          expect(notifications.replaced.single.line.body, 'tpl2: secret');
        },
      );

      test(
        'leaves the notification when an older message comes back',
        () async {
          await receive(encrypted(unread: 1));

          await receive(
            _room(
              unread: 1,
              mentions: 0,
              body: 'older',
              eventId: r'$older',
              timestamp: 1,
            ),
          );

          expect(notifications.replaced, isEmpty);
        },
      );

      test('has it read well only once', () async {
        await receive(encrypted(unread: 1));
        await receive(encrypted(unread: 1, text: 'secret'));
        await receive(encrypted(unread: 1));
        await receive(encrypted(unread: 1, text: 'secret'));

        expect(notifications.replaced, hasLength(1));
      });

      test('leaves a message alone that was not told as unreadable', () async {
        await receive(encrypted(unread: 1, text: 'secret'));
        await receive(encrypted(unread: 1, text: 'secret'));

        expect(notifications.replaced, isEmpty);
      });

      test('leaves alone what no notification was shown for', () async {
        await settings.setNotificationsEnabled(false);
        await receive(encrypted(unread: 1));
        await settings.setNotificationsEnabled(true);

        await receive(encrypted(unread: 1, text: 'secret'));

        expect(notifications.replaced, isEmpty);
      });
    });
  });

  group('of a call', () {
    Map<String, Object?> call({
      required int unread,
      String? ringing,
      bool readable = true,
      bool awaitsKey = false,
    }) => _room(
      unread: unread,
      mentions: 0,
      preview: readable
          ? {'type': 'call', 'isVideo': false}
          : {'type': 'unableToDecrypt'},
      eventId: r'$ring',
      timestamp: 2,
      ringing: ringing,
      awaitsKey: awaitsKey,
    );

    setUp(() => settings.setCallsEnabled(true));

    test('ringing leaves it to the alerts of the call', () async {
      await receive(call(unread: 1, ringing: 'ring'));

      expect(notifications.shown, isEmpty);
      expect(badge.counts.last, 1);
    });

    test('with calls off, ringing is told of as a message', () async {
      await settings.setCallsEnabled(false);
      await receive(call(unread: 1, ringing: 'ring'));

      expect(notifications.shownNotifications.single.eventId, r'$ring');
    });

    test('turning calls on while it rings hands it over to the alerts of '
        'the call', () async {
      await settings.setCallsEnabled(false);
      await receive(call(unread: 1, ringing: 'ring'));
      final told = notifications.shownNotifications.single;

      await settings.setCallsEnabled(true);
      await pumpEventQueue();

      final withdrawn = notifications.withdrawn.single;
      expect(withdrawn.eventId, r'$ring');
      expect(withdrawn.line.isSameMessageAs(told.line), isTrue);
    });

    test('turning calls off while it rings tells of it as a message', () async {
      await receive(call(unread: 1, ringing: 'ring'));

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shownNotifications.single.eventId, r'$ring');
      expect(notifications.withdrawn, isEmpty);
    });

    test('turning calls off and on again tells of it once', () async {
      await receive(call(unread: 1, ringing: 'ring'));

      await settings.setCallsEnabled(false);
      await settings.setCallsEnabled(true);
      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shown, hasLength(2));
      expect(notifications.withdrawn, hasLength(1));
    });

    test('turning calls on takes back nothing that was not told', () async {
      await receive(call(unread: 1, ringing: 'ring'));
      await settings.setNotificationsEnabled(false);
      await settings.setCallsEnabled(false);
      await settings.setCallsEnabled(true);
      await pumpEventQueue();

      expect(notifications.shown, isEmpty);
      expect(notifications.withdrawn, isEmpty);
    });

    test('turning calls off leaves alone what was told as a message', () async {
      await receive(call(unread: 1, ringing: 'notification'));

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shown, hasLength(1));
    });

    test(
      'turning calls off tells nothing of a ring that was no news',
      () async {
        coordinator.rebaseline();
        await receive(call(unread: 1, ringing: 'ring'));

        await settings.setCallsEnabled(false);
        await pumpEventQueue();

        expect(notifications.shown, isEmpty);
      },
    );

    test('turning calls off after it rang tells nothing more', () async {
      await receive(call(unread: 1, ringing: 'ring'));
      await receive(call(unread: 1));

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shown, isEmpty);
    });

    test('tells of it where its alerts tell nothing of its kind', () async {
      await receive(call(unread: 1, ringing: 'notification'));

      expect(notifications.shown, hasLength(1));
    });

    test('tells of one that did not ring', () async {
      await receive(call(unread: 1));

      expect(notifications.shown, hasLength(1));
    });

    test('stays quiet once it no longer rings', () async {
      await receive(call(unread: 1, ringing: 'ring'));
      await receive(call(unread: 1));

      expect(notifications.shown, isEmpty);
    });

    test('tells nothing while its key may be on the way', () async {
      await receive(call(unread: 1, readable: false, awaitsKey: true));
      await receive(call(unread: 1, ringing: 'ring'));

      expect(notifications.shown, isEmpty);
      expect(notifications.withdrawn, isEmpty);
    });

    test('takes back what told of it as unreadable once its key shows it '
        'rings', () async {
      await receive(call(unread: 1, readable: false));
      final told = notifications.shownNotifications.single;

      await receive(call(unread: 1, ringing: 'ring'));

      final withdrawn = notifications.withdrawn.single;
      expect(withdrawn.eventId, r'$ring');
      expect(withdrawn.line.isSameMessageAs(told.line), isTrue);
      expect(notifications.replaced, isEmpty);
      expect(notifications.shown, hasLength(1));
    });

    test('takes back what told of it before its caller was known to be in '
        'the call', () async {
      await receive(call(unread: 1));
      final told = notifications.shownNotifications.single;

      await receive(call(unread: 1, ringing: 'ring'));

      final withdrawn = notifications.withdrawn.single;
      expect(withdrawn.eventId, r'$ring');
      expect(withdrawn.line.isSameMessageAs(told.line), isTrue);
      expect(notifications.shown, hasLength(1));
    });

    test(
      'takes back nothing the alerts of the call told of all along',
      () async {
        await receive(call(unread: 1, ringing: 'ring'));
        await receive(call(unread: 2, ringing: 'ring'));

        expect(notifications.shown, isEmpty);
        expect(notifications.withdrawn, isEmpty);
      },
    );
  });

  group('sender prefix', () {
    test('keeps the name of a member called You', () async {
      await receive(
        _room(
          unread: 1,
          mentions: 0,
          body: 'hi',
          senderName: 'You',
          timestamp: 1,
        ),
      );
      expect(notifications.shown.single.body, 'You: hi');
    });

    test('is left out in a direct chat', () async {
      await receive(
        _room(unread: 1, mentions: 0, body: 'hi', isDirect: true, timestamp: 1),
      );
      expect(notifications.shown.single.body, 'hi');
    });

    test('is left out for an event without a human sender', () async {
      await receive(
        _room(
          unread: 1,
          mentions: 0,
          preview: {'type': 'invitation'},
          senderName: '',
          isSystem: true,
          timestamp: 1,
        ),
      );
      expect(notifications.shown.single.body, isNot(contains(':')));
    });
  });

  test('stopping does not wait for a call lost with the session bus', () async {
    final socketDir = await Directory.systemTemp.createTemp('meteor-dbus');
    addTearDown(() => socketDir.delete(recursive: true));
    final bus = DBusServer();
    final address = await bus.listenAddress(DBusAddress.unix(dir: socketDir));
    final server = await FakeNotificationServer.start(DBusClient(address));
    final client = DBusClient(address);
    final linux = LinuxNotifications(connect: () => client);
    // In the app, the launch's connection is up long before any message.
    await linux.start(LinuxNotificationHandlers(onOpened: (_) {}));
    final service = NotificationService.forTesting(
      plugin: _TapReportingPlugin(),
      avatars: NotificationAvatarLoader.instance,
      linux: linux,
    );
    final running = NotificationCoordinator(
      settings: settings,
      taps: NotificationTapRouter(),
      notificationService: service,
    );
    await running.start();
    running
      ..setAuthenticated(true)
      ..setLifecycle(AppLifecycleState.paused);
    native.emitRooms([_room(unread: 0, mentions: 0)], wholeList: true);
    await pumpEventQueue();

    server.replyGate = Completer();
    final arrived = server.arrivals.first;
    await receive(_room(unread: 1, mentions: 0, body: 'hi', timestamp: 1));
    await arrived;

    await bus.close();
    await running.stop();

    // The client only notices through the event loop, and a call made before
    // that goes unanswered.
    var closed = false;
    while (!closed) {
      unawaited(
        client.getId().then<void>((_) {}, onError: (_) => closed = true),
      );
      await pumpEventQueue();
    }
    await service.showMessage(
      roomNotification(
        roomId: '!later:localhost',
        roomName: 'Later',
        body: 'hello',
        isMention: false,
      ),
    );
    await service.cancelRoom('!later:localhost');
    await service.cancelAll();

    expect(server.received, hasLength(1));
  });

  test('pushes shown while the app is in front follow its rules', () async {
    final told = <(bool, String?, String?)>[];
    final telling = NotificationCoordinator(
      settings: settings,
      taps: NotificationTapRouter(),
      notificationService: _FakeNotificationService(),
      appIconBadge: _FakeAppIconBadge(),
      runningAccountId: () => 'a',
      tellForegroundRule: ({
        required notifies,
        required openRoomId,
        required accountId,
      }) async => told.add((notifies, openRoomId, accountId)),
    );
    await telling.start();
    addTearDown(telling.stop);

    telling.setActiveRoom('!open:localhost');
    await settings.setNotifyWhenAppInForeground(false);
    telling.setActiveRoom(null);

    expect(told, [
      (true, null, 'a'),
      (true, '!open:localhost', 'a'),
      (false, '!open:localhost', 'a'),
      (false, null, 'a'),
    ]);
  });

  test('a stop while starting leaves nothing subscribed', () async {
    final initGate = Completer<void>();
    final service = _FakeNotificationService(initGate: initGate.future);
    final stopped = NotificationCoordinator(
      settings: settings,
      taps: NotificationTapRouter(),
      notificationService: service,
    );

    final started = stopped.start();
    await stopped.stop();
    initGate.complete();
    await started;
    service.localeNames.clear();
    await settings.setLanguage(AppLanguage.simplifiedChinese);

    expect(service.localeNames, isEmpty);
  });

  group('cold-launch notification tap', () {
    late NotificationCoordinator launched;
    late NotificationTapRouter taps;
    late List<String> openedRoomIds;

    setUp(() async {
      openedRoomIds = [];
      taps = NotificationTapRouter()
        ..onOpen = (target) => openedRoomIds.add(target.roomId);
      launched = NotificationCoordinator(
        settings: settings,
        taps: taps,
        notificationService: _FakeNotificationService(
          launchRoomId: '!launch:localhost',
        ),
      );
      await launched.start();
      await pumpEventQueue();
    });

    tearDown(() => launched.stop());

    test('opens the room once the restored session is authenticated', () async {
      expect(openedRoomIds, isEmpty);

      taps.setAuthenticated(true);

      expect(openedRoomIds, ['!launch:localhost']);
    });

    test('is dropped when the session could not be restored', () async {
      taps
        ..setAuthenticated(false)
        ..setAuthenticated(true);

      expect(openedRoomIds, isEmpty);
    });

    test(
      'is dropped when it arrives after the session failed to restore',
      () async {
        final initGate = Completer<void>();
        final openedRoomIds = <String>[];
        final taps = NotificationTapRouter()
          ..onOpen = (target) => openedRoomIds.add(target.roomId);
        final coordinator = NotificationCoordinator(
          settings: settings,
          taps: taps,
          notificationService: _FakeNotificationService(
            launchRoomId: '!late:localhost',
            initGate: initGate.future,
          ),
        );
        addTearDown(coordinator.stop);

        final started = coordinator.start();
        taps.setAuthenticated(false);
        initGate.complete();
        await started;
        await pumpEventQueue();
        taps.setAuthenticated(true);

        expect(openedRoomIds, isEmpty);
      },
    );
  });

  group('notification tap reported before the coordinator starts', () {
    late List<String> openedRoomIds;
    late NotificationTapRouter taps;
    late NotificationCoordinator launched;

    // Mirrors `main()`: the service is initialized, and reports the launch
    // tap, before `MainApp` creates and starts the coordinator.
    setUp(() async {
      final plugin = _TapReportingPlugin();
      final service = NotificationService.forTesting(
        plugin: plugin,
        avatars: NotificationAvatarLoader.instance,
      );
      await service.init();
      plugin.tap('!launch:localhost');
      await pumpEventQueue();

      openedRoomIds = [];
      taps = NotificationTapRouter()
        ..onOpen = (target) => openedRoomIds.add(target.roomId);
      launched = NotificationCoordinator(
        settings: settings,
        taps: taps,
        notificationService: service,
      );
      await launched.start();
      await pumpEventQueue();
    });

    tearDown(() => launched.stop());

    test('opens the room once the restored session is authenticated', () {
      taps.setAuthenticated(true);

      expect(openedRoomIds, ['!launch:localhost']);
    });

    test('is dropped when the session could not be restored', () {
      taps
        ..setAuthenticated(false)
        ..setAuthenticated(true);

      expect(openedRoomIds, isEmpty);
    });
  });
}
