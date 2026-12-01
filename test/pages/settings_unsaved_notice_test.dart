import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/pages/settings_page.dart';

import '../support/app_harness.dart';

void main() {
  testWidgets('a setting that could not be written stays announced below the '
      'page, without a snackbar, until a retry works', (tester) async {
    final dataDir = Directory.systemTemp.createTempSync('meteor_unsaved_test');
    addTearDown(() => dataDir.deleteSync(recursive: true));
    final location = File('${dataDir.path}/not_a_directory')
      ..writeAsStringSync('');
    final settings = AppSettingsController(dataDir: location.path);
    addTearDown(settings.dispose);
    await pumpApp(
      tester,
      generalSettingsPageForTesting(),
      settings: settings,
      locale: const Locale('en'),
    );
    await tester.pump();
    final notice = find.text('Changes not saved yet');
    expect(notice, findsNothing);

    // Called outside the fake clock, on which real file writes never finish.
    await tester.runAsync(() async {
      tester
          .widget<SegmentedButton<ThemeMode>>(
            find.byType(SegmentedButton<ThemeMode>),
          )
          .onSelectionChanged!({ThemeMode.dark});
      await settings.saveAgain().catchError((Object _) {});
      await pumpEventQueue();
    });
    await tester.pump();
    expect(notice, findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);

    location.deleteSync();
    Directory(location.path).createSync();
    await tester.runAsync(() async {
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Retry'))
          .onPressed!();
      await settings.saveAgain();
      await pumpEventQueue();
    });
    await tester.pump();
    expect(notice, findsNothing);
  });
}
