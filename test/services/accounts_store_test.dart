import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

const _alice = AccountSummary(
  id: 'a',
  userId: '@alice:x',
  homeserverUrl: 'https://x',
  isActive: true,
);
const _bob = AccountSummary(
  id: 'b',
  userId: '@bob:x',
  homeserverUrl: 'https://x',
);

void main() {
  late FakeNative native;
  final store = AccountsStore.instance;

  setUp(() {
    native = FakeNative();
    MeteorNative.instanceForTesting = native;
    store
      ..accountsForTesting = const [_alice, _bob]
      ..start();
  });

  tearDown(() async {
    await store.stop();
    store.accountsForTesting = const [];
    MeteorNative.instanceForTesting = null;
  });

  test('the total of an account in the background reaches its entry', () async {
    native
      ..emit('foreground_account', 'a')
      ..dispatch([
        1,
        'account_unread',
        '{"unreadCount":3,"unreadMentionsCount":1}',
        'b',
      ]);
    await pumpEventQueue();

    expect(store.value[1].unread.count, 3);
    expect(store.value[1].unread.mentionsCount, 1);
    expect(store.value[0].unread.count, 0);
    expect(store.value[1].userId, _bob.userId);
  });

  void tellUnread(String account, int count) => native.dispatch([
    1,
    'account_unread',
    '{"unreadCount":$count,"unreadMentionsCount":0}',
    account,
  ]);

  Map<String, Object?> listedAccount(String id, int unread) => {
    'id': id,
    'userId': '@$id:x',
    'homeserverUrl': 'https://x',
    'isActive': id == 'a',
    'needsSignIn': false,
    'unreadCount': unread,
    'unreadMentionsCount': 0,
  };

  group('a listing on its way while a total is told', () {
    late Completer<void> answer;

    setUp(() {
      answer = Completer<void>();
      native.gates['list_accounts'] = answer;
      native.responses['list_accounts'] = {
        'accounts': [listedAccount('a', 0), listedAccount('b', 1)],
      };
    });

    Future<void> listWhileTold() async {
      final listing = store.refresh();
      tellUnread('b', 5);
      await pumpEventQueue();
      answer.complete();
      await listing;
    }

    test('keeps the total told after it was asked for', () async {
      await listWhileTold();

      expect(store.value[1].unread.count, 5);
      expect(store.value[0].unread.count, 0);
    });

    test('keeps it on the first load, with nothing listed yet', () async {
      store.accountsForTesting = const [];

      await listWhileTold();

      expect(store.value[1].unread.count, 5);
    });

    test('has the last word on a total told before it was asked for', () async {
      tellUnread('b', 5);
      await pumpEventQueue();
      final listing = store.refresh();
      answer.complete();
      await listing;

      expect(store.value[1].unread.count, 1);
      expect(store.toldUnreadCount, 0);
    });

    test('leaves the next listing the last word', () async {
      await listWhileTold();

      await store.refresh();

      expect(store.value[1].unread.count, 1);
      expect(store.toldUnreadCount, 0);
    });

    test('forgets the total of an account that is gone', () async {
      native.responses['list_accounts'] = {
        'accounts': [listedAccount('a', 0)],
      };

      await listWhileTold();

      expect(store.value.single.id, 'a');
      expect(store.toldUnreadCount, 0);
    });

    test('keeps what was told if it fails', () async {
      native.responses['list_accounts'] = const NativeCommandResult(
        ok: false,
        error: 'nope',
        json: null,
        bytes: null,
      );

      await listWhileTold();

      expect(store.value[1].unread.count, 5);
      expect(store.toldUnreadCount, 1);
    });
  });

  test('an account changing by itself lists the accounts again', () async {
    native.dispatch([1, 'accounts_changed', 'null', null]);
    await pumpEventQueue();

    expect(
      native.commands.where((command) => command.name == 'list_accounts'),
      hasLength(1),
    );
  });

  test('nothing decodes what nobody listens to', () async {
    native
      ..emit('foreground_account', 'a')
      ..dispatch([1, 'room_list_changed', 'not json', 'b']);
    await pumpEventQueue();

    expect(native.foregroundAccountId, 'a');
  });

  test('started again while it stops, it follows the changes again', () async {
    final stopping = store.stop();
    store.start();
    await stopping;

    native.dispatch([1, 'accounts_changed', 'null', null]);
    await pumpEventQueue();

    expect(
      native.commands.where((command) => command.name == 'list_accounts'),
      hasLength(1),
    );
  });

  test('the same accounts listed of another Rust are told of', () {
    final listed = store.value;
    var told = 0;
    void count() => told++;
    store.addListener(count);
    addTearDown(() => store.removeListener(count));

    MeteorNative.instanceForTesting = FakeNative();
    expect(store.value, isEmpty);
    store.accountsForTesting = listed;

    expect(store.value, listed);
    expect(told, 1);
  });
}
