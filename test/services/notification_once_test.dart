import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/services/app_icon_badge.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/push/push_background.dart';
import 'package:meteor/services/push/push_notification_content.dart';
import 'package:meteor/services/push/push_provider.dart';

import '../support/fake_native.dart';

/// What Android shows, which every isolate of the app posts to and reads.
class _System implements FlutterLocalNotificationsPlugin {
  final Map<int, AndroidNotificationDetails> shown = {};
  final Map<int, String?> payloads = {};

  /// Each post, and whether it alerted the user.
  final List<bool> alerts = [];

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
    final android = notificationDetails!.android!;
    shown[id] = android;
    payloads[id] = payload;
    alerts.add(!android.onlyAlertOnce);
  }

  @override
  Future<void> cancel({required int id, String? tag}) async {
    shown.remove(id);
  }

  @override
  Future<void> cancelAll() async => shown.clear();

  @override
  Future<List<ActiveNotification>> getActiveNotifications() async => [
    for (final id in shown.keys)
      ActiveNotification(id: id, payload: payloads[id]),
  ];

  @override
  Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() async => null;

  @override
  T? resolvePlatformSpecificImplementation<
    T extends FlutterLocalNotificationsPlatform
  >() => null;

  Future<MessagingStyleInformation?> activeStyle(int id) async =>
      shown[id]?.styleInformation as MessagingStyleInformation?;

  List<String> linesOf(int id) => [
    for (final message
        in (shown[id]?.styleInformation as MessagingStyleInformation?)
                ?.messages ??
            const <Message>[])
      message.text,
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoAvatars implements NotificationAvatarLoader {
  @override
  Future<PreparedNotificationAvatar?> prepare({
    required String roomId,
    required String? avatarUrl,
    String? path,
  }) async => null;

  @override
  Future<PreparedNotificationAvatar?> prepareLoaded({
    required String roomId,
    required String? avatarUrl,
    String? path,
  }) async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Badge implements AppIconBadge {
  @override
  bool isSetByPushes = false;

  @override
  Future<void> show(int count, {required String description}) async {}
}

/// The marks of `meteor_mark_told`: one file per event, which only the first
/// to ask makes. Each answer comes from another isolate.
class _Marks {
  final Set<String> _made = {};

  /// Holds every answer back while set.
  Completer<void>? gate;

  Future<bool> mark(RoomNotification notification, String? accountId) async {
    await gate?.future;
    return _made.add(
      '$accountId ${notification.roomId} ${notification.eventId}',
    );
  }
}

const _account = 'a';
const _room = '!room:localhost';
const _event = r'$message';
const _sender = '@tpl2:localhost';
const _sentAt = 5;

Map<String, Object?> _roomOf({
  required int unread,
  Map<String, Object?>? preview,
}) => {
  'id': _room,
  'name': 'Room',
  'avatarUrl': null,
  'isInvited': false,
  'isEncrypted': true,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'lastMessage': preview == null
      ? null
      : {
          'eventId': _event,
          'preview': preview,
          'timestampMillis': _sentAt,
          'senderId': _sender,
          'senderName': 'tpl2',
          'isOwnMessage': false,
          'isSystem': false,
          'isMention': false,
          'isReplacement': false,
        },
  'unreadCount': unread,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'directUserId': null,
  'aliases': <String>[],
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

PushNotificationContent _pushed({bool readable = true}) =>
    PushNotificationContent(
      status: PushNotificationStatus.event,
      roomId: _room,
      eventId: _event,
      roomName: 'Room',
      senderId: _sender,
      senderName: 'tpl2',
      timestamp: DateTime.fromMillisecondsSinceEpoch(_sentAt),
      preview: readable
          ? const MessagePreview(type: MessagePreviewType.text, body: 'hello')
          : const MessagePreview(type: MessagePreviewType.unableToDecrypt),
      awaitingKey: !readable,
      isUnreadable: !readable,
      title: 'Room',
      body: readable ? 'tpl2: hello' : 'tpl2: $_unreadableText',
      text: readable ? 'hello' : _unreadableText,
    );

const _unreadableText = 'Unable to decrypt message';

/// The `notification` event Rust sends for the message when sync brings it.
Map<String, Object?> _synced({required bool readable}) => {
  'action': 'tell',
  'notification': {
    'status': 'event',
    'roomId': _room,
    'eventId': _event,
    'roomName': 'Room',
    'isDirect': false,
    'senderId': _sender,
    'senderName': 'tpl2',
    'timestampMillis': _sentAt,
    'isMention': false,
    'isNoisy': true,
    'awaitingKey': false,
    'isUnreadable': !readable,
    'title': 'Room',
    'body': readable ? 'tpl2: hello' : 'tpl2: $_unreadableText',
    'text': readable ? 'hello' : _unreadableText,
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final l10n = lookupAppLocalizations(const Locale('en'));
  final id = NotificationService.notificationIdFor(_account, _room);

  late Directory dataDir;
  late AppSettingsController settings;
  late FakeNative native;
  late _System system;
  late _Marks marks;
  late NotificationCoordinator coordinator;

  /// The isolate a push comes on, which knows nothing of the app's.
  late NotificationService pushIsolate;

  NotificationService isolate() => NotificationService.forTesting(
    plugin: system,
    avatars: _NoAvatars(),
    isAndroid: true,
    activeStyle: system.activeStyle,
    runningAccountId: () => _account,
    isFirstToTell: marks.mark,
  );

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('meteor_notify_once');
    settings = AppSettingsController(dataDir: dataDir.path);
    native = FakeNative(
      responses: {
        'sync_state': const {'state': 'idle'},
      },
    );
    MeteorNative.instanceForTesting = native;
    system = _System();
    marks = _Marks();
    pushIsolate = isolate();
    coordinator = NotificationCoordinator(
      settings: settings,
      taps: NotificationTapRouter(),
      notificationService: isolate(),
      appIconBadge: _Badge(),
    );
    await coordinator.start();
    coordinator
      ..setAuthenticated(true)
      ..setLifecycle(AppLifecycleState.paused);
    native.emitRooms([_roomOf(unread: 0)], wholeList: true);
    await pumpEventQueue();
  });

  tearDown(() async {
    await coordinator.stop();
    MeteorNative.instanceForTesting = null;
    settings.dispose();
    await dataDir.delete(recursive: true);
  });

  /// The app's sync brings the message, as it goes on in the background,
  /// and Rust says the same of it when asked how it stands.
  Future<void> synced({bool readable = true}) async {
    final news = _synced(readable: readable);
    native.responses['standing_notification'] = news['notification'];
    native.emit('notification', news);
    await pumpEventQueue();
  }

  /// A push of the message, whose key comes only once [keyed] does.
  Future<void> pushed({
    bool readable = true,
    Future<PushNotificationContent>? keyed,
    PushNotificationContent? content,
  }) async {
    final later = <Future<void>>[];
    await presentPush(
      const PushMessage(roomId: _room, eventId: _event, accountId: _account),
      fetch: ({required waitForKey}) async => waitForKey
          ? await (keyed ?? Completer<PushNotificationContent>().future)
          : content ?? _pushed(readable: readable),
      notifications: pushIsolate,
      l10n: l10n,
      callsEnabled: false,
      ringsInSystem: (_) => false,
      ring: (_) async {},
      readingLater: later.add,
    );
    if (keyed != null) {
      await Future.wait(later);
    }
    await pumpEventQueue();
  }

  test('a push of a message the sync told of shows nothing new', () async {
    await synced();
    await pushed();

    expect(system.linesOf(id), ['hello']);
    expect(system.alerts.where((alerted) => alerted), hasLength(1));
  });

  test('the sync of a message a push told of shows nothing new', () async {
    await pushed();
    await synced();

    expect(system.linesOf(id), ['hello']);
    expect(system.alerts.where((alerted) => alerted), hasLength(1));
  });

  test('the same push twice alerts once', () async {
    await pushed();
    await pushed();

    expect(system.linesOf(id), ['hello']);
    expect(system.alerts, [true]);
  });

  test('what the sync read takes the place of what a push that failed '
      'showed, without alerting again', () async {
    await pushed(
      content: PushNotificationContent(
        status: PushNotificationStatus.failed,
        roomId: _room,
        eventId: _event,
        error: 'offline',
        title: 'Meteor',
        body: l10n.notificationGenericBody,
        text: l10n.notificationGenericBody,
      ),
    );
    expect(system.linesOf(id), [l10n.notificationGenericBody]);

    await synced();

    expect(system.linesOf(id), ['hello']);
    expect(system.alerts, [true, false]);
  });

  test('of a push and the sync at once, one tells of the message', () async {
    final gate = marks.gate = Completer<void>();
    final pushing = pushed();
    final syncing = synced();
    await pumpEventQueue();
    expect(system.alerts, isEmpty);

    gate.complete();
    await Future.wait([pushing, syncing]);
    await pumpEventQueue();

    expect(system.linesOf(id), ['hello']);
    expect(system.alerts.where((alerted) => alerted), hasLength(1));
  });

  test('what the sync read takes the place of an encrypted message a push '
      'told of, without alerting again', () async {
    await pushed(readable: false);
    expect(system.linesOf(id), [l10n.messagePreviewUnableToDecrypt]);

    await synced();

    expect(system.linesOf(id), ['hello']);
    expect(system.alerts, [true, false]);
  });

  test('what a push read takes the place of an encrypted message the sync '
      'told of, without alerting again', () async {
    await synced(readable: false);

    await pushed(readable: false, keyed: Future.value(_pushed()));

    expect(system.linesOf(id), ['hello']);
    expect(system.alerts, [true, false]);
  });

  test('an encrypted message does not take the place of its words', () async {
    await pushed();

    await synced(readable: false);

    expect(system.linesOf(id), ['hello']);
    expect(system.alerts, [true]);
  });

  test('a push the user swiped away the sync told of stays away', () async {
    await synced();
    await system.cancel(id: id);

    await pushed();

    expect(system.shown, isEmpty);
  });
}
