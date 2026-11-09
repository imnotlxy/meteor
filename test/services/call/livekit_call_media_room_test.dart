import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:meteor/services/call/call_media_room.dart';
import 'package:meteor/services/call/livekit_call_media_room.dart';

ConnectException refused(int status) => ConnectException(
  'refused',
  reason: ConnectionErrorReason.NotAllowed,
  statusCode: status,
);

void main() {
  test('a token the SFU refuses is told apart from an SFU another token may '
      'get through to', () {
    for (final status in [400, 401, 403]) {
      expect(sfuConnectFailure(refused(status)), isA<CallSfuRefused>());
    }
    final mayGetThrough = <Exception>[
      // A room the restarted SFU forgot, which the next token makes again.
      refused(404),
      refused(408),
      refused(429),
      refused(500),
      refused(503),
      ConnectException('timeout', reason: ConnectionErrorReason.Timeout),
      MediaConnectException(),
      const FormatException('socket'),
    ];
    for (final error in mayGetThrough) {
      final failure = sfuConnectFailure(error);
      expect(failure, isA<CallSfuException>());
      expect(failure, isNot(isA<CallSfuRefused>()), reason: '$error');
    }
  });
}
