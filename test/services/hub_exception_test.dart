import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

void main() {
  group('HubException.fromResult', () {
    test('reads the error code and keeps the raw message as details', () {
      final error = HubException.fromResult(
        'pin_message',
        const NativeCommandResult(
          ok: false,
          error: 'Failed to pin message: error sending request',
          json: null,
          bytes: null,
          errorCode: 'network',
        ),
      );

      expect(error.code, HubErrorCode.network);
      expect(error.details, 'Failed to pin message: error sending request');
    });

    test('treats results without an error code as unknown', () {
      final error = HubException.fromResult(
        'pin_message',
        const NativeCommandResult(
          ok: false,
          error: 'Room not found',
          json: null,
          bytes: null,
        ),
      );

      expect(error.code, HubErrorCode.unknown);
      expect(error.details, 'Room not found');
    });

    test('names the command when Rust sent no message', () {
      final error = HubException.fromResult(
        'pin_message',
        const NativeCommandResult(
          ok: false,
          error: null,
          json: null,
          bytes: null,
          errorCode: 'rateLimited',
        ),
      );

      expect(error.code, HubErrorCode.rateLimited);
      expect(error.details, 'Command pin_message failed');
    });
  });

  test('HubErrorCode.fromWire maps unknown names to unknown', () {
    expect(HubErrorCode.fromWire('notFound'), HubErrorCode.notFound);
    expect(HubErrorCode.fromWire('tooLarge'), HubErrorCode.tooLarge);
    expect(HubErrorCode.fromWire('somethingNew'), HubErrorCode.unknown);
    expect(HubErrorCode.fromWire(null), HubErrorCode.unknown);
  });

  group('RoomKeyDownload.fromJson', () {
    test('parses a categorized failure', () {
      final result = RoomKeyDownload.fromJson({
        'roomId': '!room',
        'status': 'failed',
        'errorCode': 'timeout',
        'details': 'request timed out',
      });

      expect(result.roomId, '!room');
      expect(result.status, RoomKeyDownloadStatus.failed);
      expect(result.errorCode, HubErrorCode.timeout);
      expect(result.details, 'request timed out');
      expect(result.isComplete, isFalse);
    });

    test('parses a completed download without error fields', () {
      final result = RoomKeyDownload.fromJson({
        'roomId': '!room',
        'status': 'complete',
        'errorCode': null,
        'details': null,
      });

      expect(result.isComplete, isTrue);
      expect(result.errorCode, isNull);
      expect(result.details, isNull);
    });

    test('treats an unrecognized status as a failure', () {
      final result = RoomKeyDownload.fromJson({
        'roomId': '!room',
        'status': 'somethingNew',
      });

      expect(result.status, RoomKeyDownloadStatus.failed);
    });
  });
}
