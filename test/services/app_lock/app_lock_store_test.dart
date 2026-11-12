import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_lock/app_lock_store.dart';
import 'package:meteor/services/app_lock/pin_hash.dart';

import '../../support/fake_app_lock.dart';

void main() {
  late String dataDir;
  late AppLockStore store;
  late File file;

  setUp(() {
    dataDir = createAppLockDir();
    store = AppLockStore(dataDir);
    file = File('$dataDir/${AppLockStore.fileName}');
  });

  Future<AppLockRecord> record() async => AppLockRecord(
    pin: await PinHash.of(
      '2580',
      salt: Uint8List.fromList([1, 2, 3]),
      iterations: testPinIterations,
    ),
    failedAttempts: 2,
    biometrics: true,
  );

  test('there is no record while the lock is off', () async {
    expect(await store.read(), isNull);
  });

  test('a record comes back as it was written', () async {
    await store.write(await record());

    final read = (await store.read())!;
    expect(read.failedAttempts, 2);
    expect(read.biometrics, isTrue);
    expect(await read.pin.matches('2580'), isTrue);
    expect(await read.pin.matches('2581'), isFalse);
  });

  test('the file does not hold the PIN', () async {
    await store.write(await record());

    expect(file.readAsStringSync(), isNot(contains('2580')));
  });

  test('deleting turns the lock off, also when it is off already', () async {
    await store.write(await record());
    await store.delete();
    await store.delete();

    expect(await store.read(), isNull);
  });

  for (final (name, contents) in [
    ('not JSON', 'nonsense'),
    ('empty', ''),
    ('another version', '{"version": 2}'),
    ('a hash that is not base64', _json(hash: '***')),
    ('no rounds', _json(iterations: 0)),
    ('a negative count', _json(failedAttempts: -1)),
  ]) {
    test('a file with $name keeps the app locked', () async {
      file.writeAsStringSync(contents);

      final read = await store.read();
      expect(read, isNotNull);
      for (final pin in ['', '0000', '2580']) {
        expect(await read!.pin.matches(pin), isFalse);
      }
    });
  }
}

String _json({
  String hash = 'AAAA',
  int iterations = 2,
  int failedAttempts = 0,
}) => jsonEncode({
  'version': 1,
  'salt': 'AAAA',
  'iterations': iterations,
  'hash': hash,
  'failedAttempts': failedAttempts,
  'biometrics': false,
});
