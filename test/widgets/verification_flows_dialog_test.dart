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
  VerificationCancellation? cancellation,
}) => VerificationFlow(
  userId: '@me:example.org',
  deviceId: 'OTHER',
  flowId: r'$flow',
  weStarted: weStarted,
  isSelfVerification: isSelfVerification,
  state: state,
  canStart: canStart,
  cancellation: cancellation,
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
}
