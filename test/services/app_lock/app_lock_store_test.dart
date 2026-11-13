import 'dart:async';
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
    signOutPending: true,
  );

  Future<void> write(AppLockRecord record) =>
      store.transaction((transaction) => transaction.write(record));

  Future<void> delete() =>
      store.transaction((transaction) => transaction.delete());

  test('there is no record while the lock is off', () async {
    expect(await store.read(), isNull);
  });

  test('a record comes back as it was written', () async {
    await write(await record());

    final read = (await store.read())!;
    expect(read.failedAttempts, 2);
    expect(read.biometrics, isTrue);
    expect(read.signOutPending, isTrue);
    expect(await read.pin.matches('2580'), isTrue);
    expect(await read.pin.matches('2581'), isFalse);
  });

  test('the file does not hold the PIN', () async {
    await write(await record());

    expect(file.readAsStringSync(), isNot(contains('2580')));
  });

  test('deleting turns the lock off, also when it is off already', () async {
    await write(await record());
    await delete();
    await delete();

    expect(await store.read(), isNull);
  });

  group('a transaction', () {
    test('sees what it wrote and what the one before wrote', () async {
      final first = await record();
      await store.transaction((transaction) async {
        expect(transaction.record, isNull);
        await transaction.write(first);
        expect(transaction.record, same(first));
      });

      await AppLockStore(dataDir).transaction((transaction) async {
        expect(transaction.record!.failedAttempts, 2);
        await transaction.delete();
        expect(transaction.record, isNull);
      });
    });

    test('waits for the one before, also from another store', () async {
      await write((await record()).copyWith(failedAttempts: 0));
      Future<void> count(AppLockStore store) =>
          store.transaction((transaction) async {
            final read = transaction.record!;
            await transaction.write(
              read.copyWith(failedAttempts: read.failedAttempts + 1),
            );
          });

      await Future.wait([
        for (var i = 0; i < 8; i++)
          count(i.isEven ? store : AppLockStore(dataDir)),
      ]);

      expect((await store.read())!.failedAttempts, 8);
    });

    test('keeps other processes out until it ends', () async {
      final entered = Completer<void>();
      final leave = Completer<void>();
      final running = store.transaction((transaction) async {
        entered.complete();
        await leave.future;
      });
      await entered.future;

      final during = await canAnotherProcessLock(dataDir);
      leave.complete();
      await running;
      final after = await canAnotherProcessLock(dataDir);

      expect(during, isFalse);
      expect(after, isTrue);
    });

    test('waits for another process to let go of the lock', () async {
      final holder = await OtherProcessLock.take(dataDir);
      addTearDown(holder.release);
      var entered = false;
      final running = store.transaction((_) async => entered = true);

      await holder.stillHolds();
      final enteredWhileHeld = entered;
      await holder.release();
      await running;

      expect(enteredWhileHeld, isFalse);
      expect(entered, isTrue);
    });

    test('that fails lets the next one in', () async {
      await expectLater(
        store.transaction<void>((_) async => throw StateError('failed')),
        throwsStateError,
      );

      await write(await record());
      expect(await canAnotherProcessLock(dataDir), isTrue);
    });

    test('cannot begin where the lock cannot be taken', () async {
      Directory('$dataDir/${AppLockStore.lockFileName}').createSync();

      await expectLater(
        write(await record()),
        throwsA(isA<FileSystemException>()),
      );
      expect(await store.read(), isNull);
    });
  });

  test('a test store settles after what its last one went on with', () async {
    final settling = SettlingAppLockStore(dataDir);
    final release = Completer<void>();
    var followUpDone = false;
    unawaited(
      settling.transaction((_) => release.future).then((_) async {
        // As the sign-out does, which waits for the accounts in between.
        await null;
        await settling.transaction((_) async {});
        followUpDone = true;
      }),
    );

    final settled = settling.settled();
    release.complete();
    await settled;

    expect(followUpDone, isTrue);
  });

  for (final (name, contents) in [
    ('not JSON', 'nonsense'),
    ('empty', ''),
    ('another version', '{"version": 2}'),
    ('a hash that is not base64', _json(hash: '***')),
    ('no rounds', _json(iterations: 0)),
    ('a negative count', _json(failedAttempts: -1)),
    ('nothing on whether a sign-out is owed', _json(signOutPending: null)),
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
  bool? signOutPending = false,
}) => jsonEncode({
  'version': 1,
  'salt': 'AAAA',
  'iterations': iterations,
  'hash': hash,
  'failedAttempts': failedAttempts,
  'biometrics': false,
  'signOutPending': ?signOutPending,
});
