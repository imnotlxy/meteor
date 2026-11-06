import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/status_view.dart';

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(400, 600),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: child),
    ),
  );
}

ColorScheme _colors(WidgetTester tester) =>
    Theme.of(tester.element(find.byType(StatusView))).colorScheme;

void main() {
  testWidgets('an empty state draws its icon at one size and muted', (
    tester,
  ) async {
    await _pump(
      tester,
      const StatusView(icon: Icons.inbox, title: 'Nothing', message: 'Yet'),
    );

    final icon = tester.widget<Icon>(find.byIcon(Icons.inbox));
    expect(icon.size, StatusView.iconSize);
    expect(icon.color, _colors(tester).onSurfaceVariant);
    expect(find.text('Nothing'), findsOneWidget);
    expect(find.text('Yet'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets('a failure marks its icon and retries from the button', (
    tester,
  ) async {
    var retries = 0;
    await _pump(
      tester,
      StatusView.error(message: 'Broken', onRetry: () => retries++),
    );

    final icon = tester.widget<Icon>(find.byIcon(Icons.error_outline_rounded));
    expect(icon.color, _colors(tester).error);

    await tester.tap(find.text('Retry'));
    expect(retries, 1);
  });

  testWidgets('a failure that cannot be retried offers no button', (
    tester,
  ) async {
    await _pump(tester, const StatusView.error(message: 'Broken'));

    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets('a short pane scrolls to an action below the fold', (
    tester,
  ) async {
    var presses = 0;
    await _pump(
      tester,
      StatusView(
        icon: Icons.inbox,
        title: 'Nothing',
        message: 'A long explanation\n' * 20,
        action: TextButton(
          onPressed: () => presses++,
          child: const Text('Try again'),
        ),
      ),
      size: const Size(300, 160),
    );
    expect(tester.takeException(), isNull);
    expect(tester.getTopLeft(find.text('Try again')).dy, greaterThan(160));

    await tester.drag(find.byType(StatusView), const Offset(0, -2000));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Try again'));

    expect(presses, 1);
  });

  testWidgets('fits inside a list, which gives it unbounded height', (
    tester,
  ) async {
    await _pump(
      tester,
      ListView(
        children: const [StatusView(icon: Icons.inbox, title: 'Nothing')],
      ),
    );

    expect(tester.takeException(), isNull);
    expect(find.text('Nothing'), findsOneWidget);
  });
}
