import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/verification.dart';

VerificationCancellation _cancellation({
  required String code,
  bool cancelledByUs = false,
  bool isSelfVerification = false,
  String reason = 'The SAS did not match.',
}) {
  return VerificationCancellation.fromJson({
    'userId': '@bob:example.org',
    'flowId': r'$request',
    'isSelfVerification': isSelfVerification,
    'cancelledByUs': cancelledByUs,
    'code': code,
    'reason': reason,
  });
}

void main() {
  group('VerificationCancellation', () {
    test('names the other user when they reported mismatching emoji', () {
      final cancellation = _cancellation(code: 'mismatchedSas');

      expect(cancellation.code, VerificationCancelCode.mismatchedSas);
      expect(cancellation.title, 'Verification cancelled');
      expect(
        cancellation.description,
        startsWith("@bob:example.org reported that the emoji didn't match."),
      );
      expect(cancellation.isWorthReporting, isTrue);
    });

    test('tells us that we reported mismatching emoji', () {
      final cancellation = _cancellation(
        code: 'mismatchedSas',
        cancelledByUs: true,
      );

      expect(
        cancellation.description,
        startsWith("You reported that the emoji didn't match."),
      );
      expect(cancellation.isWorthReporting, isTrue);
    });

    test('refers to our own other device in self-verification', () {
      final cancellation = _cancellation(
        code: 'user',
        isSelfVerification: true,
      );

      expect(
        cancellation.description,
        'Your other device cancelled the verification.',
      );
    });

    test('does not report our own plain cancel or answers elsewhere', () {
      expect(
        _cancellation(code: 'user', cancelledByUs: true).isWorthReporting,
        isFalse,
      );
      expect(_cancellation(code: 'accepted').isWorthReporting, isFalse);
      expect(_cancellation(code: 'timeout').isWorthReporting, isTrue);
    });

    test('shows local failures with their error message', () {
      final cancellation = _cancellation(
        code: 'failed',
        cancelledByUs: true,
        reason: 'The other device does not support emoji verification',
      );

      expect(cancellation.title, 'Verification failed');
      expect(
        cancellation.description,
        'The other device does not support emoji verification',
      );
    });
  });

  test('VerificationStatus keeps every pending request', () {
    final status = VerificationStatus.fromJson({
      'ownDeviceStatus': 'verified',
      'recoveryState': 'enabled',
      'devices': <Object?>[],
      'pendingSasRequests': [
        {
          'userId': '@bob:example.org',
          'deviceId': 'BOB',
          'flowId': r'$one',
          'weStarted': false,
        },
        {
          'userId': '@carol:example.org',
          'deviceId': 'CAROL',
          'flowId': r'$two',
          'weStarted': false,
        },
      ],
      'activeSas': null,
      'error': null,
    });

    expect(status.pendingSasRequests.map((request) => request.flowId), [
      r'$one',
      r'$two',
    ]);
  });
}
