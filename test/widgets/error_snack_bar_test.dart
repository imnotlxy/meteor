import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

void main() {
  late Directory dataDir;
  late AppSettingsController settings;

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('meteor_error_snack_bar');
    settings = AppSettingsController(dataDir: dataDir.path);
  });

  tearDown(() async {
    settings.dispose();
    await dataDir.delete(recursive: true);
  });

  Future<BuildContext> pumpApp(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (builderContext) {
                context = builderContext;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );
    return context;
  }

  Future<void> showMoreErrorMessages(WidgetTester tester) async {
    await tester.runAsync(() => settings.setShowMoreErrorMessages(true));
  }

  Future<void> waitForSnackBarToClose(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  }

  testWidgets('hides background and visible failures by default', (
    tester,
  ) async {
    final context = await pumpApp(tester);

    showErrorSnackBar(
      context,
      'Sync failed',
      details: 'timeout',
      kind: ErrorVisibility.background,
    );
    showErrorSnackBar(context, 'Pin failed', details: 'M_FORBIDDEN');
    await tester.pump();

    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('shows essential failures without details by default', (
    tester,
  ) async {
    final context = await pumpApp(tester);

    showErrorSnackBar(
      context,
      'Logout failed',
      details: 'M_UNKNOWN_TOKEN',
      kind: ErrorVisibility.essential,
    );
    await tester.pump();

    expect(find.text('Logout failed'), findsOneWidget);
    expect(find.textContaining('M_UNKNOWN_TOKEN'), findsNothing);
  });

  testWidgets('shows every failure with details when opted in', (tester) async {
    await showMoreErrorMessages(tester);
    final context = await pumpApp(tester);

    showErrorSnackBar(
      context,
      'Sync failed',
      details: 'timeout',
      kind: ErrorVisibility.background,
    );
    await tester.pump();

    expect(find.text('Sync failed\ntimeout'), findsOneWidget);
  });

  testWidgets('drops a failure identical to one shown or queued', (
    tester,
  ) async {
    await showMoreErrorMessages(tester);
    final context = await pumpApp(tester);

    for (var attempt = 0; attempt < 3; attempt++) {
      showErrorSnackBar(
        context,
        'Load failed',
        kind: ErrorVisibility.background,
      );
    }
    showErrorSnackBar(context, 'Other failure');
    await tester.pump();
    expect(find.text('Load failed'), findsOneWidget);

    await waitForSnackBarToClose(tester);
    expect(find.text('Load failed'), findsNothing);
    expect(find.text('Other failure'), findsOneWidget);

    await waitForSnackBarToClose(tester);
    expect(find.byType(SnackBar), findsNothing);

    showErrorSnackBar(context, 'Load failed', kind: ErrorVisibility.background);
    await tester.pump();
    expect(find.text('Load failed'), findsOneWidget);
  });
}
