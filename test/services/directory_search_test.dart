import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/services/directory_search.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

const _timeout = HubException('timed out', code: HubErrorCode.timeout);

const _bob = DirectChatUserEntry(displayName: 'Bob', mxid: '@bob:hs');

void main() {
  test('only the latest search may publish, even for the same query', () async {
    final search = userSearchController();
    final first = Completer<List<DirectChatUserEntry>>();
    search.search(directory: (_) => first.future, lookup: () async => null);
    search.search(
      directory: (_) async => const [_bob],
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
    search.search(directory: (_) => pending.future, lookup: () async => null);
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
      directory: (_) => directory.future,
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
        directory: (_) async => const [other, listed],
        lookup: () async => bare,
      );
      await pumpEventQueue();
      expect(search.items, [listed, other]);
    },
  );

  test('a failed lookup leaves the directory results', () async {
    final search = userSearchController();
    search.search(
      directory: (_) async => const [_bob],
      lookup: () async => throw _timeout,
    );
    await pumpEventQueue();
    expect(search.items, [_bob]);
    expect(search.error, isNull);
    expect(search.isLoading, isFalse);
  });

  group('a directory search still running', () {
    late CommandCancellation running;
    late DirectorySearchController<String> search;

    void start() => search.search(
      directory: (cancellation) {
        running = cancellation;
        return Completer<List<String>>().future;
      },
      lookup: () async => null,
    );

    setUp(() {
      search = DirectorySearchController(isSameItem: (a, b) => a == b);
      start();
    });

    test('runs for as long as nothing replaces it', () {
      expect(running.isCancelled, isFalse);
      search.dispose();
    });

    test('is cancelled by the next search', () {
      final first = running;

      start();

      expect(first.isCancelled, isTrue);
      expect(running.isCancelled, isFalse);
      search.dispose();
    });

    test('is cancelled as soon as the query changes', () {
      search.reset(isLoading: true);

      expect(running.isCancelled, isTrue);
      search.dispose();
    });

    test('is cancelled when the page goes away', () {
      search.dispose();

      expect(running.isCancelled, isTrue);
    });
  });

  group('while the server fails', () {
    late CommandCancellation cancellation;
    late Completer<List<DirectChatUserEntry>> directory;
    late DirectorySearchController<DirectChatUserEntry> search;

    setUp(() {
      directory = Completer();
      search = userSearchController();
      search.search(
        directory: (given) {
          cancellation = given;
          return directory.future;
        },
        lookup: () async => null,
      );
    });

    test('the first failure shows right away, with the search going on', () {
      cancellation.onTrouble?.call(_timeout);

      expect(search.error, _timeout);
      expect(search.isLoading, isTrue);
    });

    test('the answer replaces the failure', () async {
      cancellation.onTrouble?.call(_timeout);

      directory.complete(const [_bob]);
      await pumpEventQueue();

      expect(search.error, isNull);
      expect(search.items, [_bob]);
    });

    test('a failure of a search given up on stays unseen', () {
      final abandoned = cancellation;
      search.search(
        directory: (_) => Completer<List<DirectChatUserEntry>>().future,
        lookup: () async => null,
      );

      abandoned.onTrouble?.call(_timeout);

      expect(search.error, isNull);
    });

    test('a retry starts nothing new while the search goes on', () {
      cancellation.onTrouble?.call(_timeout);
      var restarts = 0;

      search.retry(() => restarts++);

      expect(restarts, 0);
      expect(search.error, isNull);
      expect(search.isLoading, isTrue);
    });

    test('a retry starts over once the search has ended', () async {
      directory.completeError(_timeout);
      await pumpEventQueue();
      var restarts = 0;

      search.retry(() => restarts++);

      expect(restarts, 1);
    });
  });

  group('over the hub', () {
    late _PendingNative native;

    setUp(() {
      native = _PendingNative();
      MeteorNative.instanceForTesting = native;
    });
    tearDown(() => MeteorNative.instanceForTesting = null);

    test('cancelling reaches the command it started', () {
      final cancellation = CommandCancellation();
      unawaited(
        Hub.searchDirectChatUsers(
          'bob',
          cancellation: cancellation,
        ).then((_) {}, onError: (_) {}),
      );

      cancellation.cancel();

      expect(native.cancelled, hasLength(1));
    });

    test('a cancellation that came first still reaches the command', () {
      final cancellation = CommandCancellation()..cancel();

      unawaited(
        Hub.discoverRooms(
          homeserver: '',
          query: 'book',
          cancellation: cancellation,
        ).then((_) {}, onError: (_) {}),
      );

      expect(native.cancelled, hasLength(1));
    });

    test('a retry reaches the command it started', () {
      final cancellation = CommandCancellation();
      unawaited(
        Hub.searchDirectChatUsers(
          'bob',
          cancellation: cancellation,
        ).then((_) {}, onError: (_) {}),
      );

      cancellation.retryNow();

      expect(native.retried, hasLength(1));
    });

    test('only the trouble of its own command reaches a search', () {
      final troubles = <HubException>[];
      final cancellation = CommandCancellation(onTrouble: troubles.add);
      unawaited(
        Hub.searchDirectChatUsers(
          'bob',
          cancellation: cancellation,
        ).then((_) {}, onError: (_) {}),
      );
      cancellation.retryNow();
      final requestId = native.retried.single;

      native.tell(requestId + 1, 'timeout', 'not this one');
      native.tell(requestId, 'network', 'offline');

      expect(troubles.single.code, HubErrorCode.network);
      expect(troubles.single.details, 'offline');
    });
  });

  group('the commands of a page', () {
    test('all end with it, but not those that have answered', () async {
      final commands = PageCommands();
      final running = <CommandCancellation>[];
      final answered = Completer<void>();
      final first = commands.run((cancellation) {
        running.add(cancellation);
        return answered.future;
      });
      unawaited(
        commands.run((cancellation) {
          running.add(cancellation);
          return Completer<void>().future;
        }),
      );
      answered.complete();
      await first;

      commands.cancelAll();

      expect(running.map((command) => command.isCancelled), [false, true]);
    });
  });
}

/// Never answers, as a server in trouble would not.
class _PendingNative extends MeteorNative {
  _PendingNative() : super.forTesting();

  final cancelled = <int>[];
  final retried = <int>[];
  final _events = StreamController<NativeEvent>.broadcast(sync: true);

  void tell(int requestId, String errorCode, String message) => _events.add(
    NativeEvent(
      name: 'command_trouble',
      payload: {
        'requestId': requestId,
        'errorCode': errorCode,
        'message': message,
      },
    ),
  );

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) => Completer<NativeCommandResult>().future;

  @override
  void cancelCommand(int requestId) => cancelled.add(requestId);

  @override
  void retryCommand(int requestId) => retried.add(requestId);
}
