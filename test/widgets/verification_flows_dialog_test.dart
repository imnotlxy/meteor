import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/verification_flows_dialog.dart';

import '../support/fake_native.dart';

VerificationFlow _flow(
  VerificationFlowState state, {
  bool weStarted = true,
  bool isSelfVerification = true,
  bool canStart = false,
  VerificationQrCode? qrCode,
  VerificationCancellation? cancellation,
}) => VerificationFlow(
  userId: '@me:example.org',
  deviceId: 'OTHER',
  flowId: r'$flow',
  weStarted: weStarted,
  isSelfVerification: isSelfVerification,
  state: state,
  canStart: canStart,
  qrCode: qrCode,
  cancellation: cancellation,
);

/// A checkerboard of the smallest QR code's size.
final _qrCode = VerificationQrCode(
  size: 21,
  modules: [for (var index = 0; index < 21 * 21; index++) index.isEven],
);

/// A waiting dialog shows a spinner, which `pumpAndSettle` would wait out
/// forever.
Future<void> settleDialog(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  late FakeNative native;
  late ValueNotifier<List<VerificationFlow>> flows;

  setUp(() {
    native = FakeNative();
    MeteorNative.instanceForTesting = native;
    flows = ValueNotifier(const []);
  });

  tearDown(() {
    MeteorNative.instanceForTesting = null;
    flows.dispose();
  });

  Future<void> openDialog(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (builderContext) {
            context = builderContext;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    showDialog<void>(
      context: context,
      builder: (_) => VerificationFlowsDialog(flows: flows),
    );
    await settleDialog(tester);
  }

  testWidgets('a confirmed comparison waits with a spinner, not a button', (
    tester,
  ) async {
    flows.value = [_flow(VerificationFlowState.confirmed)];
    await openDialog(tester);

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
    expect(find.text('Cancel'), findsOneWidget);
  });

  testWidgets('an accepted request waits for the other side to start', (
    tester,
  ) async {
    flows.value = [_flow(VerificationFlowState.ready, weStarted: false)];
    await openDialog(tester);

    expect(
      find.text('Waiting for the other side to start the emoji comparison.'),
      findsOneWidget,
    );

    await tester.tap(find.text('Cancel'));
    await tester.pump();
    expect(native.commands.single.name, 'cancel_sas_verification');
    expect(native.commands.single.args, {
      'userId': '@me:example.org',
      'flowId': r'$flow',
    });
  });

  testWidgets('the back button does not leave a running verification', (
    tester,
  ) async {
    flows.value = [_flow(VerificationFlowState.ready, weStarted: false)];
    await openDialog(tester);

    await tester.binding.handlePopRoute();
    await settleDialog(tester);
    expect(find.byType(VerificationFlowsDialog), findsOneWidget);
    expect(native.commands, isEmpty);
  });

  testWidgets('an accepted request can be started by the user', (tester) async {
    flows.value = [
      _flow(VerificationFlowState.ready, weStarted: false, canStart: true),
    ];
    await openDialog(tester);

    expect(
      find.text('Waiting for the other side to start the emoji comparison.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Compare emoji'));
    await tester.pump();
    expect(native.commands.single.name, 'start_sas_comparison');
    expect(native.commands.single.args, {
      'userId': '@me:example.org',
      'flowId': r'$flow',
    });
  });

  testWidgets('a started comparison offers no start', (tester) async {
    flows.value = [_flow(VerificationFlowState.ready)];
    await openDialog(tester);

    expect(find.text('Compare emoji'), findsNothing);
    expect(find.text('Cancel'), findsOneWidget);
  });

  testWidgets('a self-verification we started stays visible', (tester) async {
    flows.value = [_flow(VerificationFlowState.requested)];
    await openDialog(tester);

    expect(
      find.text('Accept the verification request on your other device.'),
      findsOneWidget,
    );
    expect(find.text('Cancel'), findsOneWidget);
  });

  testWidgets('success stays in the dialog until dismissed', (tester) async {
    flows.value = [_flow(VerificationFlowState.done)];
    await openDialog(tester);

    expect(find.text('Verification complete'), findsOneWidget);
    expect(find.text('Your other device is now verified.'), findsOneWidget);

    await tester.tap(find.text('OK'));
    await tester.pump();
    expect(native.commands.single.name, 'dismiss_sas_verification');

    flows.value = const [];
    await tester.pumpAndSettle();
    expect(find.byType(VerificationFlowsDialog), findsNothing);
  });

  testWidgets('a cancellation shows its reason in place', (tester) async {
    flows.value = [
      _flow(
        VerificationFlowState.cancelled,
        isSelfVerification: false,
        cancellation: const VerificationCancellation(
          userId: '@bob:example.org',
          flowId: r'$flow',
          isSelfVerification: false,
          cancelledByUs: false,
          code: VerificationCancelCode.mismatchedSas,
          reason: 'The short auth string did not match',
        ),
      ),
    ];
    await openDialog(tester);

    expect(find.text('Verification cancelled'), findsOneWidget);
    expect(
      find.text(
        "@bob:example.org reported that the emoji didn't match. "
        'The session was not verified.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('every flow gets its own entry', (tester) async {
    flows.value = [
      _flow(VerificationFlowState.requested, weStarted: false),
      VerificationFlow(
        userId: '@me:example.org',
        deviceId: 'THIRD',
        flowId: r'$second',
        weStarted: false,
        isSelfVerification: true,
        state: VerificationFlowState.requested,
      ),
    ];
    await openDialog(tester);

    expect(find.text('Verification requests'), findsOneWidget);
    expect(find.text('Accept'), findsNWidgets(2));
  });

  testWidgets('a shown QR code can be swapped for the emoji comparison', (
    tester,
  ) async {
    flows.value = [
      _flow(
        VerificationFlowState.showingQrCode,
        canStart: true,
        qrCode: _qrCode,
      ),
    ];
    await openDialog(tester);

    expect(find.text('Scan the QR code'), findsOneWidget);
    expect(find.text('Scan this code with your other device.'), findsOneWidget);
    expect(find.byType(VerificationQrCodeView), findsOneWidget);
    expect(find.bySemanticsLabel('Verification QR code'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(find.text('Compare emoji instead'));
    await tester.pump();
    expect(native.commands.single.name, 'start_sas_comparison');
    expect(native.commands.single.args, {
      'userId': '@me:example.org',
      'flowId': r'$flow',
    });
  });

  testWidgets('a QR code for a peer without emoji offers no swap', (
    tester,
  ) async {
    flows.value = [_flow(VerificationFlowState.showingQrCode, qrCode: _qrCode)];
    await openDialog(tester);

    expect(find.text('Compare emoji instead'), findsNothing);
    expect(find.text('Cancel'), findsOneWidget);
  });

  testWidgets('the QR code fits a narrow screen in whole pixels per module', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    flows.value = [_flow(VerificationFlowState.showingQrCode, qrCode: _qrCode)];
    await openDialog(tester);

    final side = tester
        .getSize(
          find.descendant(
            of: find.byType(VerificationQrCodeView),
            matching: find.byType(CustomPaint),
          ),
        )
        .width;
    expect(side, lessThan(320));
    expect(side % (_qrCode.size + 8), 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a scan is confirmed when the other device shows success', (
    tester,
  ) async {
    flows.value = [
      _flow(VerificationFlowState.qrScanned, isSelfVerification: false),
    ];
    await openDialog(tester);

    expect(find.text('Confirm the scan'), findsOneWidget);
    expect(
      find.text(
        '@me:example.org scanned the code. '
        'Does their device show that the verification succeeded?',
      ),
      findsOneWidget,
    );
    expect(find.byType(VerificationQrCodeView), findsNothing);
    await tester.tap(find.text('Yes'));
    await tester.pump();
    expect(native.commands.single.name, 'confirm_qr_verification');
    expect(native.commands.single.args, {
      'userId': '@me:example.org',
      'flowId': r'$flow',
    });
  });

  testWidgets('a scan without success is denied', (tester) async {
    flows.value = [_flow(VerificationFlowState.qrScanned)];
    await openDialog(tester);

    await tester.tap(find.text('No'));
    await tester.pump();
    expect(native.commands.single.name, 'deny_qr_verification');
  });

  testWidgets('a denied scan says why the verification ended', (tester) async {
    flows.value = [
      _flow(
        VerificationFlowState.cancelled,
        cancellation: const VerificationCancellation(
          userId: '@me:example.org',
          flowId: r'$flow',
          isSelfVerification: true,
          cancelledByUs: true,
          code: VerificationCancelCode.scanNotConfirmed,
          reason: 'The user cancelled the verification.',
        ),
      ),
    ];
    await openDialog(tester);

    expect(
      find.text(
        'You said your other device did not show success. '
        'The verification was cancelled.',
      ),
      findsOneWidget,
    );
  });
}
