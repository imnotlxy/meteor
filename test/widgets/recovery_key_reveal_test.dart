import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/widgets/recovery_key_reveal.dart';

const _key = 'EsTc abcd efgh ijkl';

Widget _app(Widget child) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(body: Center(child: child)),
);

/// The key as a screen reader would announce it, as a label or text value.
final _keySemantics = find.semantics.byPredicate(
  (node) => node.label.contains('abcd') || node.value.contains('abcd'),
);

void main() {
  testWidgets('the key is hidden from view, selection and screen readers '
      'until revealed, and can be hidden again', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_app(const RecoveryKeyReveal(recoveryKey: _key)));

    expect(find.text(_key), findsNothing);
    expect(find.byType(SelectableText), findsNothing);
    expect(_keySemantics, findsNothing);
    expect(
      tester.getSemantics(find.byType(IconButton)),
      isSemantics(
        tooltip: 'Show recovery key',
        isButton: true,
        hasTapAction: true,
      ),
    );

    await tester.tap(find.byTooltip('Show recovery key'));
    await tester.pump();
    expect(find.widgetWithText(SelectableText, _key), findsOneWidget);
    expect(_keySemantics, findsOneWidget);

    await tester.tap(find.byTooltip('Hide recovery key'));
    await tester.pump();
    expect(find.text(_key), findsNothing);
    expect(_keySemantics, findsNothing);
    semantics.dispose();
  });

  testWidgets('tapping the mask reveals the key', (tester) async {
    await tester.pumpWidget(_app(const RecoveryKeyReveal(recoveryKey: _key)));
    await tester.tap(find.text('xxxx xxxx xxxx xxxx'));
    await tester.pump();
    expect(find.widgetWithText(SelectableText, _key), findsOneWidget);
  });

  testWidgets('the toggle works from the keyboard', (tester) async {
    await tester.pumpWidget(_app(const RecoveryKeyReveal(recoveryKey: _key)));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(find.widgetWithText(SelectableText, _key), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(find.text(_key), findsNothing);
  });

  testWidgets('a new instance starts hidden again', (tester) async {
    await tester.pumpWidget(_app(const RecoveryKeyReveal(recoveryKey: _key)));
    await tester.tap(find.byTooltip('Show recovery key'));
    await tester.pump();
    expect(find.text(_key), findsOneWidget);

    await tester.pumpWidget(
      _app(RecoveryKeyReveal(key: UniqueKey(), recoveryKey: _key)),
    );
    expect(find.text(_key), findsNothing);
  });
}
