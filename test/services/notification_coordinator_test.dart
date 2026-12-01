import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/app_icon_badge.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/linux_desktop_notifications.dart';
import 'package:meteor/services/notification_actions.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../support/fake_native.dart';
import '../support/builders.dart';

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

  @override
  bool get presentsInRust => false;

  @override
  LinuxDesktopNotifications? get linuxNotifications => null;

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

  final List<RoomNotification> withdrawnAsRedacted = [];

  @override
  Future<void> withdrawRedacted(RoomNotification notification) async {
    withdrawnAsRedacted.add(notification);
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
  return roomJson(
    id: id,
    isDirect: isDirect,
    lastMessage: body == null && preview == null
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
    unreadCount: unread,
    unreadMentionsCount: mentions,
    isOutdatedVersion: isOutdatedVersion,
    notificationMode: notificationMode,
  );
}

const _syncIdle = {'state': 'idle'};

/// A `notification` event as Rust sends it: what to tell of an event, judged
/// and worded there.
Map<String, Object?> _news({
  String action = 'tell',
  String roomId = '!room:localhost',
  String eventId = r'$new',
  String status = 'event',
  String title = 'Room',
  String body = 'Ann: hello',
  String text = 'hello',
  bool isMention = false,
  bool isDirect = false,
  bool isUnreadable = false,
  String? ringing,
  int timestamp = 5,
}) {
  final shows = status == 'event';
  return {
    'action': action,
    'notification': {
      'status': status,
      'roomId': roomId,
      'eventId': eventId,
      'roomName': title,
      'roomAvatarUrl': 'mxc://localhost/room',
      'roomAvatarPath': '/avatars/room',
      'isDirect': isDirect,
      'senderId': '@ann:localhost',
      'senderName': 'Ann',
      'senderAvatarUrl': 'mxc://localhost/ann',
      'senderAvatarPath': '/avatars/ann',
      'timestampMillis': timestamp,
      'isMention': isMention,
      'isNoisy': true,
      'awaitingKey': false,
      'isUnreadable': isUnreadable,
      'title': shows ? title : null,
      'body': shows ? body : null,
      'text': shows ? text : null,
      if (ringing != null)
        'ringing': {
          'roomId': roomId,
          'eventId': eventId,
          'caller': '@ann:localhost',
          'kind': ringing,
          'intent': 'audio',
          'expiresAtMillis': 90000,
        },
    },
  };
}

