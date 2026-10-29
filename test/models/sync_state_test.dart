import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/sync_state.dart';

void main() {
  test('decodes a failed sync with its cause and next attempt', () {
    final status = SyncStatus.fromJson({
      'state': 'connecting',
      'error': 'Connection refused (os error 111)',
      'errorDetails':
          'error sending request: Connection refused (os error 111)',
      'retryAtMillis': 1767225600000,
    });

    expect(status.state, SyncState.connecting);
    expect(status.error, 'Connection refused (os error 111)');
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
      'error': 'No sliding sync',
      'errorDetails': 'No sliding sync',
      'retryAtMillis': null,
      'persistent': true,
    });

    expect(status.persistent, isTrue);
    expect(status.retryAt, isNull);
  });

  test('decodes a healthy sync without error fields', () {
    final status = SyncStatus.fromJson({
      'state': 'idle',
      'error': null,
      'errorDetails': null,
      'retryAtMillis': null,
      'persistent': false,
    });

    expect(status, const SyncStatus(state: SyncState.idle));
  });
}
