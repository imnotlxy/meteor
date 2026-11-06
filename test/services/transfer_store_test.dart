import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/transfers.dart';

import '../support/fake_native.dart';

/// Lists one transfer once the test completes [answer].
class _TransfersNative extends MeteorNative {
  _TransfersNative() : super.forTesting();

  final answer = Completer<void>();

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    await answer.future;
    return NativeCommandResult(
      ok: true,
      error: null,
      json: jsonEncode([
        {
          'id': 'download:1',
          'direction': 'download',
          'roomId': '!room:localhost',
          'transactionId': null,
          'mediaSource': 'mxc://localhost/file',
          'fileName': 'file.pdf',
          'phase': 'downloading',
          'transferredBytes': 1,
          'totalBytes': 2,
          'failure': null,
          'errorMessage': null,
          'retriesAutomatically': false,
          'canCancel': true,
          'canRetry': false,
        },
      ]),
      bytes: null,
    );
  }
}

void main() {
  tearDown(() => MeteorNative.instanceForTesting = null);

  test('a listing answered after logout leaves the store empty', () async {
    final native = _TransfersNative();
    MeteorNative.instanceForTesting = native;
    final store = TransferStore.forTesting();

    final reloading = store.reload();
    AccountSession.end();
    store.clear();
    native.answer.complete();
    await reloading;

    expect(store.transfers, isEmpty);
  });

  test('a listing answered in the same session is applied', () async {
    final native = _TransfersNative()..answer.complete();
    MeteorNative.instanceForTesting = native;
    final store = TransferStore.forTesting();

    await store.reload();

    expect(store.transfers.single.id, 'download:1');
  });

  group('the account in front starting', () {
    late FakeNative native;
    late TransferStore store;

    Map<String, Object?> transfer(String id, String phase) => {
      'id': id,
      'direction': 'download',
      'roomId': '!room:localhost',
      'transactionId': null,
      'mediaSource': 'mxc://localhost/$id',
      'fileName': '$id.pdf',
      'phase': phase,
      'transferredBytes': 1,
      'totalBytes': 2,
      'failure': null,
      'errorMessage': null,
      'retriesAutomatically': false,
      'canCancel': false,
      'canRetry': false,
    };

    /// As `resetAccountScopedCaches` does when Rust announces a switch.
    void leaveAccount() {
      AccountSession.end();
      store.clear();
    }

    setUp(() async {
      native = FakeNative(responses: {'transfer_list': <Object?>[]});
      MeteorNative.instanceForTesting = native;
      store = TransferStore.forTesting()..start();
      await pumpEventQueue();
    });

    tearDown(() => store.dispose());

    test(
      'going to another account and back brings its transfers back',
      () async {
        final ofA = [
          transfer('failed', 'failed'),
          transfer('done', 'completed'),
        ];
        native.responses['transfer_list'] = ofA;
        native.emit('session_restored', true);
        await pumpEventQueue();
        expect(store.transfers, hasLength(2));

        leaveAccount();
        native
          ..responses['transfer_list'] = <Object?>[]
          ..emit('session_restored', true);
        await pumpEventQueue();
        expect(store.transfers, isEmpty);

        leaveAccount();
        native
          ..responses['transfer_list'] = ofA
          ..emit('session_restored', true);
        await pumpEventQueue();

        expect(store.byId('failed')?.phase, TransferPhase.failed);
        expect(store.byId('done')?.phase, TransferPhase.completed);
      },
    );

    test('a hot restart finds what kept running in Rust', () async {
      native
        ..responses['transfer_list'] = [transfer('done', 'completed')]
        ..emit('session_restored', true);
      await pumpEventQueue();

      expect(store.byId('done')?.phase, TransferPhase.completed);
    });

    test('no account starting lists nothing', () async {
      final before = native.argsOf('transfer_list').length;

      native.emit('session_restored', false);
      await pumpEventQueue();

      expect(native.argsOf('transfer_list'), hasLength(before));
    });

    group('with a listing on its way', () {
      late Completer<void> answer;

      setUp(() async {
        answer = Completer<void>();
        native
          ..gates['transfer_list'] = answer
          ..responses['transfer_list'] = [transfer('t', 'downloading')]
          ..emit('session_restored', true);
        await pumpEventQueue();
      });

      test('a newer update is not undone', () async {
        native.emit('transfer_updated', transfer('t', 'completed'));
        await pumpEventQueue();
        answer.complete();
        await pumpEventQueue();

        expect(store.byId('t')?.phase, TransferPhase.completed);
      });

      test('a transfer dismissed meanwhile stays gone', () async {
        native.emit('transfer_removed', 't');
        await pumpEventQueue();
        answer.complete();
        await pumpEventQueue();

        expect(store.byId('t'), isNull);
      });
    });
  });
}
