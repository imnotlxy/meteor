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

  List<Map<String, Object?>> devices = [
    _device('CURRENT', isCurrentDevice: true),
    _device('OTHER', isCurrentDevice: false),
  ];

  /// Holds back the answers to the next device list queries in order, each
  /// with the devices as they were when it was queried.
  final listAnswers = <Completer<void>>[];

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
        final answer = _ok(devices);
        if (listAnswers.isNotEmpty) {
          await listAnswers.removeAt(0).future;
        }
        return answer;
      case 'delete_device':
        return _ok({'kind': 'passwordRequired'});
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
  String? displayName,
  String? lastSeenIp,
  int? lastSeenTs,
}) => {
  'deviceId': deviceId,
  'displayName': displayName ?? deviceId,
  'lastSeenIp': lastSeenIp,
  'lastSeenTs': lastSeenTs,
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

  testWidgets('each device shows its ID once, when it was last active and '
      'from which IP', (tester) async {
    final now = DateTime.now();
    native.devices = [
      _device(
        'CURRENT',
        isCurrentDevice: true,
        displayName: 'Meteor (Linux)',
        lastSeenIp: '10.0.0.1',
      ),
      {
        ..._device(
          'UNNAMED',
          isCurrentDevice: false,
          lastSeenIp: '203.0.113.7',
          lastSeenTs: now
              .subtract(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
        ),
        'displayName': null,
      },
    ];
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const DevicesPage(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Meteor (Linux)'), findsOneWidget);
    expect(find.text('CURRENT'), findsOneWidget);
    expect(find.text('Active now · IP 10.0.0.1'), findsOneWidget);
    expect(find.text('UNNAMED'), findsOneWidget);
    expect(find.text('Active 5 min ago · IP 203.0.113.7'), findsOneWidget);
  });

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

  Future<void> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const DevicesPage(),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> chooseOtherDeviceAction(
    WidgetTester tester,
    String label,
  ) async {
    await tester.tap(find.byTooltip('Device options').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  testWidgets('the rename dialog closes cleanly after typing', (tester) async {
    await pumpPage(tester);
    await chooseOtherDeviceAction(tester, 'Rename');

    await tester.enterText(find.byType(TextField), 'Laptop');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('the password prompt closes cleanly after typing', (
    tester,
  ) async {
    await pumpPage(tester);
    await chooseOtherDeviceAction(tester, 'Log out');
    await tester.tap(find.widgetWithText(TextButton, 'Log out'));
    // The device shows a spinner while its log out runs, so it never settles.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    await tester.enterText(find.byType(TextField), 'secret');
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('an older device list answering last does not bring back a '
      'logged-out device', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const DevicesPage(),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('OTHER'), findsOneWidget);

    final older = Completer<void>();
    final newer = Completer<void>();
    native.listAnswers.addAll([older, newer]);
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pump();
    native.devices = [_device('CURRENT', isCurrentDevice: true)];
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pump();

    newer.complete();
    await tester.pumpAndSettle();
    older.complete();
    await tester.pumpAndSettle();
    expect(find.text('OTHER'), findsNothing);
  });
}
