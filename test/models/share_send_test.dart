import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/share_send.dart';

void main() {
  test('rooms that are stored say so', () {
    final rooms = ShareRooms.fromJson({
      'state': 'stored',
      'rooms': <Object?>[],
    });

    expect(rooms.isStored, isTrue);
  });

  test('rooms that were never fetched are not stored', () {
    final rooms = ShareRooms.fromJson({
      'state': 'notFetched',
      'rooms': <Object?>[],
    });

    expect(rooms.state, ShareRoomsState.notFetched);
    expect(rooms.isStored, isFalse);
  });

  test('a state this build does not know reads as not stored', () {
    final rooms = ShareRooms.fromJson({
      'state': 'refreshing',
      'rooms': <Object?>[],
    });

    expect(rooms.isStored, isFalse);
  });

  test('rooms without a state do not decode', () {
    expect(
      () => ShareRooms.fromJson({'rooms': <Object?>[]}),
      throwsA(isA<TypeError>()),
    );
    expect(
      () => ShareRooms.fromJson({'state': null, 'rooms': <Object?>[]}),
      throwsA(isA<TypeError>()),
    );
  });

  test('a state that is no name does not decode', () {
    expect(
      () => ShareRooms.fromJson({'state': 1, 'rooms': <Object?>[]}),
      throwsA(isA<TypeError>()),
    );
  });
}
