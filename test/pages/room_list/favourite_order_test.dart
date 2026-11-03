import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/favourite_order.dart';
import 'package:meteor/services/native/hub.dart';

RoomSummary _favourite(String id, [double? order]) =>
    RoomSummary(id: id, name: id, isPinned: true, favouriteOrder: order);

List<String> _sorted(List<RoomSummary> rooms) {
  final sorted = List.of(rooms)
    ..sort((a, b) => compareFavourites(a, b, (a, b) => a.id.compareTo(b.id)));
  return [for (final room in sorted) room.id];
}

/// The rooms as the list would show them once [orders] are applied.
List<String> _afterWrites(
  List<RoomSummary> favourites,
  Map<String, double> orders,
) => _sorted([
  for (final room in favourites)
    orders.containsKey(room.id)
        ? room.copyWith(favouriteOrder: orders[room.id])
        : room,
]);

void main() {
  group('compareFavourites', () {
    test('sorts by order, then rooms without one by the fallback', () {
      expect(
        _sorted([
          _favourite('d'),
          _favourite('c', 0.9),
          _favourite('b'),
          _favourite('a', 0.1),
        ]),
        ['a', 'c', 'b', 'd'],
      );
    });

    test('equal orders fall back', () {
      expect(_sorted([_favourite('b', 0.5), _favourite('a', 0.5)]), ['a', 'b']);
    });
  });

  group('favouriteOrderWrites', () {
    final ordered = [
      _favourite('a', 0.2),
      _favourite('b', 0.4),
      _favourite('c', 0.6),
      _favourite('d', 0.8),
    ];

    test('a room dropped between two others takes their midpoint', () {
      final writes = favouriteOrderWrites(ordered, 3, 1);
      expect(writes.keys, ['d']);
      expect(writes['d'], closeTo(0.3, 1e-12));
      expect(_afterWrites(ordered, writes), ['a', 'd', 'b', 'c']);
    });

    test('the top is halfway to 0 and the bottom halfway to 1', () {
      expect(favouriteOrderWrites(ordered, 2, 0), {'c': 0.1});
      expect(favouriteOrderWrites(ordered, 0, 3), {'a': 0.9});
    });

    test('moving down counts the target without the moved room', () {
      final writes = favouriteOrderWrites(ordered, 0, 2);
      expect(writes.keys, ['a']);
      expect(_afterWrites(ordered, writes), ['b', 'c', 'a', 'd']);
    });

    test('neighbours with the same order renumber the rooms evenly', () {
      final favourites = [
        _favourite('a', 0.5),
        _favourite('b', 0.5),
        _favourite('c', 0.9),
      ];
      final writes = favouriteOrderWrites(favourites, 2, 1);
      expect(writes, {'a': 0.25, 'c': 0.5, 'b': 0.75});
      expect(_afterWrites(favourites, writes), ['a', 'c', 'b']);
    });

    test('neighbours without a double between them renumber', () {
      const lower = 0.5;
      // The next double after 0.5.
      const upper = 0.5000000000000001;
      final favourites = [
        _favourite('a', lower),
        _favourite('b', upper),
        _favourite('c', 0.9),
      ];
      expect(lower < upper, isTrue);
      final writes = favouriteOrderWrites(favourites, 2, 1);
      expect(writes.length, greaterThan(1));
      expect(_afterWrites(favourites, writes), ['a', 'c', 'b']);
    });

    test('renumbering leaves out rooms whose order stays', () {
      final favourites = [
        _favourite('a', 0.25),
        _favourite('b', 0.25),
        _favourite('c', 0.9),
      ];
      expect(favouriteOrderWrites(favourites, 2, 1), {'c': 0.5, 'b': 0.75});
    });

    test('a room put above the unordered ones only needs an order', () {
      final favourites = [
        _favourite('a', 0.5),
        _favourite('b'),
        _favourite('c'),
      ];
      final writes = favouriteOrderWrites(favourites, 2, 1);
      expect(writes, {'c': 0.75});
      expect(_afterWrites(favourites, writes), ['a', 'c', 'b']);
    });

    test('rooms that all lack an order: the top needs no renumbering', () {
      final favourites = [_favourite('a'), _favourite('b'), _favourite('c')];
      final writes = favouriteOrderWrites(favourites, 2, 0);
      expect(writes, {'c': 0.5});
      expect(_afterWrites(favourites, writes), ['c', 'a', 'b']);
    });

    test('a room put among unordered ones renumbers all of them', () {
      final favourites = [
        _favourite('a', 0.5),
        _favourite('b'),
        _favourite('c'),
        _favourite('d'),
      ];
      final writes = favouriteOrderWrites(favourites, 3, 2);
      expect(writes, {'a': 0.2, 'b': 0.4, 'd': 0.6, 'c': 0.8});
      expect(_afterWrites(favourites, writes), ['a', 'b', 'd', 'c']);
    });
  });

  group('FavouriteOrderWrites', () {
    final server = [_favourite('a', 0.2), _favourite('b', 0.6)];

    late List<Map<String, double>> sent;
    late List<Completer<void>> pending;
    late List<HubException?> reported;
    late FavouriteOrderWrites writes;

    setUp(() {
      sent = [];
      pending = [];
      reported = [];
      writes = FavouriteOrderWrites(
        write: (orders) {
          sent.add(orders);
          final done = Completer<void>();
          pending.add(done);
          return done.future;
        },
        onWritten: reported.add,
      );
    });

    double? orderOf(List<RoomSummary> rooms, String id) =>
        rooms.firstWhere((room) => room.id == id).favouriteOrder;

    double? shownOrderOf(String id, [List<RoomSummary>? serverRooms]) {
      final rooms = serverRooms ?? server;
      writes.removeSynced(rooms);
      return orderOf(writes.apply(rooms), id);
    }

    List<RoomSummary> serverWith(double bOrder) => [
      server[0],
      _favourite('b', bOrder),
    ];

    test('shows the new order until the write fails', () async {
      writes.move({'b': 0.1}, server);
      expect(shownOrderOf('b'), 0.1);

      pending.single.completeError(const HubException('refused'));
      await pumpEventQueue();
      expect(reported.single, isA<HubException>());
      expect(shownOrderOf('b'), 0.6);
      expect(writes.isEmpty, isTrue);
    });

    test('a write on its way survives sync that has not caught up', () {
      writes.move({'b': 0.1}, server);
      expect(shownOrderOf('b'), 0.1);
    });

    test('a written order gives way once sync brings its echo', () async {
      writes.move({'b': 0.1}, server);
      pending.single.complete();
      await pumpEventQueue();
      expect(reported, [null]);
      expect(shownOrderOf('b'), 0.1);
      expect(writes.isEmpty, isFalse);

      expect(shownOrderOf('b', serverWith(0.1)), 0.1);
      expect(writes.isEmpty, isTrue);
    });

    test('a written order gives way to another client\'s order', () async {
      writes.move({'b': 0.1}, server);
      pending.single.complete();
      await pumpEventQueue();
      expect(shownOrderOf('b', serverWith(0.7)), 0.7);
      expect(writes.isEmpty, isTrue);
    });

    test('moves wait for the write before them and go out in order', () async {
      writes.move({'b': 0.1}, server);
      writes.move({'a': 0.05}, server);
      writes.move({'b': 0.3}, server);
      expect(sent, [
        {'b': 0.1},
      ]);

      pending[0].complete();
      await pumpEventQueue();
      expect(sent, [
        {'b': 0.1},
        {'a': 0.05, 'b': 0.3},
      ]);

      pending[1].complete();
      await pumpEventQueue();
      expect(sent, hasLength(2));
      expect(reported, [null, null]);
    });

    test('the echo of an older write keeps a newer order in place', () async {
      writes.move({'b': 0.1}, server);
      pending[0].complete();
      await pumpEventQueue();
      writes.move({'b': 0.3}, server);
      pending[1].complete();
      await pumpEventQueue();

      expect(shownOrderOf('b', serverWith(0.1)), 0.3);
      expect(shownOrderOf('b', serverWith(0.6)), 0.3);
      expect(shownOrderOf('b', serverWith(0.3)), 0.3);
      expect(writes.isEmpty, isTrue);
    });

    test(
      'an echo arriving before a newer write is sent changes nothing',
      () async {
        writes.move({'b': 0.1}, server);
        writes.move({'b': 0.3}, server);
        expect(shownOrderOf('b', serverWith(0.1)), 0.3);

        pending[0].complete();
        await pumpEventQueue();
        expect(shownOrderOf('b', serverWith(0.1)), 0.3);
        expect(sent.last, {'b': 0.3});
      },
    );

    test('a failed write keeps a later move of the same room', () async {
      writes.move({'b': 0.1}, server);
      writes.move({'b': 0.3}, server);
      pending[0].completeError(const HubException('refused'));
      await pumpEventQueue();

      expect(shownOrderOf('b'), 0.3);
      expect(sent.last, {'b': 0.3});
    });

    test('rooms that are no longer favourites keep no order', () async {
      writes.move({'b': 0.1}, server);
      pending.single.complete();
      await pumpEventQueue();
      final unpinned = [
        server[0],
        const RoomSummary(id: 'b', name: 'b', favouriteOrder: null),
      ];
      expect(orderOf(writes.apply(unpinned), 'b'), isNull);
      writes.removeSynced(unpinned);
      expect(writes.isEmpty, isTrue);
    });
  });
}
