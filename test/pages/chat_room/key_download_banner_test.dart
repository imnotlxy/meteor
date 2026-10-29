import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/key_download_banner.dart';
import 'package:meteor/services/native/hub.dart';

void main() {
  late Directory dataDir;
  late AppSettingsController settings;
  late List<String> calls;

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('meteor_key_banner');
    settings = AppSettingsController(dataDir: dataDir.path);
    calls = [];
  });

  tearDown(() async {
    settings.dispose();
    await dataDir.delete(recursive: true);
  });

  Future<void> pumpBanner(WidgetTester tester, RoomKeyDownload result) {
    return tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: KeyDownloadBanner(
              result: result,
              isRetrying: false,
              onRetry: () => calls.add('retry'),
              onOpenEncryptionSettings: () => calls.add('encryption'),
              onDismiss: () => calls.add('dismiss'),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('offers Encryption settings when backup is unavailable', (
    tester,
  ) async {
    await pumpBanner(
      tester,
      const RoomKeyDownload(
        roomId: '!room',
        status: RoomKeyDownloadStatus.backupUnavailable,
      ),
    );

    expect(find.textContaining("Key backup isn't available"), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    await tester.tap(find.text('Encryption'));
    expect(calls, ['encryption']);
  });

  testWidgets('offers no retry when keys are missing from backup', (
    tester,
  ) async {
    await pumpBanner(
      tester,
      const RoomKeyDownload(
        roomId: '!room',
        status: RoomKeyDownloadStatus.keysNotInBackup,
      ),
    );

    expect(find.textContaining("aren't in your key backup"), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(find.text('Encryption'), findsNothing);
  });

  testWidgets('offers a retry for failures and hides the raw details', (
    tester,
  ) async {
    await pumpBanner(
      tester,
      const RoomKeyDownload(
        roomId: '!room',
        status: RoomKeyDownloadStatus.failed,
        errorCode: HubErrorCode.network,
        details: 'error sending request',
      ),
    );

    expect(
      find.text(
        "Couldn't download keys from key backup: No network connection",
      ),
      findsOneWidget,
    );
    expect(find.text('error sending request'), findsNothing);
    await tester.tap(find.text('Retry'));
    expect(calls, ['retry']);
  });

  testWidgets('shows the raw details with more error messages enabled', (
    tester,
  ) async {
    await tester.runAsync(() => settings.setShowMoreErrorMessages(true));
    await pumpBanner(
      tester,
      const RoomKeyDownload(
        roomId: '!room',
        status: RoomKeyDownloadStatus.failed,
        details: 'error sending request',
      ),
    );

    expect(find.text("Couldn't download keys from key backup"), findsOneWidget);
    expect(find.text('error sending request'), findsOneWidget);
  });
}
