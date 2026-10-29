import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';

void main() {
  late Directory dataDir;

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('meteor_settings_test');
  });

  tearDown(() async {
    await dataDir.delete(recursive: true);
  });

  File settingsFile() => File('${dataDir.path}/settings.json');

  test('theme mode defaults to system', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();

    expect(settings.themeMode, ThemeMode.system);
  });

  test('theme mode is persisted and restored', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    await settings.setThemeMode(ThemeMode.dark);

    final saved = jsonDecode(await settingsFile().readAsString());
    expect(saved['themeMode'], 'dark');

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.themeMode, ThemeMode.dark);
  });

  test('unknown theme mode falls back to system', () async {
    await settingsFile().writeAsString(jsonEncode({'themeMode': 'sepia'}));

    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();

    expect(settings.themeMode, ThemeMode.system);
  });
  test('treat messages as Markdown defaults off and is persisted', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    expect(settings.treatMessagesAsMarkdown, isFalse);

    await settings.setTreatMessagesAsMarkdown(true);
    final saved = jsonDecode(await settingsFile().readAsString());
    expect(saved['treatMessagesAsMarkdown'], isTrue);

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.treatMessagesAsMarkdown, isTrue);
  });

  test('online status is shared by default and the choice persists', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    expect(settings.shareOnlineStatus, isTrue);

    await settings.setShareOnlineStatus(false);
    final saved = jsonDecode(await settingsFile().readAsString());
    expect(saved['shareOnlineStatus'], false);

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.shareOnlineStatus, isFalse);
  });

  test(
    'more error messages are off by default and the choice persists',
    () async {
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();
      expect(settings.showMoreErrorMessages, isFalse);

      await settings.setShowMoreErrorMessages(true);
      final saved = jsonDecode(await settingsFile().readAsString());
      expect(saved['showMoreErrorMessages'], isTrue);

      final restored = AppSettingsController(dataDir: dataDir.path);
      await restored.load();
      expect(restored.showMoreErrorMessages, isTrue);
    },
  );

  test('language follows the system by default and is persisted', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    expect(settings.language, AppLanguage.system);
    expect(settings.language.locale, isNull);

    await settings.setLanguage(AppLanguage.simplifiedChinese);
    final saved = jsonDecode(await settingsFile().readAsString());
    expect(saved['language'], 'zh_Hans');

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.language, AppLanguage.simplifiedChinese);
    expect(
      restored.language.locale,
      const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );
  });

  test('unknown language falls back to the system language', () async {
    await settingsFile().writeAsString(jsonEncode({'language': 'klingon'}));

    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();

    expect(settings.language, AppLanguage.system);
  });
}
