import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/pages/encryption_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

class _FakeNative extends FakeNative {
  _FakeNative()
    : super(
        responses: {
          'verification_status': {
            'ownDeviceStatus': 'verified',
            'recoveryState': 'disabled',
            'devices': <Object>[],
            'flows': <Object>[],
          },
        },
      ) {
    responses['enable_backup'] = (_) => backupKey.future;
  }

  /// Created by the page's request so that it completes inside the test's
  /// fake async zone.
  Completer<String>? _backupKey;

  Completer<String> get backupKey => _backupKey ??= Completer<String>();
}

Finder get _dialog => find.byType(AlertDialog);

/// Escape, the Android back button and a tap on the barrier. The dialog
/// may show a spinner, so this pumps past the closing animation instead of
/// settling.
Future<void> _tryToDismiss(WidgetTester tester) async {
  const closing = Duration(milliseconds: 500);
  await tester.sendKeyEvent(LogicalKeyboardKey.escape);
  await tester.pump(closing);
  await tester.binding.handlePopRoute();
  await tester.pump(closing);
  await tester.tapAt(const Offset(4, 4));
  await tester.pump(closing);
}

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('the new recovery key stays up until the user says it is saved', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        locale: Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: EncryptionPage(),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, 'Enable backup'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: _dialog,
        matching: find.widgetWithText(FilledButton, 'Enable backup'),
      ),
    );
    await tester.pump();
    await _tryToDismiss(tester);
    expect(_dialog, findsOneWidget);

    native.backupKey.complete('EsTc saved recovery key');
    await tester.pumpAndSettle();
    expect(find.byTooltip('Show recovery key'), findsOneWidget);
    await _tryToDismiss(tester);
    expect(find.byTooltip('Show recovery key'), findsOneWidget);

    await tester.tap(find.text("I've saved it"));
    await tester.pumpAndSettle();
    expect(_dialog, findsNothing);
    expect(find.byType(EncryptionPage), findsOneWidget);
  });

  testWidgets('the new key starts hidden and is copied without revealing it', (
    tester,
  ) async {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      const MaterialApp(
        locale: Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: EncryptionPage(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Enable backup'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: _dialog,
        matching: find.widgetWithText(FilledButton, 'Enable backup'),
      ),
    );
    await tester.pump();
    native.backupKey.complete('EsTc hidden recovery key');
    await tester.pumpAndSettle();

    expect(find.text('EsTc hidden recovery key'), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, 'Copy key'));
    await tester.pumpAndSettle();
    expect(copied, ['EsTc hidden recovery key']);
    expect(find.text('EsTc hidden recovery key'), findsNothing);
    expect(find.widgetWithText(FilledButton, 'Copied'), findsOneWidget);
    expect(find.byIcon(Icons.check), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);

    await tester.tap(find.byTooltip('Show recovery key'));
    await tester.pump();
    expect(
      find.widgetWithText(SelectableText, 'EsTc hidden recovery key'),
      findsOneWidget,
    );
  });
}
