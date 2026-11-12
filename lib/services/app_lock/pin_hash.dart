import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

/// What the app lock's PIN is checked against: never the PIN itself, but a
/// salted PBKDF2-HMAC-SHA256 of it, slow enough that reading the file does
/// not give the PIN away at a glance.
///
/// A four digit PIN has ten thousand values, so no hash keeps it from someone
/// who can read the file and is willing to wait. The lock guards the app's
/// screen; what guards the files is the device's own encryption.
class PinHash {
  const PinHash({
    required this.salt,
    required this.iterations,
    required this.hash,
  });

  /// One that no PIN matches, for a record that could not be read: the lock
  /// stays shut and leaves "Forgot PIN" as the way out.
  static final unmatchable = PinHash(
    salt: Uint8List(0),
    iterations: 1,
    hash: Uint8List(0),
  );

  /// A fraction of a second on a phone, which entering a PIN can take.
  static const defaultIterations = 100000;

  final Uint8List salt;
  final int iterations;
  final Uint8List hash;

  /// Hashes [pin] with [salt], off the UI thread.
  static Future<PinHash> of(
    String pin, {
    required Uint8List salt,
    int iterations = defaultIterations,
  }) async {
    final hash = await _deriveOffUiThread((pin, salt, iterations));
    return PinHash(salt: salt, iterations: iterations, hash: hash);
  }

  Future<bool> matches(String pin) async {
    if (hash.length != sha256.blockSize ~/ 2) {
      return false;
    }
    final candidate = await _deriveOffUiThread((pin, salt, iterations));
    var difference = 0;
    for (var i = 0; i < hash.length; i++) {
      difference |= hash[i] ^ candidate[i];
    }
    return difference == 0;
  }
}

/// Below this many rounds starting an isolate takes longer than the hash.
const _roundsWorthAnIsolate = 1000;

Future<Uint8List> _deriveOffUiThread((String, Uint8List, int) job) async =>
    job.$3 < _roundsWorthAnIsolate ? _derive(job) : compute(_derive, job);

Uint8List _derive((String, Uint8List, int) job) =>
    pbkdf2HmacSha256(utf8.encode(job.$1), job.$2, job.$3);

/// The first 32 bytes PBKDF2 (RFC 8018) gives with HMAC-SHA256, which is one
/// block and all a PIN hash needs.
Uint8List pbkdf2HmacSha256(List<int> password, List<int> salt, int iterations) {
  final hmac = Hmac(sha256, password);
  var block = hmac.convert([...salt, 0, 0, 0, 1]).bytes;
  final derived = Uint8List.fromList(block);
  for (var round = 1; round < iterations; round++) {
    block = hmac.convert(block).bytes;
    for (var i = 0; i < derived.length; i++) {
      derived[i] ^= block[i];
    }
  }
  return derived;
}
