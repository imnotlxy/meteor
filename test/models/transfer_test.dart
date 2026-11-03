import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/transfer.dart';

Map<String, Object?> transferJson({
  String phase = 'downloading',
  int transferred = 0,
  int? total,
  String? failure,
}) => {
  'id': 'download:1',
  'direction': 'download',
  'roomId': '!room:localhost',
  'transactionId': null,
  'mediaSource': 'mxc://localhost/file',
  'fileName': 'report.pdf',
  'phase': phase,
  'transferredBytes': transferred,
  'totalBytes': total,
  'failure': failure,
  'errorMessage': null,
  'retriesAutomatically': false,
  'canCancel': true,
  'canRetry': false,
};

void main() {
  test('decodes the transfer data Rust sends', () {
    final transfer = Transfer.fromJson(
      transferJson(transferred: 512, total: 2048),
    );

    expect(transfer.id, 'download:1');
    expect(transfer.direction, TransferDirection.download);
    expect(transfer.phase, TransferPhase.downloading);
    expect(transfer.mediaSource, 'mxc://localhost/file');
    expect(transfer.transferredBytes, 512);
    expect(transfer.totalBytes, 2048);
    expect(transfer.fraction, 0.25);
    expect(transfer.isActive, isTrue);
    expect(transfer.canCancel, isTrue);
  });

  test('has no fraction when the size is unknown', () {
    expect(Transfer.fromJson(transferJson(transferred: 512)).fraction, isNull);
    expect(
      Transfer.fromJson(transferJson(transferred: 512, total: 0)).fraction,
      isNull,
    );
  });

  test('has no fraction in phases that report nothing', () {
    for (final phase in ['preparing', 'encrypting', 'sending', 'completed']) {
      expect(
        Transfer.fromJson(
          transferJson(phase: phase, transferred: 10, total: 10),
        ).fraction,
        isNull,
        reason: phase,
      );
    }
  });

  test('only completed, failed and cancelled transfers are inactive', () {
    final inactive = {
      TransferPhase.completed,
      TransferPhase.failed,
      TransferPhase.cancelled,
    };
    for (final phase in TransferPhase.values) {
      expect(phase.isActive, !inactive.contains(phase), reason: phase.name);
    }
  });

  test('a request the server does not support or accept keeps its failure', () {
    for (final failure in [
      TransferFailure.unsupported,
      TransferFailure.invalid,
    ]) {
      final transfer = Transfer.fromJson(
        transferJson(phase: 'failed', failure: failure.name),
      );
      expect(transfer.failure, failure);
    }
  });

  test('a failure this build does not know reads as unknown', () {
    final transfer = Transfer.fromJson(
      transferJson(phase: 'failed', failure: 'somethingNew'),
    );

    expect(transfer.failure, TransferFailure.unknown);
  });

  test('a failed upload is neither finished nor, unless retried by the send '
      'queue, pending', () {
    Transfer upload(String phase, {bool retries = false}) => Transfer.fromJson({
      ...transferJson(phase: phase),
      'direction': 'upload',
      'retriesAutomatically': retries,
    });

    expect(upload('failed').isFinished, isFalse);
    expect(upload('failed').isPending, isFalse);
    expect(upload('failed', retries: true).isPending, isTrue);
    expect(upload('completed').isFinished, isTrue);
    expect(upload('cancelled').isFinished, isTrue);
    expect(Transfer.fromJson(transferJson(phase: 'failed')).isFinished, isTrue);
    expect(upload('uploading').isPending, isTrue);
  });
}
