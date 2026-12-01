import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/services/app_icon_badge.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/linux_desktop_notifications.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_actions.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/windows_call_notifications.dart';

import '../support/fake_native.dart';
import '../support/room_notifications.dart';

/// Like the Linux plugin, a notification only becomes cancellable once
/// `show` has returned with its system ID.
class _FakePlugin implements FlutterLocalNotificationsPlugin {
  final List<String?> shownBodies = [];
  final List<String?> shownPayloads = [];
  final List<NotificationDetails?> shownDetails = [];
  final Map<int, String?> payloads = {};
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
    shownPayloads.add(payload);
    shownDetails.add(notificationDetails);
    payloads[id] = payload;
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
  Future<List<ActiveNotification>> getActiveNotifications() async => [
    for (final id in visibleIds)
      ActiveNotification(id: id, payload: payloads[id]),
  ];

  @override
  Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() async => null;

  @override
  T? resolvePlatformSpecificImplementation<
    T extends FlutterLocalNotificationsPlatform
  >() => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoBadge implements AppIconBadge {
  @override
  bool isSetByPushes = false;

  @override
  Future<void> show(int count, {required String description}) async {}
}

/// Holds every avatar until the test releases it, like a first-time avatar
/// download that is still in flight.
class _SlowAvatars implements NotificationAvatarLoader {
  final List<Completer<PreparedNotificationAvatar?>> pending = [];

  @override
  Future<PreparedNotificationAvatar?> prepare({
    required String roomId,
    required String? avatarUrl,
    String? path,
  }) {
    final completer = Completer<PreparedNotificationAvatar?>();
    pending.add(completer);
    return completer.future;
  }

  @override
  Future<PreparedNotificationAvatar?> prepareLoaded({
    required String roomId,
    required String? avatarUrl,
    String? path,
  }) async => null;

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
  _KnownAvatars({this.downloadedUrl});

  final String? downloadedUrl;

  /// Holds downloads back while set.
  Completer<void>? downloadGate;
  final List<String?> downloads = [];

  static PreparedNotificationAvatar _avatar(int width) =>
      PreparedNotificationAvatar(
        width: width,
        height: 1,
        rgbaBytes: Uint8List(width * 4),
        pngBytes: Uint8List(0),
      );

  static final downloaded = _avatar(2);

  @override
  Future<PreparedNotificationAvatar?> prepareLoaded({
    required String roomId,
    required String? avatarUrl,
    String? path,
  }) async => null;

  @override
  Future<PreparedNotificationAvatar?> prepare({
    required String roomId,
    required String? avatarUrl,
    String? path,
  }) async {
    downloads.add(avatarUrl);
    await downloadGate?.future;
    return avatarUrl == downloadedUrl ? downloaded : null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

AndroidNotificationDetails _android(_FakePlugin plugin) =>
    plugin.shownDetails.last!.android!;

MessagingStyleInformation _style(_FakePlugin plugin) =>
    _android(plugin).styleInformation! as MessagingStyleInformation;

const _accountA = AccountSummary(
  id: 'a',
  userId: '@a:localhost',
  homeserverUrl: 'http://localhost',
  isActive: true,
);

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
    final subscription = clickable.onNotificationTapped.listen(
      (target) => opened.add(target.roomId),
    );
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

  test("a call toast's click goes to the call, not to a room", () async {
    var raised = 0;
    late WindowsCallNotifications calls;
    final windows = NotificationService.forTesting(
      plugin: plugin,
      avatars: avatars,
      raiseWindow: () async => raised++,
      windowsCalls: (toasts) => calls = WindowsCallNotifications(
        toasts: toasts,
        accountInFront: () => null,
      ),
    );
    await windows.init();
    final answered = <String>[];
    calls.callHandlers = CallNotificationHandlers(
      onOpened: (_, _) {},
      onAnswered: (call, _) => answered.add(call.callId),
      onDeclined: (_) {},
    );
    final opened = <String>[];
    final subscription = windows.onNotificationTapped.listen(
      (target) => opened.add(target.roomId),
    );
    addTearDown(subscription.cancel);

    plugin.onResponse!(
      NotificationResponse(
        notificationResponseType:
            NotificationResponseType.selectedNotificationAction,
        payload: jsonEncode({
          'callAction': 'answer',
          'roomId': '!room:x',
          'callId': r'$ring',
        }),
      ),
    );
    await pumpEventQueue();

    expect(answered, [r'$ring']);
    expect(opened, isEmpty);
    expect(raised, 0, reason: 'the call raises the window when it answers');
    expect(identical(windows.windowsCallNotifications, calls), isTrue);
  });

  Future<void> show(String roomId, String body) {
    return service.showMessage(
      roomNotification(
        roomId: roomId,
        roomName: 'Room',
        body: body,
        isMention: false,
        avatarUrl: 'mxc://localhost/avatar',
      ),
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

  group('marks of what was told of', () {
    late Completer<bool> marked;
    late NotificationService marking;

    setUp(() async {
      marked = Completer();
      marking = NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(downloadedUrl: 'mxc://localhost/none'),
        isFirstToTell: (_, _) => marked.future,
      );
      await marking.init();
    });

    RoomNotification message() =>
        roomNotification(roomId: '!a:localhost', body: 'hi', eventId: r'$a');

    test('a message that cannot be marked shows', () async {
      final failing = NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(downloadedUrl: 'mxc://localhost/none'),
        isFirstToTell: (_, _) => Future.error(StateError('no isolate')),
      );
      await failing.init();

      await failing.showMessage(message());

      expect(plugin.shownBodies, ['hi']);
    });

    test('a message is marked only once its avatar is ready', () async {
      final asked = <String?>[];
      final known = _KnownAvatars(downloadedUrl: 'mxc://localhost/none')
        ..downloadGate = Completer();
      final waiting = NotificationService.forTesting(
        plugin: plugin,
        avatars: known,
        isFirstToTell: (notification, _) {
          asked.add(notification.eventId);
          return true;
        },
      );
      await waiting.init();

      final showing = waiting.showMessage(message());
      await pumpEventQueue();
      expect(asked, isEmpty);

      known.downloadGate!.complete();
      await showing;

      expect(asked, [r'$a']);
      expect(plugin.shownBodies, ['hi']);
    });

    test('a message told of elsewhere shows nothing', () async {
      final showing = marking.showMessage(message());
      marked.complete(false);
      await showing;

      expect(plugin.shownBodies, isEmpty);
    });

    test('a message told of again in place of what was withdrawn shows, '
        'though told of before', () async {
      final showing = marking.showMessage(message(), inPlaceOfWithdrawn: true);
      marked.complete(false);
      await showing;

      expect(plugin.shownBodies, ['hi']);
    });

    test('a room cancelled while its message is being marked stays '
        'hidden', () async {
      final showing = marking.showMessage(message());
      await marking.cancelRoom('!a:localhost');
      marked.complete(true);
      await showing;

      expect(plugin.shownBodies, isEmpty);
    });

    test('the latest message shows, whichever mark comes first', () async {
      final answers = [Completer<bool>(), Completer<bool>()];
      final inOrder = NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(downloadedUrl: 'mxc://localhost/none'),
        isFirstToTell: (notification, _) =>
            answers[notification.eventId == r'$one' ? 0 : 1].future,
      );
      await inOrder.init();
      final shows = [
        for (final (body, eventId) in [('one', r'$one'), ('two', r'$two')])
          inOrder.showMessage(
            roomNotification(
              roomId: '!a:localhost',
              body: body,
              eventId: eventId,
            ),
          ),
      ];

      answers[1].complete(true);
      await pumpEventQueue();
      answers[0].complete(true);
      await Future.wait(shows);

      expect(plugin.shownBodies, ['two']);
    });
  });

