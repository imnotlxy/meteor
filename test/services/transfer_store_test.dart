import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/transfers.dart';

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
}
