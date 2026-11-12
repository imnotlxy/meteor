import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_lock/pin_hash.dart';

String _hex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

void main() {
  group('pbkdf2HmacSha256', () {
    // The first 32 bytes of the widely published PBKDF2-HMAC-SHA256 vectors
    // for the password "password" and the salt "salt".
    const vectors = {
      1: '120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b',
      2: 'ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43',
      4096: 'c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a',
    };

    for (final MapEntry(key: iterations, value: expected) in vectors.entries) {
      test('matches the published vector for $iterations iterations', () {
        final derived = pbkdf2HmacSha256(
          utf8.encode('password'),
          utf8.encode('salt'),
          iterations,
        );

        expect(_hex(derived), expected);
      });
    }
  });

  group('PinHash', () {
    final salt = Uint8List.fromList(List.generate(16, (index) => index));

    test('matches only the PIN it was made of', () async {
      final hash = await PinHash.of('2580', salt: salt, iterations: 10);

      expect(await hash.matches('2580'), isTrue);
      expect(await hash.matches('2581'), isFalse);
      expect(await hash.matches(''), isFalse);
    });

    test('tells apart a hash that differs in any one byte', () async {
      final hash = await PinHash.of('2580', salt: salt, iterations: 10);

      for (var index = 0; index < hash.hash.length; index++) {
        final altered = Uint8List.fromList(hash.hash)..[index] ^= 1;
        final other = PinHash(salt: salt, iterations: 10, hash: altered);
        expect(await other.matches('2580'), isFalse, reason: 'byte $index');
      }
    });

    test('depends on the salt', () async {
      final other = Uint8List.fromList(List.filled(16, 7));

      final first = await PinHash.of('2580', salt: salt, iterations: 10);
      final second = await PinHash.of('2580', salt: other, iterations: 10);

      expect(first.hash, isNot(second.hash));
    });

    test('the unmatchable hash matches nothing', () async {
      expect(await PinHash.unmatchable.matches(''), isFalse);
      expect(await PinHash.unmatchable.matches('0000'), isFalse);
    });
  });
}