  test('cancelling one room leaves other rooms alone', () async {
    final shown = show('!b:localhost', 'other room');
    await pumpEventQueue();

    await service.cancelRoom('!a:localhost');
    avatars.releaseAll();
    await shown;

    expect(plugin.shownBodies, ['other room']);
  });

  group('the pushes the system shows', () {
    late List<(String, String?)> removed;
    late NotificationService apple;

    setUp(() async {
      removed = [];
      apple = NotificationService.forTesting(
        plugin: plugin,
        avatars: avatars,
        runningAccountId: () => 'mine',
        runAction: (_, _) async => NotificationActionOutcome.done,
        removeDeliveredPushes: (roomId, {required accountId}) async =>
            removed.add((roomId, accountId)),
      );
      await apple.init();
    });

    test('of a room read go only for the running account', () async {
      await apple.cancelRoom('!a:localhost');
      await apple.cancelReadRoom('!b:localhost');

      expect(removed, [('!a:localhost', 'mine'), ('!b:localhost', 'mine')]);
    });

    for (final (name, listed) in [
      ('still lists the account switched from', const [_accountA]),
      ('lists no account yet', const <AccountSummary>[]),
    ]) {
      test('of a room read go for the account in front while the account '
          'list $name', () async {
        final native = FakeNative();
        MeteorNative.instanceForTesting = native;
        AccountsStore.instance.accountsForTesting = listed;
        addTearDown(() {
          AccountsStore.instance.accountsForTesting = const [];
          MeteorNative.instanceForTesting = null;
        });
        final apple = NotificationService.forTesting(
          plugin: plugin,
          avatars: avatars,
          removeDeliveredPushes: (roomId, {required accountId}) async =>
              removed.add((roomId, accountId)),
        );
        await apple.init();
        native.emit('foreground_account', 'b');

        await apple.cancelReadRoom('!a:localhost');
        await apple.cancelRoom('!c:localhost');

        expect(removed, [('!a:localhost', 'b'), ('!c:localhost', 'b')]);
      });
    }

    test('of a room marked read go for the account of the target', () async {
      await apple.performAction(
        const NotificationTarget(accountId: 'other', roomId: '!a:localhost'),
      );

      expect(removed, [('!a:localhost', 'other')]);
    });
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

  /// Rust keeps each room's conversation and shows it on Linux, see
  /// `native/hub/src/ffi/desktop/rooms_tests.rs`; here is what is left to
  /// the app: the words, the launch, and what the user does.
  group('on Linux, where Rust shows them', () {
    const room = '!a:localhost';
    late FakeNative native;
    late List<(NotificationTarget, String?)> actions;
    late NotificationActionOutcome outcome;
    Completer<void>? replyGate;

    setUp(() {
      native = FakeNative(
        responses: {
          'desktop_show_message': {'shown': true},
        },
      );
      MeteorNative.instanceForTesting = native;
      actions = [];
      outcome = NotificationActionOutcome.done;
      replyGate = null;
      addTearDown(() {
        MeteorNative.instanceForTesting = null;
        NotificationService.forgetRepliesForTesting(
          NotificationService.notificationIdFor('account', room),
        );
      });
    });

    Future<NotificationService> startService() async {
      final service = NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(),
        linux: LinuxDesktopNotifications(),
        runningAccountId: () => 'account',
        dataDir: () async => '/data',
        runAction: (target, reply) async {
          actions.add((target, reply));
          await replyGate?.future;
          return outcome;
        },
      );
      await service.init();
      await pumpEventQueue();
      return service;
    }

    void userDid(String deed, {String eventId = r'$one', String? text}) =>
        native.emit('desktop_notification', {
          'deed': deed,
          'target': {
            'accountId': 'account',
            'roomId': room,
            'eventId': eventId,
            'timestampMillis': 1,
          },
          'text': ?text,
        });

    test('starts Rust on the app\'s data directory', () async {
      await startService();

      expect(native.argsOf('desktop_notifications_start'), [
        {'dataDir': '/data'},
      ]);
    });

    test('a bus that never answers does not hold up the launch', () async {
      native.gates['desktop_notifications_start'] = Completer<void>();

      await NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(),
        linux: LinuxDesktopNotifications(),
        dataDir: () async => '/data',
      ).init();
    });

    test('labels the action in the current language', () async {
      final service = await startService();
      await service.setLocalizations(
        appLocalizationsFor(AppLanguage.simplifiedChinese),
      );

      await service.showMessage(roomNotification(roomId: room, body: 'hi'));

      final shown = native.argsOf('desktop_show_message').single;
      expect(shown['labels'], {
        'open': '打开',
        'markRead': '标为已读',
        'reply': '回复',
        'replyPlaceholder': '输入回复',
      });
      expect(plugin.shownBodies, isEmpty);
    });

    test('hands Rust the message, which marks and shows it', () async {
      final service = await startService();
      final moment = DateTime.fromMillisecondsSinceEpoch(7);

      await service.showMessage(
        roomNotification(
          roomId: room,
          body: 'hi',
          eventId: r'$one',
          avatarUrl: 'mxc://localhost/room',
          at: moment,
        ),
      );
      await service.replaceMessage(
        roomNotification(
          roomId: room,
          body: 'read',
          eventId: r'$one',
          at: moment,
        ),
      );
      await service.withdrawMessage(
        roomNotification(
          roomId: room,
          body: 'read',
          eventId: r'$one',
          at: moment,
        ),
      );

      final shown = native.argsOf('desktop_show_message').single;
      expect(shown['roomId'], room);
      expect(shown['eventId'], r'$one');
      expect((shown['message']! as Map)['avatarUrl'], 'mxc://localhost/room');
      expect((shown['message']! as Map)['line'], {
        'senderId': '@friend:localhost',
        'body': 'hi',
        'timestampMillis': 7,
        'eventId': r'$one',
      });
      expect(
        ((native.argsOf('desktop_replace_message').single['message']!
                as Map)['line']
            as Map)['body'],
        'read',
      );
      expect(
        (native.argsOf('desktop_withdraw_message').single['line']!
            as Map)['eventId'],
        r'$one',
      );
    });

    test('a click reaches the tap stream', () async {
      final service = await startService();
      final tapped = service.onNotificationTapped.first;

      userDid('opened', eventId: r'$two');

      final target = await tapped;
      expect(target.accountId, 'account');
      expect(target.roomId, room);
      expect(target.eventId, r'$two');
    });

    test('marking as read runs and closes the notification', () async {
      await startService();

      userDid('markedRead');
      await pumpEventQueue();

      expect(actions.single.$1.eventId, r'$one');
      expect(actions.single.$2, isNull);
      expect(native.argsOf('desktop_close_room'), [
        {'roomId': room},
      ]);
    });

    test(
      'a sent reply stays on show, also through the read it caused',
      () async {
        final service = await startService();

        userDid('replied', text: 'On my way');
        await pumpEventQueue();
        await service.cancelReadRoom(room);
        await pumpEventQueue();

        expect(actions.single.$2, 'On my way');
        expect(actions.single.$1.eventId, r'$one');
        expect(
          native.argsOf('desktop_add_own_line').single['text'],
          'On my way',
        );
        expect(native.argsOf('desktop_close_room'), isEmpty);
      },
    );

    test('a reply on its way keeps the notification up', () async {
      final service = await startService();
      replyGate = Completer();

      userDid('replied', text: 'On my way');
      await pumpEventQueue();
      await service.cancelRoom(room);
      replyGate!.complete();
      await pumpEventQueue();

      expect(native.argsOf('desktop_close_room'), isEmpty);
      expect(native.argsOf('desktop_add_own_line').single['text'], 'On my way');
    });

    test('a reply not sent shows in the notification', () async {
      outcome = NotificationActionOutcome.replyNotSent;
      await startService();

      userDid('replied', text: 'On my way');
      await pumpEventQueue();

      final added = native.argsOf('desktop_add_own_line').single;
      expect(added['roomId'], room);
      expect(added['text'], contains('On my way'));
      expect(added['text'], isNot('On my way'));
    });
  });

