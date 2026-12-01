import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/services/native/hub.dart';

void main() {
  test('decodes a failed sync with its cause and next attempt', () {
    final status = SyncStatus.fromJson({
      'state': 'connecting',
      'errorCode': 'network',
      'errorDetails':
          'error sending request: Connection refused (os error 111)',
      'retryAtMillis': 1767225600000,
    });

    expect(status.state, SyncState.connecting);
    expect(status.errorCode, HubErrorCode.network);
    expect(
      status.errorDetails,
      'error sending request: Connection refused (os error 111)',
    );
    expect(status.retryAt, DateTime.fromMillisecondsSinceEpoch(1767225600000));
    expect(status.persistent, isFalse);
  });

  test('decodes an error that retrying cannot fix', () {
    final status = SyncStatus.fromJson({
      'state': 'connecting',
      'errorCode': 'unsupported',
      'errorDetails': 'No sliding sync',
      'retryAtMillis': null,
      'persistent': true,
    });

    expect(status.errorCode, HubErrorCode.unsupported);
    expect(status.persistent, isTrue);
    expect(status.retryAt, isNull);
  });

  test('decodes a healthy sync without error fields', () {
    final status = SyncStatus.fromJson({
      'state': 'idle',
      'errorCode': null,
      'errorDetails': null,
      'retryAtMillis': null,
      'persistent': false,
    });

    expect(status, const SyncStatus(state: SyncState.idle));
  });

  test('reads anything but true as an error that retrying may fix', () {
    for (final persistent in <Object?>[null, false, 1, 'true']) {
      final status = SyncStatus.fromJson({
        'state': 'connecting',
        'persistent': persistent,
      });

      expect(status.persistent, isFalse, reason: '$persistent');
    }
    expect(SyncStatus.fromJson({'state': 'connecting'}).persistent, isFalse);
  });
}
