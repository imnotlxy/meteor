import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';

/// Creates an [AppSettingsController] whose data directory is private to the
/// current test and deleted when it ends, so tests never share or leave behind
/// a `settings.json`.
///
/// The directory is created synchronously because `testWidgets` bodies run in a
/// fake async zone where real file I/O futures never complete. The controller
/// does not wait for pending saves on dispose, so a test that changes a setting
/// must finish that save itself (in `testWidgets`, inside the same
/// `tester.runAsync`) before the directory is deleted.
AppSettingsController createTestSettings() {
  final dataDir = Directory.systemTemp.createTempSync('meteor_test_');
  addTearDown(() => dataDir.deleteSync(recursive: true));
  return AppSettingsController(dataDir: dataDir.path);
}

/// [createTestSettings], disposed when the test ends.
AppSettingsController testSettings() {
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  return settings;
}