  group('as a conversation on Android', () {
    const room = '!a:localhost';
    final id = NotificationService.notificationIdFor('account', room);
    late List<(NotificationTarget, String?)> actions;
    late NotificationActionOutcome outcome;
    late NotificationService android;
    late _KnownAvatars gatedAvatars;

    /// Holds the answer of [activeStyle] back while set.
    Completer<void>? styleGate;

    /// What the system would answer: the style of the latest post, while
    /// the notification is up.
    Future<MessagingStyleInformation?> activeStyle(int id) async {
      final shown = plugin.visibleIds.contains(id) ? _style(plugin) : null;
      await styleGate?.future;
      return shown;
    }

    setUp(() async {
      actions = [];
      outcome = NotificationActionOutcome.done;
      styleGate = null;
      gatedAvatars = _KnownAvatars();
      android = NotificationService.forTesting(
        plugin: plugin,
        avatars: gatedAvatars,
        isAndroid: true,
        activeStyle: activeStyle,
        runningAccountId: () => 'account',
        runAction: (target, reply) async {
          actions.add((target, reply));
          return outcome;
        },
      );
      await android.init();
      addTearDown(() => NotificationService.forgetRepliesForTesting(id));
    });

    test('messages of a room stack up under their senders', () async {
      await android.showMessage(
        roomNotification(roomId: room, body: 'one', senderName: 'Ann'),
      );
      await android.showMessage(
        roomNotification(
          roomId: room,
          body: 'two',
          senderId: '@bob:localhost',
          senderName: 'Bob',
        ),
      );

      final style = _style(plugin);
      expect(style.messages!.map((message) => message.text), ['one', 'two']);
      expect(style.messages!.map((message) => message.person!.name), [
        'Ann',
        'Bob',
      ]);
      expect(style.conversationTitle, 'Room');
      expect(style.groupConversation, isTrue);
      expect(plugin.visibleIds, {id});
    });

    test('a direct chat is no group conversation', () async {
      await android.showMessage(
        roomNotification(roomId: room, body: 'one', isDirect: true),
      );

      expect(_style(plugin).groupConversation, isFalse);
    });

    test('offers a reply field and marking as read', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));

      final [reply, markRead] = _android(plugin).actions!;
      expect(reply.inputs, hasLength(1));
      expect(reply.cancelNotification, isFalse);
      expect(reply.showsUserInterface, isFalse);
      expect(markRead.inputs, isEmpty);
      expect(markRead.cancelNotification, isTrue);
    });

    test('a message overtaken while loading its avatar still shows', () async {
      final slow = NotificationService.forTesting(
        plugin: plugin,
        avatars: avatars,
        isAndroid: true,
        activeStyle: activeStyle,
      );
      await slow.init();
      final first = slow.showMessage(
        roomNotification(roomId: room, body: 'one', avatarUrl: 'mxc://a/b'),
      );
      final second = slow.showMessage(
        roomNotification(roomId: room, body: 'two', avatarUrl: 'mxc://a/b'),
      );
      await pumpEventQueue();
      avatars.releaseAll();
      await Future.wait([first, second]);

      expect(_style(plugin).messages!.map((message) => message.text), [
        'one',
        'two',
      ]);
    });