/// What Rust answers of an event that is nothing to tell of.
Map<String, Object?> _standsNoMore(Map<String, Object?> args) => {
  'status': 'filteredOut',
  'roomId': args['roomId'],
  'eventId': args['eventId'],
  'isDirect': false,
  'isMention': false,
  'isNoisy': false,
  'awaitingKey': false,
  'isUnreadable': true,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dataDir;
  late AppSettingsController settings;
  late FakeNative native;
  late _FakeNotificationService notifications;
  late _FakeAppIconBadge badge;
  late NotificationCoordinator coordinator;

  /// What Rust says of each event when asked how it stands, by event: as
  /// it told of it, unless a test has it read or taken back since.
  late Map<String, Map<String, Object?>> standing;

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('meteor_notif_test');
    settings = AppSettingsController(dataDir: dataDir.path);
    standing = {};
    native = FakeNative(
      responses: {
        'sync_state': _syncIdle,
        'standing_notification': (Map<String, Object?> args) =>
            standing[args['eventId']] ?? _standsNoMore(args),
      },
    );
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

  /// Rust tells of an event, or of what became of one, and says the same
  /// of it when asked how it stands.
  Future<void> told(Map<String, Object?> news) async {
    final notification = news['notification']! as Map<String, Object?>;
    if (news['action'] != 'withdraw') {
      standing[notification['eventId']! as String] = notification;
    }
    native.emit('notification', news);
    await pumpEventQueue();
  }

  /// Rust would say of the event that nothing is to tell of it by now.
  void standsNoMore(String eventId) => standing.remove(eventId);

  group('what a message notification carries', () {
    test('the event, the sender and the words as Rust gave them', () async {
      await told(_news(body: 'Ann：你好', text: '你好', isMention: true));

      final notification = notifications.shownNotifications.single;
      expect(notification.roomId, '!room:localhost');
      expect(notification.roomName, 'Room');
      expect(notification.eventId, r'$new');
      expect(notification.isDirect, isFalse);
      expect(notification.isMention, isTrue);
      expect(notification.isUnreadable, isFalse);
      expect(notification.avatarUrl, 'mxc://localhost/room');
      expect(notification.avatarPath, '/avatars/room');
      expect(notification.senderAvatarUrl, 'mxc://localhost/ann');
      expect(notification.senderAvatarPath, '/avatars/ann');
      expect(notification.line.senderId, '@ann:localhost');
      expect(notification.line.senderName, 'Ann');
      expect(notification.line.text, '你好');
      expect(notification.line.body, 'Ann：你好');
      expect(notification.line.eventId, r'$new');
      expect(notification.line.timestamp.millisecondsSinceEpoch, 5);
    });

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

  group('what Rust tells of', () {
    test('is shown, each event in its turn', () async {
      await told(_news());
      await told(_news(eventId: r'$next', body: 'Ann: more', timestamp: 6));

      expect(notifications.shown.map((shown) => shown.body), [
        'Ann: hello',
        'Ann: more',
      ]);
    });

    test('shows nothing where Rust held it back', () async {
      await told(_news(status: 'filteredOut'));
      await told(_news(status: 'redacted'));
      await told(_news(status: 'notFound'));

      expect(notifications.shown, isEmpty);
    });

    test('shows nothing while signed out', () async {
      coordinator.setAuthenticated(false);

      await told(_news());

      expect(notifications.shown, isEmpty);
    });

    test('shows nothing of the room open in front, and clears what is up of '
        'it', () async {
      coordinator
        ..setLifecycle(AppLifecycleState.resumed)
        ..setActiveRoom('!room:localhost');
      await pumpEventQueue();
      notifications.cancelledRoomIds.clear();

      await told(_news());

      expect(notifications.shown, isEmpty);
      expect(notifications.cancelledRoomIds, ['!room:localhost']);
    });

    test('shows the open room once the app is no longer in front', () async {
      coordinator.setActiveRoom('!room:localhost');

      await told(_news());

      expect(notifications.shown, hasLength(1));
    });

    test('shows another room than the one open in front', () async {
      coordinator
        ..setLifecycle(AppLifecycleState.resumed)
        ..setActiveRoom('!open:localhost');

      await told(_news());

      expect(notifications.shown, hasLength(1));
    });

    test('in front, shows nothing unless the user wants notifications '
        'then', () async {
      coordinator.setLifecycle(AppLifecycleState.resumed);
      await settings.setNotifyWhenAppInForeground(false);
      await told(_news());
      expect(notifications.shown, isEmpty);

      coordinator.setLifecycle(AppLifecycleState.paused);
      await told(_news(eventId: r'$next'));
      expect(notifications.shown, hasLength(1));
    });

    test('goes once its room is read, here or elsewhere', () async {
      await receive(_room(unread: 1, mentions: 0, body: 'hello'));
      await told(_news());
      notifications.cancelledRoomIds.clear();

      await receive(_room(unread: 0, mentions: 0, body: 'hello'));

      expect(notifications.cancelledRoomIds, ['!room:localhost']);
    });

    test('stays while its room is unread', () async {
      await told(_news());
      notifications.cancelledRoomIds.clear();

      await receive(_room(unread: 1, mentions: 0, body: 'hello'));
      await receive(_room(unread: 2, mentions: 0, body: 'more'));

      expect(notifications.cancelledRoomIds, isEmpty);
    });

    group('is asked about once more right before it shows', () {
      /// Rust's answer to how the event stands, held back until released.
      Completer<void> asking() =>
          native.gates['standing_notification'] = Completer<void>();

      test('and shows as Rust says by then', () async {
        final news = _news(isUnreadable: true, body: 'Ann: Unable to decrypt');
        standing[r'$new'] =
            _news(body: 'Ann: secret', text: 'secret')['notification']!
                as Map<String, Object?>;

        native.emit('notification', news);
        await pumpEventQueue();

        expect(native.argsOf('standing_notification').single, {
          'roomId': '!room:localhost',
          'eventId': r'$new',
        });
        final shown = notifications.shownNotifications.single;
        expect(shown.line.body, 'Ann: secret');
        expect(shown.isUnreadable, isFalse);
      });

      test('and shows nothing where its room was read before it got '
          'here', () async {
        await receive(_room(unread: 1, mentions: 0, body: 'hello'));
        await receive(_room(unread: 0, mentions: 0, body: 'hello'));
        notifications.cancelledRoomIds.clear();

        native.emit('notification', _news());
        await pumpEventQueue();

        expect(notifications.shown, isEmpty);
      });

      test('and shows nothing where its room is read while Rust '
          'answers', () async {
        await receive(_room(unread: 1, mentions: 0, body: 'hello'));
        final answer = asking();
        await told(_news());
        expect(notifications.shown, isEmpty);

        await receive(_room(unread: 0, mentions: 0, body: 'hello'));
        answer.complete();
        await pumpEventQueue();

        expect(notifications.shown, isEmpty);
      });

      test('and shows nothing where the user left its room while Rust '
          'answers', () async {
        final answer = asking();
        await told(_news());

        native.emitRooms([
          _room(id: '!other:localhost', unread: 0, mentions: 0),
        ], wholeList: true);
        await pumpEventQueue();
        answer.complete();
        await pumpEventQueue();

        expect(notifications.shown, isEmpty);
      });

      test('and shows nothing where notifications are switched off while '
          'Rust answers', () async {
        final answer = asking();
        await told(_news());

        await settings.setNotificationsEnabled(false);
        answer.complete();
        await pumpEventQueue();

        expect(notifications.shown, isEmpty);
      });

      test('and shows nothing where its room is opened in front while Rust '
          'answers', () async {
        final answer = asking();
        await told(_news());

        coordinator
          ..setLifecycle(AppLifecycleState.resumed)
          ..setActiveRoom('!room:localhost');
        answer.complete();
        await pumpEventQueue();

        expect(notifications.shown, isEmpty);
      });

      test('and gives way to a newer event told of while Rust '
          'answers', () async {
        final answer = asking();
        await told(_news(eventId: r'$older', body: 'Ann: older'));
        await told(_news(eventId: r'$newer', body: 'Ann: newer'));

        answer.complete();
        await pumpEventQueue();

        expect(notifications.shown.map((shown) => shown.body), ['Ann: newer']);
      });

      test('and shows nothing where Rust can\'t say', () async {
        native.responses['standing_notification'] = FakeNative.notFaked;

        native.emit('notification', _news());
        await pumpEventQueue();

        expect(notifications.shown, isEmpty);
      });
    });

    group('by the switches as the app has them', () {
      Object? toldSwitches() =>
          native.argsOf('set_notification_switches').lastOrNull;

      test('which Rust is told at the start and with every change', () async {
        expect(toldSwitches(), {'enabled': true, 'mentionsOnly': false});

        await settings.setNotifyMentionsOnly(true);
        expect(toldSwitches(), {'enabled': true, 'mentionsOnly': true});

        await settings.setNotificationsEnabled(false);
        expect(toldSwitches(), {'enabled': false, 'mentionsOnly': true});
      });

      test('shows nothing with notifications off, whatever Rust tells '
          'of', () async {
        await settings.setNotificationsEnabled(false);

        await told(_news(isMention: true));

        expect(notifications.shown, isEmpty);
      });

      test('shows only mentions with mentions only, whatever Rust tells '
          'of', () async {
        await settings.setNotifyMentionsOnly(true);

        await told(_news());
        await told(_news(eventId: r'$mention', isMention: true));

        expect(notifications.shownNotifications.single.eventId, r'$mention');
      });

      test('also where the settings file could not be written', () async {
        // Nothing can be written beside a file that is where the directory
        // of the settings should be.
        final file = File('${dataDir.path}/not-a-directory')..createSync();
        final unwritable = AppSettingsController(dataDir: file.path);
        final withUnwritable = NotificationCoordinator(
          settings: unwritable,
          taps: NotificationTapRouter(),
          notificationService: notifications,
          appIconBadge: badge,
        );
        await coordinator.stop();
        await withUnwritable.start();
        addTearDown(() async {
          await withUnwritable.stop();
          unwritable.dispose();
        });
        withUnwritable
          ..setAuthenticated(true)
          ..setLifecycle(AppLifecycleState.paused);
        native.emitRooms([_room(unread: 0, mentions: 0)], wholeList: true);
        await pumpEventQueue();

        await expectLater(
          unwritable.setNotificationsEnabled(false),
          throwsA(isA<FileSystemException>()),
        );
        await told(_news());

        expect(unwritable.notificationsEnabled, isFalse);
        expect(toldSwitches(), {'enabled': false, 'mentionsOnly': false});
        expect(notifications.shown, isEmpty);
      });
    });

    group('a message that was redacted', () {
      Map<String, Object?> redacted(String eventId, int timestamp) {
        final news = _news(
          action: 'withdraw',
          status: 'redacted',
          eventId: eventId,
          timestamp: timestamp,
        );
        final notification = news['notification']! as Map<String, Object?>;
        return {
          'action': 'withdraw',
          'notification': {
            'status': 'redacted',
            'roomId': notification['roomId'],
            'eventId': eventId,
            'isDirect': false,
            'senderId': '@ann:localhost',
            'timestampMillis': timestamp,
            'isMention': false,
            'isNoisy': false,
            'awaitingKey': false,
            'isUnreadable': true,
          },
        };
      }

      test('is taken out of its notification though a newer one was told of '
          'since', () async {
        await told(_news(eventId: r'$oops', timestamp: 5));
        final shown = notifications.shownNotifications.single;
        await told(_news(eventId: r'$fine', timestamp: 6));

        await told(redacted(r'$oops', 5));

        final gone = notifications.withdrawnAsRedacted.single;
        expect(gone.roomId, '!room:localhost');
        expect(gone.eventId, r'$oops');
        expect(gone.line.isSameMessageAs(shown.line), isTrue);
        expect(gone.line.senderId, '@ann:localhost');
        expect(gone.line.timestamp, shown.line.timestamp);
        expect(notifications.withdrawn, isEmpty);
        expect(notifications.cancelledRoomIds, isEmpty);
      });

      test('is taken out of what the system shows though this never told '
          'of it', () async {
        await told(redacted(r'$pushed', 5));

        expect(notifications.withdrawnAsRedacted.single.eventId, r'$pushed');
      });

      test('is no longer one to read better or to hand to a call\'s '
          'alerts', () async {
        await told(_news(isUnreadable: true));
        await told(redacted(r'$new', 5));

        await told(_news(action: 'replace', text: 'secret'));

        expect(notifications.replaced, isEmpty);
      });
    });

    test('a summary that awaits its key counts at once and shows nothing '
        'yet', () async {
      await receive(
        _room(
          unread: 1,
          mentions: 0,
          preview: {'type': 'unableToDecrypt'},
          eventId: r'$secret',
          timestamp: 2,
          awaitsKey: true,
        ),
      );

      expect(notifications.shown, isEmpty);
      expect(badge.counts.last, 1);
    });

    test('a room summary alone shows nothing, whatever it says', () async {
      await receive(
        _room(
          unread: 3,
          mentions: 1,
          body: 'hello',
          eventId: r'$new',
          timestamp: 9,
          isMention: true,
        ),
      );

      expect(notifications.shown, isEmpty);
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

  test('what was told of a room goes once the room is followed to its new '
      'version', () async {
    await told(_news());
    notifications.cancelledRoomIds.clear();

    await receive(
      _room(
        unread: 1,
        mentions: 0,
        body: 'old room',
        timestamp: 1,
        isOutdatedVersion: true,
      ),
    );

    expect(notifications.cancelledRoomIds, contains('!room:localhost'));
  });

  test('the system\'s languages changing while the app follows them '
      'changes the language Rust words in', () async {
    final dispatcher = TestWidgetsFlutterBinding.instance.platformDispatcher;
    addTearDown(dispatcher.clearLocalesTestValue);
    List<Object?> toldLocales() => [
      for (final args in native.argsOf('set_notification_locales'))
        args['locales'],
    ];
    expect(toldLocales().last, 'en');

    dispatcher.localesTestValue = const [
      Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    ];
    await pumpEventQueue();

    expect(toldLocales().last, 'zh-Hans');
  });

  test('Rust is told the language the interface shows, which it words '
      'notifications in', () async {
    List<Object?> toldLocales() => [
      for (final args in native.argsOf('set_notification_locales'))
        args['locales'],
    ];
    expect(toldLocales().last, 'en');

    await settings.setLanguage(AppLanguage.simplifiedChinese);
    await pumpEventQueue();

    expect(toldLocales().last, 'zh-Hans');
    expect(notifications.shown, isEmpty);
  });

  group('of a message that reads differently later', () {
    test('has the notification read well once the key comes', () async {
      await told(
        _news(body: 'Ann: Unable to decrypt message', isUnreadable: true),
      );
      expect(notifications.shownNotifications.single.isUnreadable, isTrue);

      await told(_news(action: 'replace', body: 'Ann: secret', text: 'secret'));

      final replaced = notifications.replaced.single;
      expect(replaced.eventId, r'$new');
      expect(replaced.line.text, 'secret');
      expect(replaced.isUnreadable, isFalse);
      expect(notifications.shown, hasLength(1));
    });

    test('leaves alone what no notification was shown for', () async {
      coordinator.setLifecycle(AppLifecycleState.resumed);
      await settings.setNotifyWhenAppInForeground(false);
      await told(_news(isUnreadable: true));

      await told(_news(action: 'replace', text: 'secret'));

      expect(notifications.shown, isEmpty);
      expect(notifications.replaced, isEmpty);
    });

    test('leaves alone what the user opened the room for since', () async {
      await told(_news(isUnreadable: true));
      coordinator.setActiveRoom('!room:localhost');

      await told(_news(action: 'replace', text: 'secret'));

      expect(notifications.replaced, isEmpty);
    });

    test('leaves the notification when it is of a later message', () async {
      await told(_news(eventId: r'$old', isUnreadable: true));
      await told(_news(eventId: r'$new'));

      await told(_news(action: 'replace', eventId: r'$old', text: 'secret'));
      await told(_news(action: 'withdraw', eventId: r'$old'));

      expect(notifications.replaced, isEmpty);
      expect(notifications.withdrawn, isEmpty);
    });

    test('is taken back once it turns out to be nothing to tell of', () async {
      await told(_news(isUnreadable: true));
      final shown = notifications.shownNotifications.single;

      await told(_news(action: 'withdraw', isUnreadable: true));

      final withdrawn = notifications.withdrawn.single;
      expect(withdrawn.eventId, r'$new');
      expect(withdrawn.line.isSameMessageAs(shown.line), isTrue);
    });

    test('takes back only once', () async {
      await told(_news());

      await told(_news(action: 'withdraw'));
      await told(_news(action: 'withdraw'));

      expect(notifications.withdrawn, hasLength(1));
    });

    test('takes back nothing that was not shown', () async {
      coordinator.setLifecycle(AppLifecycleState.resumed);
      await settings.setNotifyWhenAppInForeground(false);
      await told(_news());

      await told(_news(action: 'withdraw'));

      expect(notifications.withdrawn, isEmpty);
    });
  });

  group('of a call', () {
    Map<String, Object?> call({
      String action = 'tell',
      String? ringing,
      bool readable = true,
    }) => _news(
      action: action,
      eventId: r'$ring',
      body: readable ? 'Ann: Voice call' : 'Ann: Unable to decrypt message',
      text: readable ? 'Voice call' : 'Unable to decrypt message',
      isUnreadable: !readable,
      ringing: ringing,
      timestamp: 2,
    );

    setUp(() async {
      await settings.setCallsEnabled(true);
      await receive(_room(unread: 1, mentions: 0, body: 'call'));
    });

    test('ringing leaves it to the alerts of the call', () async {
      await told(call(ringing: 'ring'));

      expect(notifications.shown, isEmpty);
    });

    test('tells nothing while its key may be on the way', () async {
      // Rust waits with it for the key, and tells of it as it reads then.
      await told(call(ringing: 'ring'));

      expect(notifications.shown, isEmpty);
      expect(notifications.withdrawn, isEmpty);
      expect(native.commandNames, isNot(contains('standing_notification')));
    });

    test('with calls off, ringing is told of as a message', () async {
      await settings.setCallsEnabled(false);
      await told(call(ringing: 'ring'));

      expect(notifications.shownNotifications.single.eventId, r'$ring');
    });

    test('turning calls on while it rings hands it over to the alerts of '
        'the call', () async {
      await settings.setCallsEnabled(false);
      await told(call(ringing: 'ring'));
      final shown = notifications.shownNotifications.single;

      await settings.setCallsEnabled(true);
      await pumpEventQueue();

      final withdrawn = notifications.withdrawn.single;
      expect(withdrawn.eventId, r'$ring');
      expect(withdrawn.line.isSameMessageAs(shown.line), isTrue);
    });

    test('turning calls off while it rings tells of it as a message', () async {
      await told(call(ringing: 'ring'));

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shownNotifications.single.eventId, r'$ring');
      expect(notifications.withdrawn, isEmpty);
    });

    test('turning calls off and on again tells of it once', () async {
      await told(call(ringing: 'ring'));

      await settings.setCallsEnabled(false);
      await settings.setCallsEnabled(true);
      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shown, hasLength(2));
      expect(notifications.withdrawn, hasLength(1));
    });

    test('turning calls on takes back nothing that was not told', () async {
      await told(call(ringing: 'ring'));
      await settings.setNotificationsEnabled(false);
      await settings.setCallsEnabled(false);
      await settings.setCallsEnabled(true);
      await pumpEventQueue();

      expect(notifications.shown, isEmpty);
      expect(notifications.withdrawn, isEmpty);
    });

    test('turning calls off leaves alone what was told as a message', () async {
      await told(call(ringing: 'notification'));

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shown, hasLength(1));
    });

    test('turning calls off tells nothing of a call Rust held back', () async {
      await told({
        ...call(ringing: 'ring'),
        'notification': {
          ...call(ringing: 'ring')['notification']! as Map<String, Object?>,
          'status': 'filteredOut',
          'title': null,
          'body': null,
          'text': null,
        },
      });

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shown, isEmpty);
    });

    test('turning calls off tells nothing of a call in a room read '
        'since', () async {
      await told(call(ringing: 'ring'));
      await receive(_room(unread: 0, mentions: 0, body: 'call'));

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shown, isEmpty);
    });

    test('turning calls off asks Rust how the call stands by then', () async {
      await told(call(ringing: 'ring'));
      expect(native.commandNames, isNot(contains('standing_notification')));

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(native.argsOf('standing_notification').single, {
        'roomId': '!room:localhost',
        'eventId': r'$ring',
      });
    });

    test('turning calls off tells nothing of a call in a room muted or '
        'narrowed to mentions since', () async {
      await told(call(ringing: 'ring'));
      standsNoMore(r'$ring');

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shown, isEmpty);
    });

    test('turning calls off tells nothing of a call with mentions only '
        'switched on since', () async {
      await told(call(ringing: 'ring'));
      await settings.setNotifyMentionsOnly(true);

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shown, isEmpty);
    });

    test('turning calls off after it rang tells nothing more', () async {
      await told(call(ringing: 'ring'));
      await told(call(action: 'replace'));

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(notifications.shown, isEmpty);
    });

    test('tells of it where its alerts tell nothing of its kind', () async {
      await told(call(ringing: 'notification'));

      expect(notifications.shown, hasLength(1));
    });

    test('tells of one that did not ring', () async {
      await told(call());

      expect(notifications.shown, hasLength(1));
    });

    test('stays quiet once it no longer rings', () async {
      await told(call(ringing: 'ring'));
      await told(call(action: 'replace'));

      expect(notifications.shown, isEmpty);
      expect(notifications.replaced, isEmpty);
    });

    test('takes back what told of it as unreadable once its key shows it '
        'rings', () async {
      await told(call(readable: false));
      final shown = notifications.shownNotifications.single;

      await told(call(action: 'replace', ringing: 'ring'));

      final withdrawn = notifications.withdrawn.single;
      expect(withdrawn.eventId, r'$ring');
      expect(withdrawn.line.isSameMessageAs(shown.line), isTrue);
      expect(notifications.replaced, isEmpty);
      expect(notifications.shown, hasLength(1));
    });

    test('takes back what told of it before its caller was known to be in '
        'the call', () async {
      await told(call());
      final shown = notifications.shownNotifications.single;

      await told(call(action: 'replace', ringing: 'ring'));

      final withdrawn = notifications.withdrawn.single;
      expect(withdrawn.eventId, r'$ring');
      expect(withdrawn.line.isSameMessageAs(shown.line), isTrue);
      expect(notifications.shown, hasLength(1));
    });

    test(
      'takes back nothing the alerts of the call told of all along',
      () async {
        await told(call(ringing: 'ring'));
        await told(call(action: 'replace', ringing: 'ring'));

        expect(notifications.shown, isEmpty);
        expect(notifications.withdrawn, isEmpty);
      },
    );
  });

  group('on Linux, where Rust shows what it tells of', () {
    late NotificationCoordinator linux;
    late Completer<void> closingAll;

    setUp(() async {
      // The coordinator of every other test would follow the same events.
      await coordinator.stop();
      await settings.setCallsEnabled(true);
      native.responses['desktop_show_message'] = {'shown': true};
      closingAll = Completer<void>();
      final service = NotificationService.forTesting(
        plugin: _TapReportingPlugin(),
        avatars: NotificationAvatarLoader.instance,
        linux: LinuxDesktopNotifications(),
        dataDir: () async => dataDir.path,
        runningAccountId: () => 'account',
        runAction: (_, _) async => NotificationActionOutcome.done,
      );
      addTearDown(
        () => NotificationService.forgetRepliesForTesting(
          NotificationService.notificationIdFor('account', '!room:localhost'),
        ),
      );
      linux = NotificationCoordinator(
        settings: settings,
        taps: NotificationTapRouter(),
        notificationService: service,
        appIconBadge: _FakeAppIconBadge(),
        // As on the desktops, where calls have alerts of every kind.
        callAlertsTellOf: (_) => true,
      );
      await linux.start();
      linux
        ..setAuthenticated(true)
        ..setLifecycle(AppLifecycleState.paused);
      await pumpEventQueue();
      native.commands.clear();
    });

    tearDown(() async {
      if (!closingAll.isCompleted) closingAll.complete();
      await linux.stop();
    });

    Map<String, Object?> presence() =>
        native.argsOf('desktop_set_presence').last;

    test('tells Rust what only the app knows', () async {
      linux
        ..setLifecycle(AppLifecycleState.resumed)
        ..setActiveRoom('!room:localhost');
      await settings.setNotifyWhenAppInForeground(false);
      await pumpEventQueue();

      expect(presence(), {
        'shows': true,
        'inFront': true,
        'openRoomId': '!room:localhost',
        'notifiesInFront': false,
        'alertedCalls': ['ring', 'notification'],
        'labels': {
          'open': 'Open',
          'markRead': 'Mark as read',
          'reply': 'Reply',
          'replyPlaceholder': 'Write a reply',
        },
      });
    });

    test('tells Rust it shows nothing once signed out or stopped', () async {
      linux.setAuthenticated(false);
      expect(presence()['shows'], isFalse);

      linux.setAuthenticated(true);
      expect(presence()['shows'], isTrue);
      await linux.stop();
      expect(presence()['shows'], isFalse);
    });

    test('with calls off, no call rings with alerts of its own', () async {
      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(presence()['alertedCalls'], isEmpty);
    });

    test('shows nothing of what Rust tells of itself', () async {
      await told(_news());
      await told(_news(action: 'replace', body: 'Ann: hi again'));
      await told(_news(action: 'withdraw', status: 'redacted'));

      expect(native.commandNames, isNot(contains('standing_notification')));
      expect(native.commandNames, isNot(contains('desktop_show_message')));
      expect(native.commandNames, isNot(contains('desktop_withdraw_message')));
    });

    test('turning calls off while it rings has Rust tell of it as a message '
        'as it stands', () async {
      await told(_news(ringing: 'ring'));

      await settings.setCallsEnabled(false);
      await pumpEventQueue();

      expect(native.argsOf('desktop_show_message').single, {
        'roomId': '!room:localhost',
        'eventId': r'$new',
        'standingButForCalls': <String>[],
        'inPlaceOfWithdrawn': true,
        'labels': presence()['labels'],
      });
      expect(native.commandNames, isNot(contains('standing_notification')));
    });

    test('turning calls on while it shows as a message takes its line '
        'back', () async {
      await settings.setCallsEnabled(false);
      await told(_news(ringing: 'ring'));

      await settings.setCallsEnabled(true);
      await pumpEventQueue();

      final withdrawn = native.argsOf('desktop_withdraw_message').single;
      expect(withdrawn['roomId'], '!room:localhost');
      expect((withdrawn['line']! as Map)['eventId'], r'$new');
    });

    test('a room read takes its notification away', () async {
      native.emitRooms([_room(unread: 0, mentions: 0)], wholeList: true);
      await receive(_room(unread: 1, mentions: 0, body: 'hello'));
      await told(_news());
      await receive(_room(unread: 0, mentions: 0, body: 'hello'));

      expect(native.argsOf('desktop_close_room'), [
        {'roomId': '!room:localhost'},
      ]);
    });

    test('a sent reply keeps its notification up through the read it '
        'caused only until Rust tells of the next message', () async {
      native.emitRooms([_room(unread: 0, mentions: 0)], wholeList: true);
      await receive(_room(unread: 1, mentions: 0, body: 'hello'));
      await told(_news());
      native.emit('desktop_notification', {
        'deed': 'replied',
        'target': {
          'accountId': 'account',
          'roomId': '!room:localhost',
          'eventId': r'$new',
          'timestampMillis': 5,
        },
        'text': 'On my way',
        'conversation': 1,
      });
      await pumpEventQueue();
      await receive(_room(unread: 0, mentions: 0, body: 'On my way'));
      expect(native.argsOf('desktop_close_room'), isEmpty);

      await receive(_room(unread: 1, mentions: 0, body: 'next'));
      await told(_news(eventId: r'$next', body: 'Ann: next'));
      // Read on another device.
      await receive(_room(unread: 0, mentions: 0, body: 'next'));

      expect(native.argsOf('desktop_close_room'), [
        {'roomId': '!room:localhost'},
      ]);
      expect(native.argsOf('desktop_add_own_line').single, {
        'accountId': 'account',
        'roomId': '!room:localhost',
        'conversation': 1,
        'text': 'On my way',
        'labels': {
          'open': 'Open',
          'markRead': 'Mark as read',
          'reply': 'Reply',
          'replyPlaceholder': 'Write a reply',
        },
      });
    });

    test(
      'stopping does not wait for a call lost with the session bus',
      () async {
        // Rust takes notifications away without waiting for a server that may
        // never answer; the app does not wait for Rust either.
        native.gates['desktop_close_all'] = closingAll;

        await linux.stop();

        expect(native.commandNames, contains('desktop_close_all'));
      },
    );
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
