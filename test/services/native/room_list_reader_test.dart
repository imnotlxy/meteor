import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/room_list_reader.dart';

import '../../support/fake_native.dart';

Map<String, Object?> _room(String id, [String? name]) => {
  'id': id,
  'name': name ?? id,
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 2,
  'joinedMembersCount': 2,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'aliases': <Object?>[],
  'folders': <String>[],
  'heroNames': <Object?>[],
  'notificationMode': 'allMessages',
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
};

void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  List<String> names(Iterable<dynamic> rooms) => [
    for (final room in rooms) room.name as String,
  ];

  test('decodes a row only at a revision it has not read', () {
    final reader = RoomListReader.of('a');
    native.setRooms([_room('!a'), _room('!b')], 'a');
    final first = reader.read()!;
    expect(native.roomRowDecodes, 2);

    expect(reader.read(), same(first));
    expect(native.roomRowDecodes, 2);

    native.setRooms([_room('!a'), _room('!b', 'B renamed')], 'a');
    final second = reader.read()!;
    expect(native.roomRowDecodes, 3);
    expect(names(second), ['!a', 'B renamed']);
    expect(second.first, same(first.first));
    expect(second.last, isNot(same(first.last)));
  });

  test('a room gone leaves the list', () {
    final reader = RoomListReader.of('a');
    native.setRooms([_room('!a'), _room('!b')], 'a');
    reader.read();

    native.setRooms([_room('!b')], 'a');

    expect(names(reader.read()!), ['!b']);
    expect(native.roomRowDecodes, 2);
  });

  test('tells the rooms that changed since it last told', () {
    final reader = RoomListReader.of('a');
    native.setRooms([_room('!a'), _room('!b')], 'a');
    expect(reader.announce(wholeList: false).isWholeList, isTrue);

    native.setRooms([_room('!a'), _room('!b', 'B renamed')], 'a');
    reader.read();
    final change = reader.announce(wholeList: false);
    expect(change.isWholeList, isFalse);
    expect(names(change.changed), ['B renamed']);
    expect(names(change.rooms), ['!a', 'B renamed']);

    expect(reader.announce(wholeList: false).changed, isEmpty);
  });

  test('a room that comes or goes takes the whole list', () {
    final reader = RoomListReader.of('a');
    native.setRooms([_room('!a'), _room('!b')], 'a');
    reader.announce(wholeList: false);

    native.setRooms([_room('!a'), _room('!b'), _room('!c')], 'a');
    expect(reader.announce(wholeList: false).isWholeList, isTrue);

    native.setRooms([_room('!a'), _room('!c')], 'a');
    expect(reader.announce(wholeList: false).isWholeList, isTrue);

    native.setRooms([_room('!a'), _room('!d')], 'a');
    final swapped = reader.announce(wholeList: false);
    expect(swapped.isWholeList, isTrue);
    expect(names(swapped.rooms), ['!a', '!d']);
  });

  test('takes the whole list when Rust says so', () {
    final reader = RoomListReader.of('a');
    native.setRooms([_room('!a')], 'a');
    reader.announce(wholeList: false);

    final change = reader.announce(wholeList: true);

    expect(change.isWholeList, isTrue);
    expect(names(change.rooms), ['!a']);
  });

  test('keeps the accounts apart', () {
    native
      ..setRooms([_room('!a', 'of a')], 'a')
      ..setRooms([_room('!a', 'of b')], 'b');

    expect(names(RoomListReader.of('a').read()!), ['of a']);
    expect(names(RoomListReader.of('b').read()!), ['of b']);
  });

  test('an account Rust does not know has no list', () {
    final reader = RoomListReader.of('nobody');

    expect(reader.read(), isNull);
    expect(reader.announce(wholeList: true).rooms, isEmpty);
  });

  group('a new revision', () {
    final hundred = [
      for (var n = 0; n < 100; n++) _room('!r${n.toString().padLeft(3, '0')}'),
    ];

    test('looks at the rows it changed alone', () {
      final reader = RoomListReader.of('a');
      native.setRooms(hundred, 'a');
      reader.announce(wholeList: false);
      native.roomRowReads = 0;
      native.roomRowDecodes = 0;

      native.setRooms([
        ...hundred.take(50),
        _room('!r050', 'renamed'),
        ...hundred.skip(51),
      ], 'a');
      final change = reader.announce(wholeList: false);

      expect(native.roomRowReads, 1);
      expect(native.roomRowDecodes, 1);
      expect(change.isWholeList, isFalse);
      expect(names(change.changed), ['renamed']);
      expect(names(reader.read()!)[50], 'renamed');
    });

    test('puts a room that came where Rust has it', () {
      final reader = RoomListReader.of('a');
      native.setRooms([_room('!a'), _room('!c'), _room('!e')], 'a');
      reader.read();

      native.setRooms([
        _room('!a'),
        _room('!b'),
        _room('!c'),
        _room('!d'),
      ], 'a');

      expect(names(reader.read()!), ['!a', '!b', '!c', '!d']);
      expect(native.roomRowDecodes, 5);
    });

    test('past what Rust keeps reads every row and decodes the new', () {
      final reader = RoomListReader.of('a');
      native.setRooms(hundred, 'a');
      reader.read();
      native.roomRowDecodes = 0;

      native
        ..forgetRoomListChanges('a')
        ..setRooms([_room('!new'), ...hundred.skip(1)], 'a');
      final change = reader.announce(wholeList: false);

      expect(change.isWholeList, isTrue);
      expect(native.roomRowDecodes, 1);
      expect(names(change.rooms).first, '!new');
      expect(change.rooms, hasLength(100));
    });
  });

  group('the rooms of an account', () {
    Future<void> deliver() => Future<void>.delayed(Duration.zero);

    test('go when Rust no longer knows the account', () async {
      native
        ..setRooms([_room('!a')], 'a')
        ..setRooms([_room('!b')], 'b');
      RoomListReader.of('a').read();
      RoomListReader.of('b').read();

      native
        ..dropRooms('a')
        ..emit('logged_out');
      await deliver();

      expect(RoomListReader.accountsHeld, ['b']);
    });

    test('go when the account has no session any more', () async {
      native.setRooms([_room('!a')], 'a');
      RoomListReader.of('a').read();

      native
        ..endSession('a')
        ..emit('account_switching', {'signedOut': false});
      await deliver();

      expect(RoomListReader.accountsHeld, isEmpty);
    });

    test('stay while the account runs', () async {
      native.setRooms([_room('!a')], 'a');
      RoomListReader.of('a').read();

      native.emit('accounts_changed');
      await deliver();

      expect(RoomListReader.accountsHeld, ['a']);
    });
  });
}