    test('starts over once the user swiped the notification away', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      plugin.visibleIds.clear();

      await android.showMessage(roomNotification(roomId: room, body: 'two'));

      expect(_style(plugin).messages!.map((message) => message.text), ['two']);
    });

    test('joins what an earlier process left up', () async {
      final earlier = NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(),
        isAndroid: true,
        activeStyle: activeStyle,
        runningAccountId: () => 'account',
      );
      await earlier.init();
      await earlier.showMessage(roomNotification(roomId: room, body: 'one'));

      await android.showMessage(roomNotification(roomId: room, body: 'two'));

      expect(_style(plugin).messages!.map((message) => message.text), [
        'one',
        'two',
      ]);
    });

    test('the payload names the account and the newest message', () async {
      await android.showMessage(
        roomNotification(roomId: room, body: 'one', eventId: r'$one'),
      );
      final at = DateTime.fromMillisecondsSinceEpoch(1000);
      await android.showMessage(
        roomNotification(roomId: room, body: 'two', eventId: r'$two', at: at),
      );

      expect(
        NotificationTarget.decode(plugin.shownPayloads.last),
        NotificationTarget(
          accountId: 'account',
          roomId: room,
          eventId: r'$two',
          timestamp: at,
        ),
      );
    });

    test('two accounts in a room do not share a notification', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      await android.showMessage(
        roomNotification(roomId: room, body: 'two', accountId: 'other'),
      );

      expect(plugin.visibleIds, hasLength(2));
      expect(_style(plugin).messages!.map((message) => message.text), ['two']);
    });

    const target = NotificationTarget(
      accountId: 'account',
      roomId: room,
      eventId: r'$one',
    );

    /// Carries out buttons the way Android does, on an isolate of their own
    /// that answers once [sending] completes.
    Future<NotificationService> backgroundIsolate(
      Completer<NotificationActionOutcome> sending, {
      Future<MessagingStyleInformation?> Function(int id)? style,
    }) async {
      final background = NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(),
        isAndroid: true,
        activeStyle: style ?? activeStyle,
        runAction: (_, _) => sending.future,
      );
      await background.init();
      return background;
    }

    Iterable<String> shownTexts() =>
        _style(plugin).messages!.map((message) => message.text);

    NotificationTarget? shownTarget() =>
        NotificationTarget.decode(plugin.payloads[id]);

    test('a sent reply stays on show, silently and without expiring', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));

      await android.performAction(target, reply: 'On my way');

      expect(actions, [(target, 'On my way')]);
      expect(shownTexts(), ['one', 'On my way']);
      expect(_android(plugin).timeoutAfter, isNull);
      expect(_android(plugin).onlyAlertOnce, isTrue);
      expect(plugin.visibleIds, {id});
    });

    test('the read that comes of a sent reply leaves it up, until the room '
        'is opened', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      await android.performAction(target, reply: 'On my way');

      await android.cancelReadRoom(room);
      await android.cancelReadRooms({room: const ReadRoom()});

      expect(plugin.visibleIds, {id});

      await android.cancelRoom(room);

      expect(plugin.visibleIds, isEmpty);
    });

    test('a new message after a sent reply goes when read as usual', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      await android.performAction(target, reply: 'On my way');

      await android.showMessage(roomNotification(roomId: room, body: 'two'));
      await android.cancelReadRoom(room);

      expect(plugin.visibleIds, isEmpty);
    });

    test('a message arriving during a reply stays what the notification '
        'leads to', () async {
      await android.showMessage(
        roomNotification(roomId: room, body: 'one', eventId: r'$one'),
      );
      final replied = shownTarget()!;
      final sending = Completer<NotificationActionOutcome>();
      final background = await backgroundIsolate(sending);

      final replying = background.performAction(replied, reply: 'On my way');
      await pumpEventQueue();
      await android.showMessage(
        roomNotification(roomId: room, body: 'two', eventId: r'$two'),
      );
      sending.complete(NotificationActionOutcome.done);
      await replying;

      expect(shownTarget()?.eventId, r'$two');
      expect(shownTexts(), ['one', 'two', 'On my way']);
      expect(_android(plugin).timeoutAfter, isNull);
      expect(plugin.visibleIds, {id});
    });

    test('a message shown by the app while a reply is being posted comes '
        'back', () async {
      android.watchBackgroundReplies();
      await android.showMessage(
        roomNotification(roomId: room, body: 'one', eventId: r'$one'),
      );
      final replied = shownTarget()!;
      final styleBeforeTwo = _style(plugin);
      final styleRead = Completer<void>();
      final posting = Completer<void>();
      final background = await backgroundIsolate(
        Completer()..complete(NotificationActionOutcome.done),
        style: (_) async {
          if (!styleRead.isCompleted) {
            styleRead.complete();
          }
          await posting.future;
          return styleBeforeTwo;
        },
      );

      final replying = background.performAction(replied, reply: 'On my way');
      await styleRead.future;
      await android.showMessage(
        roomNotification(roomId: room, body: 'two', eventId: r'$two'),
      );
      posting.complete();
      await replying;
      await pumpEventQueue();

      expect(shownTarget()?.eventId, r'$two');
      expect(shownTexts(), containsAll(['one', 'two', 'On my way']));
    });

    test('a line decrypted during a reply leaves the newer message to come '
        'back', () async {
      android.watchBackgroundReplies();
      final firstAt = DateTime.fromMillisecondsSinceEpoch(1);
      await android.showMessage(
        roomNotification(
          roomId: room,
          body: 'Encrypted message',
          eventId: r'$one',
          at: firstAt,
        ),
      );
      final replied = shownTarget()!;
      final styleBeforeTwo = _style(plugin);
      final styleRead = Completer<void>();
      final posting = Completer<void>();
      final background = await backgroundIsolate(
        Completer()..complete(NotificationActionOutcome.done),
        style: (_) async {
          if (!styleRead.isCompleted) {
            styleRead.complete();
          }
          await posting.future;
          return styleBeforeTwo;
        },
      );

      final replying = background.performAction(replied, reply: 'On my way');
      await styleRead.future;
      await android.showMessage(
        roomNotification(
          roomId: room,
          body: 'two',
          eventId: r'$two',
          at: DateTime.fromMillisecondsSinceEpoch(2),
        ),
      );
      await android.replaceMessage(
        roomNotification(
          roomId: room,
          body: 'Readable by now',
          eventId: r'$one',
          at: firstAt,
        ),
      );
      posting.complete();
      await replying;
      await pumpEventQueue();

      expect(shownTarget()?.eventId, r'$two');
      expect(shownTexts(), contains('two'));
    });

    test('a notification swiped away during a sent reply stays away', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      final sending = Completer<NotificationActionOutcome>();
      final background = await backgroundIsolate(sending);

      final replying = background.performAction(target, reply: 'On my way');
      await pumpEventQueue();
      plugin.visibleIds.remove(id);
      sending.complete(NotificationActionOutcome.done);
      await replying;

      expect(plugin.visibleIds, isEmpty);
    });

    test(
      'nothing automatic takes away a reply underway, until it failed',
      () async {
        await android.showMessage(roomNotification(roomId: room, body: 'one'));
        final sending = Completer<NotificationActionOutcome>();
        final background = await backgroundIsolate(sending);

        final replying = background.performAction(target, reply: 'On my way');
        await pumpEventQueue();
        await android.cancelRoom(room);
        await android.cancelReadRoom(room);
        await android.cancelReadRooms({room: const ReadRoom()});

        expect(plugin.visibleIds, {id});

        sending.complete(NotificationActionOutcome.replyNotSent);
        await replying;
        await android.cancelReadRoom(room);

        expect(plugin.visibleIds, isEmpty);
      },
    );

    test('a reply that starts while a cancel waits its turn is safe', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      plugin.showGate = Completer();
      final show = android.showMessage(
        roomNotification(roomId: room, body: 'two'),
      );
      await pumpEventQueue();
      final cancel = android.cancelRoom(room);
      final sending = Completer<NotificationActionOutcome>();
      final background = await backgroundIsolate(sending);

      final replying = background.performAction(target, reply: 'On my way');
      await pumpEventQueue();
      plugin.showGate!.complete();
      plugin.showGate = null;
      await show;
      await cancel;

      expect(plugin.visibleIds, {id});

      sending.complete(NotificationActionOutcome.done);
      await replying;
    });

    test('a reply started before the app listens is protected all the '
        'same', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      final sending = Completer<NotificationActionOutcome>();
      final background = await backgroundIsolate(sending);
      final replying = background.performAction(target, reply: 'On my way');
      await pumpEventQueue();

      final launched = NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(),
        isAndroid: true,
        activeStyle: activeStyle,
        runningAccountId: () => 'account',
      );
      await launched.init();
      launched.watchBackgroundReplies();
      await launched.cancelReadRooms({room: const ReadRoom()});

      expect(plugin.visibleIds, {id});

      sending.complete(NotificationActionOutcome.done);
      await replying;
    });

    test('a reply not sent shows in the notification, silently', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      outcome = NotificationActionOutcome.replyNotSent;

      await android.performAction(target, reply: 'On my way');

      final messages = _style(plugin).messages!;
      expect(messages.map((message) => message.text), [
        'one',
        contains('On my way'),
      ]);
      expect(messages.last.person, isNull);
      expect(_android(plugin).onlyAlertOnce, isTrue);
      expect(_style(plugin).conversationTitle, 'Room');
      expect(plugin.visibleIds, {id});
    });

    test('a reply left for the account\'s owner reads as a reply', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      outcome = NotificationActionOutcome.deferred;

      await android.performAction(target, reply: 'On my way');

      final messages = _style(plugin).messages!;
      expect(messages.map((message) => message.text), ['one', 'On my way']);
    });

    test('a line that could be decrypted after all takes the place of the '
        'first one, silently', () async {
      final moment = DateTime(2026);
      RoomNotification line(String body) {
        final notification = roomNotification(roomId: room, body: body);
        return RoomNotification(
          accountId: notification.accountId,
          roomId: notification.roomId,
          roomName: notification.roomName,
          isDirect: notification.isDirect,
          isMention: notification.isMention,
          eventId: notification.eventId,
          line: NotificationLine(
            senderId: notification.line.senderId,
            senderName: notification.line.senderName,
            text: notification.line.text,
            body: notification.line.body,
            timestamp: moment,
          ),
        );
      }

      await android.showMessage(line('Encrypted message'));
      await android.replaceMessage(line('Readable by now'));

      final messages = _style(plugin).messages!;
      expect(messages.map((message) => message.text), ['Readable by now']);
      expect(_android(plugin).onlyAlertOnce, isTrue);
    });

    test('a line taken back leaves the others, silently', () async {
      final first = roomNotification(roomId: room, body: 'one');
      final call = roomNotification(
        roomId: room,
        body: 'Encrypted message',
        senderId: '@bob:localhost',
        senderName: 'Bob',
      );
      await android.showMessage(first);
      await android.showMessage(call);

      await android.withdrawMessage(call);

      final messages = _style(plugin).messages!;
      expect(messages.map((message) => message.text), ['one']);
      expect(_android(plugin).onlyAlertOnce, isTrue);
      expect(plugin.visibleIds, {id});
    });

    test('a notification left with no line goes', () async {
      final call = roomNotification(roomId: room, body: 'Encrypted message');
      await android.showMessage(call);

      await android.withdrawMessage(call);

      expect(plugin.visibleIds, isEmpty);
    });

    group('a redacted message', () {
      final one = DateTime.fromMillisecondsSinceEpoch(1000);
      final two = DateTime.fromMillisecondsSinceEpoch(2000);

      /// All that says which message went: its event, who sent it and when.
      RoomNotification redacted(DateTime at, {String? eventId}) =>
          roomNotification(roomId: room, body: '', eventId: eventId, at: at);

      /// Shows two messages, then forgets them as a restart does: what the
      /// system shows of them has no events to go by.
      Future<NotificationService> restartedWithTwoShown() async {
        await android.showMessage(
          roomNotification(roomId: room, body: 'oops', eventId: r'$1', at: one),
        );
        await android.showMessage(
          roomNotification(roomId: room, body: 'fine', eventId: r'$2', at: two),
        );
        final restarted = NotificationService.forTesting(
          plugin: plugin,
          avatars: gatedAvatars,
          isAndroid: true,
          activeStyle: activeStyle,
          runningAccountId: () => 'account',
        );
        await restarted.init();
        return restarted;
      }

      test('goes out of its room\'s notification though a newer one was '
          'shown after it', () async {
        await android.showMessage(
          roomNotification(roomId: room, body: 'oops', eventId: r'$1', at: one),
        );
        await android.showMessage(
          roomNotification(roomId: room, body: 'fine', eventId: r'$2', at: two),
        );

        await android.withdrawRedacted(redacted(one, eventId: r'$1'));

        final messages = _style(plugin).messages!;
        expect(messages.map((message) => message.text), ['fine']);
        expect(_android(plugin).onlyAlertOnce, isTrue);
        expect(plugin.visibleIds, {id});
      });

      test('goes out of a notification the app showed before it was '
          'restarted', () async {
        final restarted = await restartedWithTwoShown();

        await restarted.withdrawRedacted(redacted(one, eventId: r'$1'));

        final messages = _style(plugin).messages!;
        expect(messages.map((message) => message.text), ['fine']);
        expect(plugin.visibleIds, {id});
      });

      test('takes the notification along where it was the last one '
          'left', () async {
        final restarted = await restartedWithTwoShown();

        await restarted.withdrawRedacted(redacted(one, eventId: r'$1'));
        await restarted.withdrawRedacted(redacted(two, eventId: r'$2'));

        expect(plugin.visibleIds, isEmpty);
      });

      test('changes nothing where no notification shows it', () async {
        final restarted = await restartedWithTwoShown();
        final posts = plugin.shownBodies.length;
        final never = DateTime.fromMillisecondsSinceEpoch(1500);

        await restarted.withdrawRedacted(redacted(never, eventId: r'$other'));

        expect(plugin.shownBodies, hasLength(posts));
        expect(plugin.visibleIds, {id});
      });
    });

    /// Shows `two` while [call] is being taken back, after its notification
    /// was read and before the system was told anything.
    Future<void> showWhileWithdrawing(RoomNotification call) async {
      final gate = styleGate = Completer<void>();
      final withdrawing = android.withdrawMessage(call);
      await pumpEventQueue();
      styleGate = null;
      final showing = android.showMessage(
        roomNotification(roomId: room, body: 'two', eventId: r'$two'),
      );
      await pumpEventQueue();
      gate.complete();
      await Future.wait([withdrawing, showing]);
    }

    test('a message coming while the last line is taken back still comes, '
        'alerting', () async {
      final call = roomNotification(
        roomId: room,
        body: 'Encrypted message',
        eventId: r'$call',
      );
      await android.showMessage(call);

      await showWhileWithdrawing(call);

      expect(plugin.visibleIds, {id});
      expect(shownTexts(), ['two']);
      expect(shownTarget()?.eventId, r'$two');
      expect(_android(plugin).onlyAlertOnce, isFalse);
    });

    test('a message coming while a line is taken back still comes, '
        'alerting', () async {
      final call = roomNotification(
        roomId: room,
        body: 'Encrypted message',
        eventId: r'$call',
      );
      await android.showMessage(
        roomNotification(roomId: room, body: 'one', eventId: r'$one'),
      );
      await android.showMessage(call);
      final posts = plugin.shownBodies.length;

      await showWhileWithdrawing(call);

      expect(plugin.shownBodies.skip(posts), ['one', 'two']);
      expect(shownTexts(), ['one', 'two']);
      expect(shownTarget()?.eventId, r'$two');
      expect(_android(plugin).onlyAlertOnce, isFalse);
    });

    test('taking back a line not shown changes nothing', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      final posts = plugin.shownBodies.length;

      await android.withdrawMessage(
        roomNotification(roomId: room, body: 'Encrypted message'),
      );

      expect(plugin.shownBodies, hasLength(posts));
      expect(plugin.visibleIds, {id});
    });

    test(
      'a key overtaking the notification it opens replaces the line',
      () async {
        final moment = DateTime.fromMillisecondsSinceEpoch(1);
        final gate = plugin.showGate = Completer<void>();
        final showing = android.showMessage(
          roomNotification(roomId: room, body: 'Encrypted message', at: moment),
        );
        final replacing = android.replaceMessage(
          roomNotification(roomId: room, body: 'Readable by now', at: moment),
        );
        gate.complete();
        plugin.showGate = null;
        await Future.wait([showing, replacing]);

        expect(_style(plugin).messages!.map((message) => message.text), [
          'Readable by now',
        ]);
      },
    );

    group('of a line decrypted while its avatar loads', () {
      final encryptedAt = DateTime.fromMillisecondsSinceEpoch(1);
      final newerAt = DateTime.fromMillisecondsSinceEpoch(2);
      final encrypted = roomNotification(
        roomId: room,
        body: 'Encrypted message',
        eventId: r'$first',
        at: encryptedAt,
      );
      final readable = roomNotification(
        roomId: room,
        body: 'Readable by now',
        eventId: r'$first',
        at: encryptedAt,
      );
      final newer = roomNotification(
        roomId: room,
        body: 'Newer',
        eventId: r'$newer',
        at: newerAt,
      );

      Iterable<String> shownTexts() =>
          _style(plugin).messages!.map((message) => message.text);
      String? leadsTo() =>
          NotificationTarget.decode(plugin.shownPayloads.last)?.eventId;

      Future<void> whileReplacing(Future<void> Function() meanwhile) async {
        final download = gatedAvatars.downloadGate = Completer<void>();
        final replacing = android.replaceMessage(readable);
        await pumpEventQueue();
        gatedAvatars.downloadGate = null;
        await meanwhile();
        download.complete();
        await replacing;
      }

      test('a newer message stays the one to lead to', () async {
        await android.showMessage(encrypted);

        await whileReplacing(() => android.showMessage(newer));

        expect(shownTexts(), ['Readable by now', 'Newer']);
        expect(leadsTo(), r'$newer');
      });

      test('a newer message after a cancel gets no older line back', () async {
        await android.showMessage(encrypted);

        await whileReplacing(() async {
          await android.cancelRoom(room);
          await android.showMessage(newer);
        });

        expect(shownTexts(), ['Newer']);
        expect(leadsTo(), r'$newer');
      });

      test('what a push showed keeps leading to the latest', () async {
        await android.showMessage(encrypted);
        await android.showMessage(newer);
        final restarted = NotificationService.forTesting(
          plugin: plugin,
          avatars: _KnownAvatars(),
          isAndroid: true,
          activeStyle: activeStyle,
          runningAccountId: () => 'account',
        );
        await restarted.init();

        await restarted.replaceMessage(readable);

        expect(shownTexts(), ['Readable by now', 'Newer']);
        expect(leadsTo(), r'$newer');
      });
    });

    test('a notification taken away stays away when its line is '
        'decrypted', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      await android.cancelReadRooms({room: const ReadRoom()});

      await android.replaceMessage(roomNotification(roomId: room, body: 'two'));

      expect(plugin.visibleIds, isEmpty);
    });

    test('marking as read takes the notification away first', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      var visibleWhileRunning = true;
      final marking = NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(),
        isAndroid: true,
        activeStyle: activeStyle,
        runAction: (_, _) async {
          visibleWhileRunning = plugin.visibleIds.isNotEmpty;
          return NotificationActionOutcome.done;
        },
      );
      await marking.init();

      await marking.performAction(target);

      expect(visibleWhileRunning, isFalse);
    });

    test('an empty reply sends nothing', () async {
      await android.performAction(target, reply: '  ');

      expect(actions, isEmpty);
    });

    test('what was read while the app was gone is taken away', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      await android.showMessage(
        roomNotification(roomId: '!b:localhost', body: 'two'),
      );
      await android.showMessage(
        roomNotification(roomId: room, body: 'three', accountId: 'other'),
      );

      await android.cancelReadRooms({room: const ReadRoom()});

      expect(plugin.visibleIds, {
        NotificationService.notificationIdFor('account', '!b:localhost'),
        NotificationService.notificationIdFor('other', room),
      });
    });

    group('of a room found read', () {
      final morning = DateTime.utc(2026, 11, 6, 8);
      final noon = DateTime.utc(2026, 11, 6, 12);

      Future<void> notifyOf(String eventId, DateTime at) => android.showMessage(
        roomNotification(roomId: room, body: 'one', eventId: eventId, at: at),
      );

      test('the notification of its latest message goes', () async {
        await notifyOf(r'$latest', noon);

        await android.cancelReadRooms({
          room: ReadRoom(latestEventId: r'$latest', latestTimestamp: noon),
        });

        expect(plugin.visibleIds, isEmpty);
      });

      test('that of an older message goes', () async {
        await notifyOf(r'$older', morning);

        await android.cancelReadRooms({
          room: ReadRoom(latestEventId: r'$latest', latestTimestamp: noon),
        });

        expect(plugin.visibleIds, isEmpty);
      });

      test(
        'that of a message pushed since the room was cached stays',
        () async {
          await notifyOf(r'$pushed', noon);

          await android.cancelReadRooms({
            room: ReadRoom(latestEventId: r'$cached', latestTimestamp: morning),
          });

          expect(plugin.visibleIds, {id});
        },
      );

      test('one a show is about to update stays', () async {
        final avatars = _SlowAvatars();
        final showing = NotificationService.forTesting(
          plugin: plugin,
          avatars: avatars,
          isAndroid: true,
          activeStyle: activeStyle,
          runningAccountId: () => 'account',
        );
        await showing.init();
        await notifyOf(r'$first', morning);

        final show = showing.showMessage(
          roomNotification(roomId: room, body: 'two', at: noon),
        );
        await pumpEventQueue();
        await showing.cancelReadRooms({
          room: const ReadRoom(latestEventId: r'$first'),
        });

        expect(plugin.visibleIds, {id});

        avatars.releaseAll();
        await show;
      });
    });

    test('a show after a cancel does not bring back old messages', () async {
      await android.showMessage(roomNotification(roomId: room, body: 'one'));
      await android.cancelRoom(room);

      await android.showMessage(roomNotification(roomId: room, body: 'two'));

      expect(_style(plugin).messages!.map((message) => message.text), ['two']);
    });

    test('a notification from before the account was known goes too', () async {
      var accountId = null as String?;
      final late = NotificationService.forTesting(
        plugin: plugin,
        avatars: _KnownAvatars(),
        isAndroid: true,
        activeStyle: activeStyle,
        runningAccountId: () => accountId,
      );
      await late.init();
      await late.showMessage(roomNotification(roomId: room, body: 'one'));
      accountId = 'account';

      await late.cancelRoom(room);

      expect(plugin.visibleIds, isEmpty);
    });
  });

  test('other platforms keep showing the latest message alone', () async {
    final windows = NotificationService.forTesting(
      plugin: plugin,
      avatars: _KnownAvatars(downloadedUrl: 'mxc://localhost/other'),
      isAndroid: false,
      runningAccountId: () => null,
    );
    await windows.init();

    await windows.showMessage(
      roomNotification(roomId: '!a:localhost', body: 'one', eventId: r'$one'),
    );
    await windows.showMessage(
      roomNotification(roomId: '!a:localhost', body: 'two', eventId: r'$two'),
    );

    expect(plugin.shownBodies, ['one', 'two']);
    expect(plugin.shownDetails.last!.android, isNull);
    expect(
      NotificationTarget.decode(plugin.shownPayloads.last)!.eventId,
      r'$two',
    );
  });

  /// Rust tells of a message, the app asks how it stands and starts to
  /// show it, and while the room's picture is fetched the room is read on
  /// another device.
  group('what Rust told of, with its picture still on the way', () {
    const room = '!room:localhost';
    late Directory dataDir;
    late AppSettingsController settings;
    late FakeNative native;
    late _SlowAvatars avatars;
    late NotificationCoordinator coordinator;

    Map<String, Object?> summary({required int unread}) => {
      'id': room,
      'name': 'Room',
      'isInvited': false,
      'isEncrypted': false,
      'isEncryptionKnown': true,
      'isPinned': false,
      'isLowPriority': false,
      'isDirect': false,
      'isSpace': false,
      'activeMembersCount': 3,
      'joinedMembersCount': 3,
      'unreadCount': unread,
      'unreadMentionsCount': 0,
      'isMarkedUnread': false,
      'isOutdatedVersion': false,
      'showsMediaPreviews': true,
      'canSendMessages': true,
      'aliases': <String>[],
      'folders': <String>[],
      'heroNames': <String>[],
      'notificationMode': 'allMessages',
    };

    const notification = <String, Object?>{
      'status': 'event',
      'roomId': room,
      'eventId': r'$new',
      'roomName': 'Room',
      'roomAvatarUrl': 'mxc://localhost/room',
      'isDirect': false,
      'senderId': '@ann:localhost',
      'senderName': 'Ann',
      'timestampMillis': 5,
      'isMention': false,
      'isNoisy': true,
      'awaitingKey': false,
      'isUnreadable': false,
      'title': 'Room',
      'body': 'Ann: hello',
      'text': 'hello',
    };

    setUp(() async {
      dataDir = await Directory.systemTemp.createTemp('meteor_notif_avatar');
      settings = AppSettingsController(dataDir: dataDir.path);
      native = FakeNative(
        responses: {
          'sync_state': const {'state': 'idle'},
          'standing_notification': notification,
        },
      );
      MeteorNative.instanceForTesting = native;
      avatars = _SlowAvatars();
      final service = NotificationService.forTesting(
        plugin: plugin,
        avatars: avatars,
        isAndroid: false,
        runningAccountId: () => null,
      );
      coordinator = NotificationCoordinator(
        settings: settings,
        taps: NotificationTapRouter(),
        notificationService: service,
        appIconBadge: _NoBadge(),
      );
      await coordinator.start();
      coordinator
        ..setAuthenticated(true)
        ..setLifecycle(AppLifecycleState.paused);
      native.emitRooms([summary(unread: 0)], wholeList: true);
      await pumpEventQueue();
      native.emitRoom(summary(unread: 1));
      native.emit('notification', {
        'action': 'tell',
        'notification': notification,
      });
      await pumpEventQueue();
    });

    tearDown(() async {
      avatars.releaseAll();
      await coordinator.stop();
      MeteorNative.instanceForTesting = null;
      settings.dispose();
      await dataDir.delete(recursive: true);
    });

    test('shows once the picture is there', () async {
      expect(avatars.pending, hasLength(1));
      expect(plugin.visibleIds, isEmpty);

      avatars.releaseAll();
      await pumpEventQueue();

      expect(plugin.shownBodies, ['Ann: hello']);
    });

    test('never shows once its room was read meanwhile', () async {
      expect(avatars.pending, hasLength(1));

      native.emitRoom(summary(unread: 0));
      await pumpEventQueue();
      avatars.releaseAll();
      await pumpEventQueue();

      expect(plugin.shownBodies, isEmpty);
      expect(plugin.visibleIds, isEmpty);
    });

    test('never shows once the user left its room meanwhile', () async {
      native.emitRooms(const [], wholeList: true);
      await pumpEventQueue();
      avatars.releaseAll();
      await pumpEventQueue();

      expect(plugin.shownBodies, isEmpty);
    });

    test('never shows once its room was opened meanwhile', () async {
      coordinator.setActiveRoom(room);
      await pumpEventQueue();
      avatars.releaseAll();
      await pumpEventQueue();

      expect(plugin.shownBodies, isEmpty);
    });
  });

  group('without conversations, once a line is decrypted', () {
    const room = '!a:localhost';
    final moment = DateTime.fromMillisecondsSinceEpoch(1);
    late NotificationService windows;
    late _KnownAvatars gatedAvatars;

    RoomNotification saying(String body) => roomNotification(
      roomId: room,
      body: body,
      eventId: r'$first',
      at: moment,
    );
    final newer = roomNotification(
      roomId: room,
      body: 'Newer',
      eventId: r'$newer',
      at: DateTime.fromMillisecondsSinceEpoch(2),
    );

    String? leadsTo() =>
        NotificationTarget.decode(plugin.shownPayloads.last)?.eventId;

    Future<void> whileReplacing(Future<void> Function() meanwhile) async {
      final download = gatedAvatars.downloadGate = Completer<void>();
      final replacing = windows.replaceMessage(saying('Readable by now'));
      await pumpEventQueue();
      gatedAvatars.downloadGate = null;
      await meanwhile();
      download.complete();
      await replacing;
    }

    setUp(() async {
      gatedAvatars = _KnownAvatars(downloadedUrl: 'mxc://localhost/other');
      windows = NotificationService.forTesting(
        plugin: plugin,
        avatars: gatedAvatars,
        isAndroid: false,
        runningAccountId: () => null,
      );
      await windows.init();
    });

    test('shows it again without alerting', () async {
      await windows.showMessage(saying('Encrypted message'));
      await windows.replaceMessage(saying('Readable by now'));

      expect(plugin.shownBodies, ['Encrypted message', 'Readable by now']);
      final first = plugin.shownDetails.first!;
      final last = plugin.shownDetails.last!;
      expect(first.windows!.audio, isNull);
      expect(last.windows!.audio!.isSilent, isTrue);
      expect(first.macOS!.presentSound, isTrue);
      expect(last.macOS!.presentSound, isFalse);
      expect(last.macOS!.presentBanner, isFalse);
      expect(last.macOS!.presentList, isTrue);
    });

    test('waits for the notification it overtook', () async {
      final gate = plugin.showGate = Completer<void>();
      final showing = windows.showMessage(saying('Encrypted message'));
      final replacing = windows.replaceMessage(saying('Readable by now'));
      await pumpEventQueue();
      gate.complete();
      plugin.showGate = null;
      await Future.wait([showing, replacing]);

      expect(plugin.shownBodies.last, 'Readable by now');
    });

    test('leaves a newer message shown while its avatar loaded', () async {
      await windows.showMessage(saying('Encrypted message'));

      await whileReplacing(() => windows.showMessage(newer));

      expect(plugin.shownBodies, ['Encrypted message', 'Newer']);
      expect(leadsTo(), r'$newer');
    });

    test('leaves a newer message shown after a cancel', () async {
      await windows.showMessage(saying('Encrypted message'));

      await whileReplacing(() async {
        await windows.cancelRoom(room);
        await windows.showMessage(newer);
      });

      expect(plugin.shownBodies, ['Encrypted message', 'Newer']);
      expect(leadsTo(), r'$newer');
    });

    test('leaves a newer message already shown', () async {
      await windows.showMessage(saying('Encrypted message'));
      await windows.showMessage(newer);

      await windows.replaceMessage(saying('Readable by now'));

      expect(plugin.shownBodies, ['Encrypted message', 'Newer']);
    });

    test('leaves a notification away that was taken away', () async {
      await windows.showMessage(saying('Encrypted message'));
      await windows.cancelRoom(room);

      await windows.replaceMessage(saying('Readable by now'));

      expect(plugin.shownBodies, ['Encrypted message']);
      expect(plugin.visibleIds, isEmpty);
    });

    test('a line taken back takes its notification away', () async {
      await windows.showMessage(saying('Encrypted message'));

      await windows.withdrawMessage(saying('Incoming call'));

      expect(plugin.visibleIds, isEmpty);
    });

    test('a line taken back leaves a newer message shown', () async {
      await windows.showMessage(saying('Encrypted message'));
      await windows.showMessage(newer);

      await windows.withdrawMessage(saying('Incoming call'));

      expect(plugin.visibleIds, hasLength(1));
      expect(plugin.shownBodies, ['Encrypted message', 'Newer']);
    });

    group('a redacted message', () {
      late List<String> removedPushes;

      NotificationService started() => NotificationService.forTesting(
        plugin: plugin,
        avatars: gatedAvatars,
        isAndroid: false,
        runningAccountId: () => null,
        removeDeliveredEventPushes: (eventId) async =>
            removedPushes.add(eventId),
      );

      setUp(() => removedPushes = []);

      test('takes away the notification the app showed of it before it was '
          'restarted', () async {
        await windows.showMessage(saying('oops'));
        final restarted = started();
        await restarted.init();

        await restarted.withdrawRedacted(saying(''));

        expect(plugin.visibleIds, isEmpty);
      });

      test('leaves the notification of a newer message, which is all the '
          'system shows of the room', () async {
        await windows.showMessage(saying('oops'));
        await windows.showMessage(newer);
        final restarted = started();
        await restarted.init();

        await restarted.withdrawRedacted(saying(''));

        expect(plugin.visibleIds, hasLength(1));
        expect(leadsTo(), r'$newer');
      });

      test('has the system take away the push it showed of it by '
          'itself', () async {
        final service = started();
        await service.init();

        await service.withdrawRedacted(saying(''));

        expect(removedPushes, [r'$first']);
      });
    });

    test(
      'a line taken back leaves a newer message on its way to come',
      () async {
        await windows.showMessage(saying('Encrypted message'));
        final elsewhere = plugin.showGate = Completer<void>();
        final showingElsewhere = windows.showMessage(
          roomNotification(roomId: '!b:localhost', body: 'Elsewhere'),
        );
        await pumpEventQueue();
        plugin.showGate = null;
        final withdrawing = windows.withdrawMessage(saying('Incoming call'));
        await pumpEventQueue();
        final download = gatedAvatars.downloadGate = Completer<void>();
        final showing = windows.showMessage(newer);
        await pumpEventQueue();
        gatedAvatars.downloadGate = null;
        elsewhere.complete();
        await Future.wait([showingElsewhere, withdrawing]);
        download.complete();
        await showing;

        expect(plugin.shownBodies, ['Encrypted message', 'Elsewhere', 'Newer']);
        expect(leadsTo(), r'$newer');
        expect(plugin.visibleIds, hasLength(2));
      },
    );
  });

  test('the avatar file stays held until the plugin has shown it', () async {
    final files = _AvatarFiles();
    final showing = NotificationService.forTesting(
      plugin: plugin,
      avatars: files,
    );
    await showing.init();
    plugin.showGate = Completer<void>();

    final shown = showing.showMessage(
      roomNotification(
        roomId: '!a:localhost',
        roomName: 'Room',
        body: 'hello',
        isMention: false,
        avatarUrl: 'mxc://localhost/avatar',
      ),
    );
    await pumpEventQueue();
    expect(files.held, ['/avatars/mxc://localhost/avatar']);
    expect(files.released, isEmpty);

    plugin.showGate!.complete();
    await shown;

    expect(plugin.shownBodies, ['hello']);
    expect(files.released, files.held);
  });
}

/// Writes nothing, and tells which avatar files were held and released.
class _AvatarFiles implements NotificationAvatarLoader {
  final List<String> held = [];
  final List<String> released = [];

  @override
  Future<PreparedNotificationAvatar?> prepare({
    required String roomId,
    required String? avatarUrl,
    String? path,
  }) async => _KnownAvatars.downloaded;

  @override
  Future<String?> holdTempPng({
    required String avatarUrl,
    required PreparedNotificationAvatar avatar,
  }) async {
    final path = '/avatars/$avatarUrl';
    held.add(path);
    return path;
  }

  @override
  void releaseTempPng(String path) => released.add(path);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
