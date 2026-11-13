import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';
import 'package:meteor/widgets/qr_scanner/qr_scanner_view.dart';
import 'package:meteor/widgets/verification_flows_dialog.dart';

import '../support/fake_native.dart';
import '../support/fake_qr_camera.dart';

VerificationFlow _flow(
  VerificationFlowState state, {
  bool weStarted = true,
  bool isSelfVerification = true,
  bool canStart = false,
  bool canScanQrCode = false,
  List<VerificationEmoji> emojis = const [],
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
  canScanQrCode: canScanQrCode,
  emojis: emojis,
  qrCode: qrCode,
  cancellation: cancellation,
);

/// A checkerboard of the smallest QR code's size.
final _qrCode = VerificationQrCode(
  size: 21,
  modules: [for (var index = 0; index < 21 * 21; index++) index.isEven],
);

/// A waiting dialog shows a spinner, which `pumpAndSettle` would wait out
/// forever. A change of steps the first second brought then ends, and the
/// last frame drops the step that faded out.
Future<void> settleDialog(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  await tester.pump(const Duration(seconds: 1));
  await tester.pump();
}

void main() {
  late FakeNative native;
  late ValueNotifier<List<VerificationFlow>> flows;
  late FakeQrCamera camera;

  setUp(() {
    native = FakeNative();
    MeteorNative.instanceForTesting = native;
    flows = ValueNotifier(const []);
    camera = FakeQrCamera();
    QrCameraBackend.debugOverride = camera;
  });

  tearDown(() {
    MeteorNative.instanceForTesting = null;
    QrCameraBackend.debugOverride = null;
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

  group('a change of steps', () {
    const emojis = [
      VerificationEmoji(symbol: '🐶', description: 'Dog'),
      VerificationEmoji(symbol: '🐱', description: 'Cat'),
    ];

    double opacityOf(WidgetTester tester, String text) => tester
        .widget<FadeTransition>(
          find
              .ancestor(
                of: find.text(text),
                matching: find.byType(FadeTransition),
              )
              .first,
        )
        .opacity
        .value;

    testWidgets('fades the comparison out before the wait fades in, and its '
        'buttons take no presses meanwhile', (tester) async {
      flows.value = [
        _flow(VerificationFlowState.readyToCompare, emojis: emojis),
      ];
      await openDialog(tester);
      final match = tester.getCenter(find.text('They Match'));
      final noMatch = tester.getCenter(find.text("They Don't Match"));

      flows.value = [_flow(VerificationFlowState.confirmed, emojis: emojis)];
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(opacityOf(tester, 'They Match'), inExclusiveRange(0.05, 0.95));
      expect(opacityOf(tester, 'Waiting for the other device to confirm.'), 0);
      await tester.tapAt(match);
      await tester.tapAt(noMatch);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(match);
      expect(
        opacityOf(tester, 'Waiting for the other device to confirm.'),
        inExclusiveRange(0.05, 0.95),
      );

      await settleDialog(tester);
      expect(native.commands, isEmpty);
      expect(find.text('They Match'), findsNothing);
    });

    testWidgets('grows the mark of a verification that succeeds once it '
        'shows', (tester) async {
      flows.value = [_flow(VerificationFlowState.confirmed, emojis: emojis)];
      await openDialog(tester);

      flows.value = [_flow(VerificationFlowState.done)];
      await tester.pump();
      double scale() => tester
          .widget<ScaleTransition>(
            find.ancestor(
              of: find.byIcon(Icons.verified),
              matching: find.byType(ScaleTransition),
            ),
          )
          .scale
          .value;
      await tester.pump(const Duration(milliseconds: 90));
      expect(scale(), 0.6);
      await tester.pump(const Duration(milliseconds: 60));
      expect(scale(), inExclusiveRange(0.6, 1));
      expect(opacityOf(tester, 'Verification complete'), greaterThan(0.1));
      await tester.pump(const Duration(milliseconds: 151));
      expect(scale(), 1);
    });

    testWidgets('a dialog that opens on success shows its mark at once', (
      tester,
    ) async {
      flows.value = [_flow(VerificationFlowState.done)];
      await openDialog(tester);
      expect(
        tester
            .widget<ScaleTransition>(
              find.ancestor(
                of: find.byIcon(Icons.verified),
                matching: find.byType(ScaleTransition),
              ),
            )
            .scale,
        kAlwaysCompleteAnimation,
      );
    });

    testWidgets('happens at once under reduced motion', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      flows.value = [
        _flow(VerificationFlowState.readyToCompare, emojis: emojis),
      ];
      await openDialog(tester);

      flows.value = [_flow(VerificationFlowState.done)];
      await tester.pump();
      expect(find.text('They Match'), findsNothing);
      expect(opacityOf(tester, 'Verification complete'), 1);
      expect(
        tester
            .widget<ScaleTransition>(
              find.ancestor(
                of: find.byIcon(Icons.verified),
                matching: find.byType(ScaleTransition),
              ),
            )
            .scale,
        kAlwaysCompleteAnimation,
      );
    });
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

  group('scanning the other device\'s code', () {
    const code = [0x4d, 0x41, 0x54, 0x52, 0x49, 0x58];

    testWidgets('is the only way when the other side compares no emoji', (
      tester,
    ) async {
      flows.value = [_flow(VerificationFlowState.ready, canScanQrCode: true)];
      await openDialog(tester);

      expect(
        find.text('Scan the QR code your other device shows.'),
        findsOneWidget,
      );
      expect(find.text('Compare emoji'), findsNothing);
      expect(find.text('Scan their code'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('is offered beside the emoji while nothing started', (
      tester,
    ) async {
      native.responses['scan_qr_verification'] = 'scanned';
      flows.value = [
        _flow(VerificationFlowState.ready, canStart: true, canScanQrCode: true),
      ];
      await openDialog(tester);

      expect(
        find.text(
          'Scan the QR code your other device shows, or compare emoji.',
        ),
        findsOneWidget,
      );
      expect(find.text('Compare emoji'), findsOneWidget);
      await tester.ensureVisible(find.text('Scan their code'));
      await tester.tap(find.text('Scan their code'));
      await settleDialog(tester);
      expect(find.byType(QrScannerView), findsOneWidget);
      expect(
        find.text('Point the camera at the QR code your other device shows.'),
        findsOneWidget,
      );

      camera.show(code);
      await settleDialog(tester);

      final scan = native.commands.single;
      expect(scan.name, 'scan_qr_verification');
      expect(scan.args, {'userId': '@me:example.org', 'flowId': r'$flow'});
      expect(scan.payload, code);
      expect(find.byType(QrScannerView), findsNothing);
      expect(camera.isOpen, isFalse);
    });

    testWidgets('a code that is turned away keeps the camera reading', (
      tester,
    ) async {
      const otherFlow =
          'This code belongs to another verification. Scan the code shown now.';
      // Tall enough that the dialog does not scroll, so its height shows.
      tester.view.physicalSize = const Size(1200, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      native.responses['scan_qr_verification'] = 'otherVerification';
      flows.value = [_flow(VerificationFlowState.ready, canScanQrCode: true)];
      await openDialog(tester);
      await tester.ensureVisible(find.text('Scan their code'));
      await tester.tap(find.text('Scan their code'));
      await settleDialog(tester);
      final dialogSurface = find
          .descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(Material),
          )
          .first;
      final scannerSize = tester.getSize(find.byType(QrScannerView));
      final dialogSize = tester.getSize(dialogSurface);

      var reasonChanges = 0;
      var reasonShown = false;
      for (var read = 0; read < 20; read++) {
        camera.show(code);
        await tester.pump();
        await tester.pump();
        final shownNow = find.text(otherFlow).evaluate().isNotEmpty;
        if (shownNow != reasonShown) reasonChanges++;
        reasonShown = shownNow;
        expect(find.text('QR code read'), findsNothing);
      }

      expect(reasonChanges, 1);
      expect(find.text(otherFlow), findsOneWidget);
      expect(native.argsOf('scan_qr_verification'), hasLength(1));
      expect(camera.opens, 1);
      expect(camera.lookups, 1);
      expect(camera.isOpen, isTrue);
      expect(tester.getSize(find.byType(QrScannerView)), scannerSize);
      expect(tester.getSize(dialogSurface), dialogSize);

      native.responses['scan_qr_verification'] = 'scanned';
      camera.show(const [0x4d, 0x58, 0x52, 0x51]);
      await settleDialog(tester);
      expect(find.text(otherFlow), findsNothing);
      expect(native.argsOf('scan_qr_verification'), hasLength(2));
      expect(native.commands.last.payload, [0x4d, 0x58, 0x52, 0x51]);
      expect(find.byType(QrScannerView), findsNothing);
      expect(camera.isOpen, isFalse);

      flows.value = [_flow(VerificationFlowState.done)];
      await settleDialog(tester);
      expect(find.text('Verification complete'), findsOneWidget);
    });

    testWidgets('takes the place of the code shown until the user goes back', (
      tester,
    ) async {
      flows.value = [
        _flow(
          VerificationFlowState.showingQrCode,
          canStart: true,
          canScanQrCode: true,
          qrCode: _qrCode,
        ),
      ];
      await openDialog(tester);
      expect(find.text('Compare emoji instead'), findsOneWidget);

      await tester.ensureVisible(find.text('Scan their code'));
      await tester.tap(find.text('Scan their code'));
      await settleDialog(tester);
      expect(find.byType(VerificationQrCodeView), findsNothing);
      expect(find.byType(QrScannerView), findsOneWidget);

      await tester.ensureVisible(find.text('Back'));
      await tester.tap(find.text('Back'));
      await settleDialog(tester);
      expect(find.byType(QrScannerView), findsNothing);
      expect(find.byType(VerificationQrCodeView), findsOneWidget);
      expect(camera.isOpen, isFalse);
      expect(native.commands, isEmpty);
    });

    testWidgets('ends once the flow can no longer take a scan', (tester) async {
      flows.value = [_flow(VerificationFlowState.ready, canScanQrCode: true)];
      await openDialog(tester);
      await tester.ensureVisible(find.text('Scan their code'));
      await tester.tap(find.text('Scan their code'));
      await settleDialog(tester);

      flows.value = [_flow(VerificationFlowState.qrScanned)];
      await settleDialog(tester);

      expect(find.byType(QrScannerView), findsNothing);
      expect(camera.isOpen, isFalse);
    });

    testWidgets('is not offered without a camera or a code to scan', (
      tester,
    ) async {
      flows.value = [
        _flow(VerificationFlowState.showingQrCode, qrCode: _qrCode),
      ];
      await openDialog(tester);

      expect(find.text('Scan their code'), findsNothing);
    });

    testWidgets('after the scan, waits for the other device to confirm', (
      tester,
    ) async {
      flows.value = [_flow(VerificationFlowState.confirmed)];
      await openDialog(tester);

      expect(find.text('Waiting for verification'), findsOneWidget);
      expect(
        find.text('Waiting for the other device to confirm.'),
        findsOneWidget,
      );
    });
  });

  testWidgets('accepting tells whether there is a camera to scan with', (
    tester,
  ) async {
    flows.value = [_flow(VerificationFlowState.requested, weStarted: false)];
    await openDialog(tester);

    await tester.tap(find.text('Accept'));
    await settleDialog(tester);

    expect(native.argsOf('accept_sas_verification').single, {
      'userId': '@me:example.org',
      'flowId': r'$flow',
      'canScanQrCode': true,
    });
  });

  testWidgets('a device without a camera accepts without scanning', (
    tester,
  ) async {
    QrCameraBackend.debugOverride = FakeQrCamera(present: false);
    flows.value = [_flow(VerificationFlowState.requested, weStarted: false)];
    await openDialog(tester);

    await tester.tap(find.text('Accept'));
    await settleDialog(tester);

    expect(
      native.argsOf('accept_sas_verification').single['canScanQrCode'],
      isFalse,
    );
  });
}
