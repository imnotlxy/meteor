import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/timeline_lifecycle.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';

const _lease = {'path': '/cache/m', 'lease': 7};

List<String?> _accountsOf(FakeNative native, String name) => [
  for (final command in native.commands)
    if (command.name == name) command.accountId,
];

void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  void bringToFront(String? accountId) =>
      native.emit('foreground_account', accountId);

  group('the wire', () {
    test('an event says whose it is', () async {
      final events = <NativeEvent>[];
      final subscription = native.events.listen(events.add);

      native.dispatch([1, 'room_details_changed', '"!r:x"', 'a']);
      native.dispatch([1, 'logged_out', 'null', null]);
      await pumpEventQueue();
      await subscription.cancel();

      expect([for (final event in events) event.accountId], ['a', null]);
    });

    test('who is in front follows the order of the events', () {
      expect(native.foregroundAccountId, isNull);

      native.dispatch([1, 'foreground_account', '"a"', null]);
      expect(native.foregroundAccountId, 'a');

      native.dispatch([1, 'foreground_account', 'null', null]);
      expect(native.foregroundAccountId, isNull);
    });
  });

  group('commands', () {
    test('go to the account in front when they are called', () async {
      bringToFront('a');
      await Hub.leaveRoom('!r:x');
      bringToFront('b');
      await Hub.leaveRoom('!r:x');

      expect([for (final c in native.commands) c.accountId], ['a', 'b']);
    });

    test('of a view stay with its account across a switch', () async {
      bringToFront('a');
      final view = Hub.current;
      bringToFront('b');

      await view.leaveRoom('!r:x');
      await const AccountHub('c').leaveRoom('!r:x');

      expect([for (final c in native.commands) c.accountId], ['a', 'c']);
    });

    test('name no account while none is in front', () async {
      bringToFront('a');
      bringToFront(null);

      await Hub.leaveRoom('!r:x');

      expect(native.commands.single.accountId, isNull);
    });

    test('of the app as a whole belong to no account', () async {
      bringToFront('a');
      native.responses['list_accounts'] = {'accounts': <Object>[]};

      await Hub.configureStorage(
        '/data',
        hideUnknownEvents: false,
        sendReadReceipts: true,
      );
      await Hub.setHideUnknownEvents(true);
      await Hub.setSendReadReceipts(true);
      await Hub.listAccounts();
      await Hub.switchAccount('b');
      await Hub.removeAccount('c');
      await Hub.login(homeserverUrl: 'u', username: 'n', password: 'p');
      await Hub.oauthAbortLogin(1);

      expect(native.commands, hasLength(8));
      expect([
        for (final c in native.commands) c.accountId,
      ], everyElement(null));
    });

    test('releases a media lease on the account that gave it out', () async {
      native.responses['message_media_file'] = _lease;
      bringToFront('a');
      final lease = await Hub.mediaFile(roomId: '!r:x', mediaSource: 'mxc://m');

      bringToFront('b');
      lease.release();
      await pumpEventQueue();

      expect(_accountsOf(native, 'message_media_file'), ['a']);
      expect(_accountsOf(native, 'message_media_file_release'), ['a']);
    });

    test('stay with the account a lease was asked of when it arrives after '
        'a switch', () async {
      native.responses['message_media_file'] = _lease;
      final fetched = native.gates['message_media_file'] = Completer<void>();
      bringToFront('a');
      final leasing = Hub.mediaFile(roomId: '!r:x', mediaSource: 'mxc://m');

      bringToFront('b');
      fetched.complete();
      final lease = await leasing;
      lease.release();
      await pumpEventQueue();

      expect(_accountsOf(native, 'message_media_file_release'), ['a']);
    });

    test('that sign out or need the account name it', () async {
      bringToFront('a');
      native.responses['chat_background_dir'] = '/dir';

      await Hub.logout();
      await Hub.chatBackgroundDir();

      expect([for (final c in native.commands) c.accountId], ['a', 'a']);
    });
  });

  group('events', () {
    late List<String?> shown;
    late StreamSubscription<String> subscription;

    setUp(() {
      shown = [];
      subscription = HubEvents.roomDetailsChanged.listen(shown.add);
    });

    tearDown(() => subscription.cancel());

    Future<void> emitFrom(String accountId) async {
      native.emit('room_details_changed', '!from-$accountId:x', accountId);
      await pumpEventQueue();
    }

    test('of a background account stay out of the foreground', () async {
      bringToFront('a');

      await emitFrom('b');
      await emitFrom('a');

      expect(shown, ['!from-a:x']);
    });

    test('follow the switch from one account to the next', () async {
      bringToFront('a');
      await emitFrom('a');

      bringToFront(null);
      await emitFrom('a');
      await emitFrom('b');

      bringToFront('b');
      await emitFrom('a');
      await emitFrom('b');

      expect(shown, ['!from-a:x', '!from-b:x']);
    });

    test('in flight when the account leaves the front stay out too', () async {
      bringToFront('a');

      native.emit('room_details_changed', '!late:x', 'a');
      bringToFront('b');
      native.emit('room_details_changed', '!late:x', 'a');
      await pumpEventQueue();

      expect(shown, ['!late:x']);
    });

    test('of no account in front are not shown', () async {
      await emitFrom('a');

      expect(shown, isEmpty);
    });

    test('of a timeline keep to their account as well', () async {
      final lifecycle = <TimelineLifecycle>[];
      final lifecycleSubscription = HubEvents.timelineLifecycle.listen(
        lifecycle.add,
      );
      bringToFront('a');

      native.emit('timeline_history_gap', {
        'timelineKey': '!r:x',
        'filled': false,
        'reachedStart': false,
      }, 'b');
      await pumpEventQueue();
      expect(lifecycle, isEmpty);

      native.emit('timeline_history_gap', {
        'timelineKey': '!r:x',
        'filled': false,
        'reachedStart': false,
      }, 'a');
      await pumpEventQueue();
      await lifecycleSubscription.cancel();
      expect(lifecycle, hasLength(1));
    });

    test('of the whole app get through whoever is in front', () async {
      final restored = <bool>[];
      final restoredSubscription = HubEvents.sessionRestored.listen(
        restored.add,
      );
      bringToFront('a');

      native.emit('session_restored', true);
      await pumpEventQueue();
      await restoredSubscription.cancel();

      expect(restored, [true]);
    });

    test('of an account reach its own view, in front or not', () async {
      final ofB = <String>[];
      final ofBSubscription = const AccountEvents('b').roomDetailsChanged
          .listen(ofB.add);
      bringToFront('a');

      await emitFrom('a');
      await emitFrom('b');
      native.emit('session_restored', true);
      await pumpEventQueue();
      await ofBSubscription.cancel();

      expect(ofB, ['!from-b:x']);
    });

    test('are decoded once for the foreground and an account view', () async {
      final rooms = <Object>[];
      final fromFront = HubEvents.roomList.listen(rooms.add);
      final fromView = const AccountEvents('a').roomList.listen(rooms.add);
      bringToFront('a');

      native.emitRooms(<Object>[], accountId: 'a');
      await pumpEventQueue();
      await fromFront.cancel();
      await fromView.cancel();

      expect(rooms, hasLength(2));
      expect(rooms.first, same(rooms.last));
    });
  });
}
