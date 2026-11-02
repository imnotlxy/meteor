import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';

void main() {
  group('parsing matrix.to links', () {
    test('reads a room alias, plain or percent-encoded', () {
      const expected = MatrixRoomLink('#club:example.org');
      expect(
        MatrixLink.tryParse('https://matrix.to/#/#club:example.org'),
        expected,
      );
      expect(
        MatrixLink.tryParse('https://matrix.to/#/%23club%3Aexample.org'),
        expected,
      );
    });

    test('reads a room ID with its via servers', () {
      expect(
        MatrixLink.tryParse(
          'https://matrix.to/#/!room:example.org?via=example.org&via=other.example',
        ),
        const MatrixRoomLink(
          '!room:example.org',
          via: ['example.org', 'other.example'],
        ),
      );
    });

    test('reads a room ID without a server, as in version 12 rooms', () {
      expect(
        MatrixLink.tryParse('https://matrix.to/#/!AbC-123_xyz?via=a.example'),
        const MatrixRoomLink('!AbC-123_xyz', via: ['a.example']),
      );
    });

    test('reads an event in a room', () {
      expect(
        MatrixLink.tryParse(
          'https://matrix.to/#/%21room%3Aexample.org/%24ev%2Fen+t?via=example.org',
        ),
        const MatrixRoomLink(
          '!room:example.org',
          eventId: r'$ev/en+t',
          via: ['example.org'],
        ),
      );
      expect(
        MatrixLink.tryParse(r'https://matrix.to/#/#club:example.org/$event'),
        const MatrixRoomLink('#club:example.org', eventId: r'$event'),
      );
    });

    test('reads a user', () {
      expect(
        MatrixLink.tryParse('https://matrix.to/#/@bob:example.org'),
        const MatrixUserLink('@bob:example.org'),
      );
      expect(
        MatrixLink.tryParse('http://MATRIX.TO/#/%40bob%3Aexample.org'),
        const MatrixUserLink('@bob:example.org'),
      );
    });

    test('ignores what does not name a room, event or user', () {
      for (final url in [
        'https://matrix.to/',
        'https://matrix.to/#/',
        'https://matrix.to/#/club:example.org',
        'https://matrix.to/#/#club',
        r'https://matrix.to/#/@bob:example.org/$event',
        'https://matrix.to/#/!room:example.org/not-an-event',
        'https://matrix.to/#/%E0%A4%A',
        'https://example.org/#/!room:example.org',
        'not a url',
      ]) {
        expect(MatrixLink.tryParse(url), isNull, reason: url);
      }
    });
  });

  group('parsing matrix: URIs', () {
    test('reads aliases, room IDs, events and users', () {
      expect(
        MatrixLink.tryParse('matrix:r/club:example.org'),
        const MatrixRoomLink('#club:example.org'),
      );
      expect(
        MatrixLink.tryParse(
          'matrix:roomid/room:example.org?via=example.org&action=join',
        ),
        const MatrixRoomLink('!room:example.org', via: ['example.org']),
      );
      expect(
        MatrixLink.tryParse(
          'matrix:roomid/room:example.org/e/event%2Fid?via=a.example&via=b.example',
        ),
        const MatrixRoomLink(
          '!room:example.org',
          eventId: r'$event/id',
          via: ['a.example', 'b.example'],
        ),
      );
      expect(
        MatrixLink.tryParse('matrix:r/club:example.org/e/event'),
        const MatrixRoomLink('#club:example.org', eventId: r'$event'),
      );
      expect(
        MatrixLink.tryParse('matrix:u/bob:example.org?action=chat'),
        const MatrixUserLink('@bob:example.org'),
      );
    });

    test('ignores unknown or incomplete forms', () {
      for (final url in [
        'matrix:',
        'matrix:r/club',
        'matrix:u/bob',
        'matrix:x/room:example.org',
        'matrix:roomid/room:example.org/x/event',
        'matrix:roomid/room:example.org/e',
        'matrix:u/bob:example.org/e/event',
      ]) {
        expect(MatrixLink.tryParse(url), isNull, reason: url);
      }
    });
    test('ignores an authority and the case of the type letters', () {
      expect(
        MatrixLink.tryParse('matrix://example.org/r/club:example.org'),
        const MatrixRoomLink('#club:example.org'),
      );
      expect(
        MatrixLink.tryParse('matrix://example.org/u/bob:example.org'),
        const MatrixUserLink('@bob:example.org'),
      );
      expect(
        MatrixLink.tryParse('matrix:R/Club:Example.org'),
        const MatrixRoomLink('#Club:Example.org'),
      );
      expect(
        MatrixLink.tryParse('matrix:RoomID/Room:example.org/E/EvEnt?via=a.org'),
        const MatrixRoomLink(
          '!Room:example.org',
          eventId: r'$EvEnt',
          via: ['a.org'],
        ),
      );
    });
  });

  group('validating identifiers', () {
    test('rejects empty parts, control characters and overlong IDs', () {
      final longServer = '${'a' * 250}.org';
      for (final url in [
        'matrix:roomid/room/e/',
        'matrix:roomid/',
        'matrix:roomid/:example.org',
        'matrix:roomid/room:',
        'matrix:r/:example.org',
        'matrix:u/bob:',
        'matrix:u/%00bob:example.org',
        'matrix:/r/club:example.org',
        'https://matrix.to/#/@bob:',
        'https://matrix.to/#/@:example.org',
        'https://matrix.to/#/%40bob%00%3Aexample.org',
        'https://matrix.to/#/%40bob%3Aexample.org%7F',
        'https://matrix.to/#/!room%0A:example.org',
        'https://matrix.to/#/!room:example.org/%24',
        'https://matrix.to/#/!room:example.org/%24ev%09',
        'https://matrix.to/#/@bob:$longServer',
        'matrix:r/club:$longServer',
      ]) {
        expect(MatrixLink.tryParse(url), isNull, reason: url);
      }
    });

    test('accepts IDs of exactly 255 bytes', () {
      final server = '${'a' * (255 - '@bob:.org'.length)}.org';
      expect(
        MatrixLink.tryParse('https://matrix.to/#/@bob:$server'),
        MatrixUserLink('@bob:$server'),
      );
    });
  });

  group('building links', () {
    const withAlias = RoomPermalinkTarget(
      roomId: '!room:example.org',
      alias: '#club:example.org',
      via: ['example.org', 'other.example'],
    );
    const withoutAlias = RoomPermalinkTarget(
      roomId: '!room:example.org',
      via: ['example.org', 'other.example'],
    );

    test('links a room by its alias when it has one', () {
      expect(
        MatrixRoomLink.toRoom(withAlias).toMatrixToUrl(),
        'https://matrix.to/#/%23club%3Aexample.org',
      );
    });

    test('links a room without an alias by ID and via servers', () {
      expect(
        MatrixRoomLink.toRoom(withoutAlias).toMatrixToUrl(),
        'https://matrix.to/#/!room%3Aexample.org?via=example.org&via=other.example',
      );
    });

    test('links an event by room ID even when the room has an alias', () {
      expect(
        MatrixRoomLink.toEvent(withAlias, r'$ev/en+t').toMatrixToUrl(),
        'https://matrix.to/#/!room%3Aexample.org/%24ev%2Fen%2Bt'
        '?via=example.org&via=other.example',
      );
    });

    test('reads back what it builds', () {
      for (final link in [
        MatrixRoomLink.toRoom(withAlias),
        MatrixRoomLink.toRoom(withoutAlias),
        MatrixRoomLink.toEvent(withoutAlias, r'$a+b/c=d'),
      ]) {
        expect(MatrixLink.tryParse(link.toMatrixToUrl()), link);
      }
    });
  });
}
