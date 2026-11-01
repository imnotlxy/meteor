import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/pages/devices_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();
  final List<String> verificationRequests = [];

  /// Holds back the answer to the verification request. Made when it is
  /// sent, inside the test's zone, so pumping runs what awaits it.
  Completer<void>? requestSent;

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    switch (name) {
      case 'list_devices':
        return _ok([
          _device('CURRENT', isCurrentDevice: true),
          _device('OTHER', isCurrentDevice: false),
        ]);
      case 'start_sas_verification':
        verificationRequests.add(args['deviceId'] as String);
        await (requestSent = Completer()).future;
        return _ok(r'$flow');
      default:
        return const NativeCommandResult(
          ok: false,
          error: 'not faked',
          json: null,
          bytes: null,
        );
    }
  }
}

Map<String, Object?> _device(
  String deviceId, {
  required bool isCurrentDevice,
}) => {
  'deviceId': deviceId,
  'displayName': deviceId,
  'lastSeenIp': null,
  'lastSeenTs': null,
  'isCurrentDevice': isCurrentDevice,
  'hasEncryptionKeys': true,
  'isVerified': false,
  'isCrossSigned': false,
};

NativeCommandResult _ok(Object? value) => NativeCommandResult(
  ok: true,
  error: null,
  json: jsonEncode(value),
  bytes: null,
);

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('verifying a device sends one request however often it is '
      'tapped', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const DevicesPage(),
      ),
    );
    await tester.pumpAndSettle();

    final verify = find.widgetWithText(FilledButton, 'Verify');
    final onVerify = tester.widget<FilledButton>(verify).onPressed;
    onVerify?.call();
    onVerify?.call();
    await tester.pump();

    expect(native.verificationRequests, ['OTHER']);
    expect(verify, findsNothing);

    native.requestSent?.complete();
    await tester.pumpAndSettle();
    expect(verify, findsOneWidget);
  });
}
