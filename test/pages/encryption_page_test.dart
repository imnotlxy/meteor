import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/pages/encryption_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  /// Created by the page's request so that it completes inside the test's
  /// fake async zone.
  Completer<String>? _backupKey;

  Completer<String> get backupKey => _backupKey ??= Completer<String>();

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    final Object? value = switch (name) {
      'verification_status' => {
        'ownDeviceStatus': 'verified',
        'recoveryState': 'disabled',
        'devices': <Object>[],
        'flows': <Object>[],
      },
      'enable_backup' => await backupKey.future,
      _ => null,
    };
    return NativeCommandResult(
      ok: true,
      error: null,
      json: jsonEncode(value),
      bytes: null,
    );
  }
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
    expect(find.text('EsTc saved recovery key'), findsOneWidget);
    await _tryToDismiss(tester);
    expect(find.text('EsTc saved recovery key'), findsOneWidget);

    await tester.tap(find.text("I've saved it"));
    await tester.pumpAndSettle();
    expect(_dialog, findsNothing);
    expect(find.byType(EncryptionPage), findsOneWidget);
  });
}
