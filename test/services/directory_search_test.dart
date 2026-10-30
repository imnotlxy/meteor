import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/services/directory_search.dart';
import 'package:meteor/services/native/hub.dart';

const _timeout = HubException('timed out', code: HubErrorCode.timeout);

const _bob = DirectChatUserEntry(displayName: 'Bob', mxid: '@bob:hs');

void main() {
  test('only the latest search may publish, even for the same query', () async {
    final search = userSearchController();
    final first = Completer<List<DirectChatUserEntry>>();
    search.search(directory: () => first.future, lookup: () async => null);
    search.search(
      directory: () async => const [_bob],
      lookup: () async => null,
    );
    await pumpEventQueue();
    expect(search.items, [_bob]);

    first.completeError(_timeout);
    await pumpEventQueue();
    expect(search.items, [_bob]);
    expect(search.error, isNull);
    expect(search.isLoading, isFalse);
  });

  test('a reset invalidates the pending search', () async {
    final search = userSearchController();
    final pending = Completer<List<DirectChatUserEntry>>();
    search.search(directory: () => pending.future, lookup: () async => null);
    search.reset(isLoading: true);

    pending.complete(const [_bob]);
    await pumpEventQueue();
    expect(search.items, isEmpty);
    expect(search.isLoading, isTrue);
  });

  test('the exact match and directory results arrive independently', () async {
    final search = userSearchController();
    final directory = Completer<List<DirectChatUserEntry>>();
    final lookup = Completer<DirectChatUserEntry?>();
    search.search(
      directory: () => directory.future,
      lookup: () => lookup.future,
    );

    const exact = DirectChatUserEntry(displayName: '@a:hs', mxid: '@a:hs');
    lookup.complete(exact);
    await pumpEventQueue();
    expect(search.items, [exact]);
    expect(search.isLoading, isTrue);

    directory.completeError(_timeout);
    await pumpEventQueue();
    expect(search.items, [exact]);
    expect(search.error, _timeout);
    expect(search.isLoading, isFalse);
  });

  test(
    'a listed entry replaces the bare exact match and comes first',
    () async {
      final search = roomSearchController();
      const bare = DiscoverRoomEntry(
        roomId: '',
        name: '#club:hs',
        alias: '#club:hs',
      );
      const other = DiscoverRoomEntry(
        roomId: '!o:hs',
        name: 'Other',
        alias: '#o:hs',
      );
      const listed = DiscoverRoomEntry(
        roomId: '!c:hs',
        name: 'Club',
        alias: '#club:hs',
      );
      search.search(
        directory: () async => const [other, listed],
        lookup: () async => bare,
      );
      await pumpEventQueue();
      expect(search.items, [listed, other]);
    },
  );

  test('a failed lookup leaves the directory results', () async {
    final search = userSearchController();
    search.search(
      directory: () async => const [_bob],
      lookup: () async => throw _timeout,
    );
    await pumpEventQueue();
    expect(search.items, [_bob]);
    expect(search.error, isNull);
    expect(search.isLoading, isFalse);
  });
}
