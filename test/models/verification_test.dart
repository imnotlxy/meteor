import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/verification.dart';

final l10n = lookupAppLocalizations(const Locale('en'));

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
      expect(cancellation.title(l10n), 'Verification cancelled');
      expect(
        cancellation.description(l10n),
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
        cancellation.description(l10n),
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
        cancellation.description(l10n),
        'Your other device cancelled the verification.',
      );
      expect(
        cancellation.description(lookupAppLocalizations(const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'))),
        '你的另一台设备取消了验证。',
      );
    });

    test('localizes the other party with natural spacing', () {
      final zh = lookupAppLocalizations(const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'));

      expect(
        _cancellation(code: 'user').description(zh),
        '@bob:example.org 取消了验证。',
      );
      expect(
        _cancellation(code: 'unknownMethod').description(l10n),
        "@bob:example.org's app does not support emoji verification.",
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

      expect(cancellation.title(l10n), 'Verification failed');
      expect(
        cancellation.description(l10n),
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
