import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/models/custom_emoji.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/unicode/emoji_catalog.dart';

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
  test('reacting by double tap is on with a thumbs up by default', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();

    expect(settings.doubleTapReactionEnabled, isTrue);
    expect(settings.doubleTapReactionEmoji, '👍');
  });

  test('the default double tap reaction follows the skin tone', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    await settings.setEmojiSkinTone(EmojiSkinTone.mediumLight);

    expect(settings.doubleTapReactionEmoji, '👍🏼');
  });

  test('the double tap reaction is persisted and restored', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    await settings.setDoubleTapReactionEnabled(false);
    await settings.setDoubleTapReactionEmoji('🎉');

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.doubleTapReactionEnabled, isFalse);
    expect(restored.doubleTapReactionEmoji, '🎉');
  });

  test('a chosen double tap reaction keeps its own skin tone', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    await settings.setDoubleTapReactionEmoji('👋🏿');
    await settings.setEmojiSkinTone(EmojiSkinTone.light);

    expect(settings.doubleTapReactionEmoji, '👋🏿');
  });

  test('choosing the default double tap reaction follows the skin tone '
      'again', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    await settings.setDoubleTapReactionEmoji('🎉');
    await settings.setDoubleTapReactionEmoji('👍');
    await settings.setEmojiSkinTone(EmojiSkinTone.dark);

    expect(settings.doubleTapReactionEmoji, '👍🏿');
  });

  test('the last login server is persisted without a rebuild', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    expect(settings.lastLoginServer, isNull);
    var notified = false;
    settings.addListener(() => notified = true);
    await settings.setLastLoginServer('example.org');
    expect(notified, isFalse);

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.lastLoginServer, 'example.org');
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

  test('Enter sends by default and the send shortcut is persisted', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    expect(settings.sendMessageShortcut, SendMessageShortcut.enter);

    await settings.setSendMessageShortcut(
      SendMessageShortcut.primaryModifierEnter,
    );
    final saved = jsonDecode(await settingsFile().readAsString());
    expect(saved['sendMessageShortcut'], 'primaryModifierEnter');

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(
      restored.sendMessageShortcut,
      SendMessageShortcut.primaryModifierEnter,
    );
  });

  test('an unknown send shortcut falls back to Enter', () async {
    await settingsFile().writeAsString(
      jsonEncode({'sendMessageShortcut': 'altEnter'}),
    );
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();

    expect(settings.sendMessageShortcut, SendMessageShortcut.enter);
  });
  test(
    'deleted messages are shown by default and the choice persists',
    () async {
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();
      expect(settings.showDeletedMessages, isTrue);

      await settings.setShowDeletedMessages(false);
      final saved = jsonDecode(await settingsFile().readAsString());
      expect(saved['showDeletedMessages'], isFalse);

      final restored = AppSettingsController(dataDir: dataDir.path);
      await restored.load();
      expect(restored.showDeletedMessages, isFalse);
    },
  );
  test('chat sounds play by default and the choice persists', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    expect(settings.playChatSounds, isTrue);

    await settings.setPlayChatSounds(false);
    final saved = jsonDecode(await settingsFile().readAsString());
    expect(saved['playChatSounds'], isFalse);

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.playChatSounds, isFalse);
  });

  test('deleted messages animate by default and the choice persists', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    expect(settings.animateMessageDeletion, isTrue);

    await settings.setAnimateMessageDeletion(false);
    final saved = jsonDecode(await settingsFile().readAsString());
    expect(saved['animateMessageDeletion'], isFalse);

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.animateMessageDeletion, isFalse);
  });

  test('unknown events are shown by default and the choice persists', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    expect(settings.hideUnknownEvents, isFalse);

    await settings.setHideUnknownEvents(true);
    final saved = jsonDecode(await settingsFile().readAsString());
    // Rust reads this key for notifications resolved without the app.
    expect(saved['hideUnknownEvents'], isTrue);

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.hideUnknownEvents, isTrue);
  });
  test('emoji skin tone defaults to yellow and is persisted', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    expect(settings.emojiSkinTone, EmojiSkinTone.none);

    await settings.setEmojiSkinTone(EmojiSkinTone.mediumDark);
    final saved = jsonDecode(await settingsFile().readAsString());
    expect(saved['emojiSkinTone'], 'mediumDark');

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.emojiSkinTone, EmojiSkinTone.mediumDark);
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

  test('read receipts and typing notifications are sent by default and the '
      'choices persist', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    expect(settings.sendReadReceipts, isTrue);
    expect(settings.sendTypingNotifications, isTrue);

    await settings.setSendReadReceipts(false);
    await settings.setSendTypingNotifications(false);
    await settings.pendingSave;
    final saved = jsonDecode(await settingsFile().readAsString());
    expect(saved['sendReadReceipts'], false);
    expect(saved['sendTypingNotifications'], false);

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.sendReadReceipts, isFalse);
    expect(restored.sendTypingNotifications, isFalse);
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

  test('calls are off by default and the choice persists', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    expect(settings.callsEnabled, isFalse);

    await settings.setCallsEnabled(true);
    final saved = jsonDecode(await settingsFile().readAsString());
    expect(saved['callsEnabled'], isTrue);

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.callsEnabled, isTrue);
  });

  group('developer options', () {
    test('are off by default and the choice persists', () async {
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();
      expect(settings.developerOptionsEnabled, isFalse);

      await settings.setDeveloperOptionsEnabled(true);
      final saved = jsonDecode(await settingsFile().readAsString());
      expect(saved['developerOptionsEnabled'], isTrue);

      final restored = AppSettingsController(dataDir: dataDir.path);
      await restored.load();
      expect(restored.developerOptionsEnabled, isTrue);
    });

    test('turning them off turns off more error messages', () async {
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();
      await settings.setDeveloperOptionsEnabled(true);
      await settings.setShowMoreErrorMessages(true);

      await settings.setDeveloperOptionsEnabled(false);
      await settings.pendingSave;

      expect(settings.showMoreErrorMessages, isFalse);
      final saved = jsonDecode(await settingsFile().readAsString());
      expect(saved['showMoreErrorMessages'], isFalse);
      expect(saved['developerOptionsEnabled'], isFalse);
    });

    test('come on for who turned on more error messages before', () async {
      await settingsFile().writeAsString(
        jsonEncode({'showMoreErrorMessages': true}),
      );
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();

      expect(settings.developerOptionsEnabled, isTrue);
      expect(settings.showMoreErrorMessages, isTrue);
    });

    test('stay off when turned off after that', () async {
      await settingsFile().writeAsString(
        jsonEncode({
          'showMoreErrorMessages': true,
          'developerOptionsEnabled': false,
        }),
      );
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();

      expect(settings.developerOptionsEnabled, isFalse);
    });
  });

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

  group('follow system accent color', () {
    const dynamicColorChannel = MethodChannel(
      'io.material.plugins/dynamic_color',
    );
    const systemColor = Color(0xFF00897B);
    late List<String> pluginCalls;

    setUp(() {
      pluginCalls = [];
      TestWidgetsFlutterBinding.ensureInitialized();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(dynamicColorChannel, (call) async {
            pluginCalls.add(call.method);
            return call.method == 'getAccentColor'
                ? systemColor.toARGB32()
                : null;
          });
    });

    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(dynamicColorChannel, null);
    });

    for (final platform in [
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
      TargetPlatform.iOS,
    ]) {
      test(
        'is off by default and the choice persists (${platform.name})',
        () async {
          debugDefaultTargetPlatformOverride = platform;
          final settings = AppSettingsController(dataDir: dataDir.path);
          await settings.load();
          expect(settings.followSystemAccentColor, isFalse);

          await settings.setFollowSystemAccentColor(true);
          final saved = jsonDecode(await settingsFile().readAsString());
          expect(saved['followSystemAccentColor'], isTrue);

          final restored = AppSettingsController(dataDir: dataDir.path);
          await restored.load();
          expect(restored.followSystemAccentColor, isTrue);
        },
      );
    }

    test(
      'is on by default on Android, also for older settings files',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final freshInstall = AppSettingsController(dataDir: dataDir.path);
        await freshInstall.load();
        expect(freshInstall.followSystemAccentColor, isTrue);

        await settingsFile().writeAsString(jsonEncode({'accentColor': 'red'}));
        final upgraded = AppSettingsController(dataDir: dataDir.path);
        await upgraded.load();
        expect(upgraded.followSystemAccentColor, isTrue);
      },
    );

    test(
      'keeps the Android default unset when saving other settings',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final settings = AppSettingsController(dataDir: dataDir.path);
        await settings.load();
        await settings.setAccentColor(AppAccentColor.red);

        final saved = jsonDecode(await settingsFile().readAsString());
        expect(saved, isNot(contains('followSystemAccentColor')));
      },
    );

    test('respects turning it off on Android', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();
      await settings.setFollowSystemAccentColor(false);
      expect(settings.followSystemAccentColor, isFalse);

      final saved = jsonDecode(await settingsFile().readAsString());
      expect(saved['followSystemAccentColor'], isFalse);

      final restored = AppSettingsController(dataDir: dataDir.path);
      await restored.load();
      expect(restored.followSystemAccentColor, isFalse);
    });

    for (final platform in [TargetPlatform.macOS, TargetPlatform.windows]) {
      test('seeds the theme only while it is on (${platform.name})', () async {
        debugDefaultTargetPlatformOverride = platform;
        final settings = AppSettingsController(dataDir: dataDir.path);
        await settings.load();
        await settings.setAccentColor(AppAccentColor.red);
        await settings.refreshSystemAccentColor();
        expect(pluginCalls, ['getAccentColor']);
        expect(settings.themeSeedColor, AppAccentColor.red.seedColor);

        await settings.setFollowSystemAccentColor(true);
        expect(settings.themeSeedColor, systemColor);

        await settings.setFollowSystemAccentColor(false);
        expect(settings.themeSeedColor, AppAccentColor.red.seedColor);
      });
    }

    test('never queries the plugin on Linux', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();
      await settings.setFollowSystemAccentColor(true);
      await settings.refreshSystemAccentColor();

      expect(pluginCalls, isEmpty);
      expect(settings.systemAccentColor, isNull);
      expect(settings.themeSeedColor, AppAccentColor.blue.seedColor);
    });

    test('falls back to the manual color without a system color', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();
      expect(settings.followSystemAccentColor, isTrue);
      await settings.refreshSystemAccentColor();

      expect(pluginCalls, ['getCorePalette']);
      expect(settings.systemAccentColor, isNull);
      expect(settings.themeSeedColor, AppAccentColor.blue.seedColor);
    });
  });

  group('saving', () {
    test('rapid unawaited changes leave the latest choices on disk', () async {
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();

      final saves = <Future<void>>[];
      for (var step = 0; step < 20; step++) {
        saves
          ..add(settings.setChatFontScale(0.9 + step * 0.02))
          ..add(settings.setUsePureBackground(step.isEven));
      }
      await Future.wait(saves);

      final saved = jsonDecode(await settingsFile().readAsString());
      expect(saved['chatFontScale'], 1.28);
      expect(saved['usePureBackground'], isFalse);
      expect(File('${settingsFile().path}.tmp').existsSync(), isFalse);
    });

    test(
      'a leftover temp file from an interrupted write is replaced',
      () async {
        await settingsFile().writeAsString(jsonEncode({'themeMode': 'dark'}));
        await File('${settingsFile().path}.tmp').writeAsString('{"theme');

        final settings = AppSettingsController(dataDir: dataDir.path);
        await settings.load();
        expect(settings.themeMode, ThemeMode.dark);
        await settings.setLanguage(AppLanguage.english);

        final saved = jsonDecode(await settingsFile().readAsString());
        expect(saved['themeMode'], 'dark');
        expect(saved['language'], 'en');
      },
    );

    test('a failed save keeps the choice and later saves still run', () async {
      final blocker = File('${dataDir.path}/not_a_directory');
      await blocker.writeAsString('');
      final settings = AppSettingsController(dataDir: blocker.path);
      await settings.load();

      await expectLater(
        settings.setThemeMode(ThemeMode.dark),
        throwsA(isA<FileSystemException>()),
      );
      expect(settings.themeMode, ThemeMode.dark);

      await expectLater(
        settings.setUsePureBackground(true),
        throwsA(isA<FileSystemException>()),
      );
      expect(settings.themeMode, ThemeMode.dark);
      expect(settings.usePureBackground, isTrue);
    });
  });

  test(
    'unsaved changes last from a failed write to the next one that works',
    () async {
      final location = File('${dataDir.path}/not_a_directory');
      await location.writeAsString('');
      final settings = AppSettingsController(dataDir: location.path);
      await settings.load();
      expect(settings.hasUnsavedChanges, isFalse);

      await expectLater(
        settings.setThemeMode(ThemeMode.dark),
        throwsA(isA<FileSystemException>()),
      );
      await pumpEventQueue();
      expect(settings.hasUnsavedChanges, isTrue);

      await location.delete();
      await Directory(location.path).create();
      await settings.saveAgain();
      await pumpEventQueue();

      expect(settings.hasUnsavedChanges, isFalse);
      final saved = jsonDecode(
        await File('${location.path}/settings.json').readAsString(),
      );
      expect(saved['themeMode'], 'dark');
    },
  );

  test('my emoji are persisted in order and restored', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    settings.customEmoji.add(const [
      CustomEmoji('🇨🇳', label: 'home'),
      CustomEmoji('🇯🇵'),
    ]);
    settings.customEmoji.move('🇯🇵', 0);
    await settings.pendingSave;

    final saved = jsonDecode(await settingsFile().readAsString());
    expect(saved['customEmoji'], [
      {'emoji': '🇯🇵'},
      {'emoji': '🇨🇳', 'label': 'home'},
    ]);

    final restored = AppSettingsController(dataDir: dataDir.path);
    await restored.load();
    expect(restored.customEmoji.value, const [
      CustomEmoji('🇯🇵'),
      CustomEmoji('🇨🇳', label: 'home'),
    ]);
  });

  test('changing my emoji does not notify settings listeners', () async {
    final settings = AppSettingsController(dataDir: dataDir.path);
    await settings.load();
    var notified = 0;
    settings.addListener(() => notified++);

    settings.customEmoji.add(const [CustomEmoji('🇨🇳')]);
    await settings.pendingSave;
    expect(notified, 0);
  });

  test('a failed write of my emoji keeps them in memory', () async {
    final blocker = File('${dataDir.path}/not_a_directory');
    await blocker.writeAsString('');
    final settings = AppSettingsController(dataDir: blocker.path);
    await settings.load();

    settings.customEmoji.add(const [CustomEmoji('🇨🇳')]);
    await settings.pendingSave.then((_) {}, onError: (_) {});
    expect(settings.customEmoji.value, const [CustomEmoji('🇨🇳')]);
  });

  group('a damaged settings file', () {
    test('a wrongly typed key falls back alone', () async {
      await settingsFile().writeAsString(
        jsonEncode({
          'themeMode': 'dark',
          'usePureBackground': 'yes',
          'notifyMentionsOnly': true,
          'chatFontScale': 1.2,
          'lastLoginServer': 42,
          'customEmoji': [
            {'emoji': 5},
            {'emoji': '🇨🇳', 'label': 7},
          ],
        }),
      );

      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();

      expect(settings.themeMode, ThemeMode.dark);
      expect(settings.usePureBackground, isFalse);
      expect(settings.notifyMentionsOnly, isTrue);
      expect(settings.chatFontScale, 1.2);
      expect(settings.lastLoginServer, isNull);
      expect(settings.customEmoji.value, const [CustomEmoji('🇨🇳')]);
    });

    for (final content in ['{"themeMode": "dark"', '["themeMode"]', '']) {
      test('${jsonEncode(content)} resets every setting', () async {
        await settingsFile().writeAsString(content);

        final settings = AppSettingsController(dataDir: dataDir.path);
        await settings.load();

        expect(settings.hasLoaded, isTrue);
        for (final setting in AppSettingsController.descriptors) {
          expect(settings.valueOf(setting), setting.defaultValue);
        }
        expect(settings.customEmoji.value, isEmpty);
      });
    }

    test(
      'saving writes defaults for bad keys and keeps unknown ones',
      () async {
        await settingsFile().writeAsString(
          jsonEncode({
            'themeMode': 'dark',
            'usePureBackground': 'yes',
            'followSystemAccentColor': 'no',
            'someFutureSetting': {'nested': true},
          }),
        );
        final settings = AppSettingsController(dataDir: dataDir.path);
        await settings.load();

        await settings.setNotifyMentionsOnly(true);

        final saved = jsonDecode(await settingsFile().readAsString());
        expect(saved['themeMode'], 'dark');
        expect(saved['usePureBackground'], isFalse);
        expect(saved, isNot(contains('followSystemAccentColor')));
        expect(saved['notifyMentionsOnly'], isTrue);
        expect(saved['someFutureSetting'], {'nested': true});
      },
    );

    test('the retired Apple servers choice is dropped', () async {
      await settingsFile().writeAsString(
        jsonEncode({
          'themeMode': 'dark',
          'allowAppleSpeechServers': true,
          'someFutureSetting': 1,
        }),
      );
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();

      await settings.setNotifyMentionsOnly(true);

      final saved = jsonDecode(await settingsFile().readAsString());
      expect(saved, isNot(contains('allowAppleSpeechServers')));
      expect(saved['someFutureSetting'], 1);
      expect(saved['themeMode'], 'dark');
    });

    test('an unknown value JSON cannot encode does not block saving', () async {
      await settingsFile().writeAsString(
        '{"themeMode": "dark", "futureSetting": {"value": 1e999}}',
      );
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();

      await settings.setNotifyMentionsOnly(true);

      final saved = jsonDecode(await settingsFile().readAsString());
      expect(saved['themeMode'], 'dark');
      expect(saved['notifyMentionsOnly'], isTrue);
      expect(saved, isNot(contains('futureSetting')));
    });
  });

  group('every setting', () {
    final samples = <String, Object?>{
      'themeMode': ThemeMode.dark,
      'language': AppLanguage.simplifiedChinese,
      'accentColor': AppAccentColor.teal,
      'followSystemAccentColor': false,
      'usePureBackground': true,
      'chatFontScale': 1.2,
      'notificationsEnabled': false,
      'notifyWhenAppInForeground': false,
      'notifyMentionsOnly': true,
      'playChatSounds': false,
      'treatMessagesAsMarkdown': true,
      'sendMessageShortcut': SendMessageShortcut.primaryModifierEnter,
      'showDeletedMessages': false,
      'animateMessageDeletion': false,
      'autoplayAnimations': false,
      'useServerMessageSearch': false,
      'hideUnknownEvents': true,
      'playVoiceMessagesInSequence': false,
      'keepVoicePlayingOutsideRoom': false,
      'voicePlaybackSpeed': VoicePlaybackSpeed.fast,
      'emojiSkinTone': EmojiSkinTone.dark,
      'doubleTapReactionEnabled': false,
      'doubleTapReactionEmoji': '🎉',
      'shareOnlineStatus': false,
      'sendReadReceipts': false,
      'sendTypingNotifications': false,
      'linkPreviewsInEncryptedRooms': true,
      'linkPreviewsInUnencryptedRooms': false,
      'showMoreErrorMessages': true,
      'developerOptionsEnabled': true,
      'callsEnabled': true,
      'pushProviderId': PushProviderKind.disabled,
      'lastLoginServer': 'example.org',
    };
    Map<String, Object?> encodedSamples() => {
      for (final setting in AppSettingsController.descriptors)
        setting.key: setting.encode(samples[setting.key]),
    };

    test('has a non-default sample', () {
      expect(
        samples.keys.toSet(),
        AppSettingsController.descriptors.map((setting) => setting.key).toSet(),
      );
      for (final setting in AppSettingsController.descriptors) {
        expect(
          samples[setting.key],
          isNot(setting.defaultValue),
          reason: setting.key,
        );
      }
    });

    for (final setting in AppSettingsController.descriptors) {
      test('${setting.key} survives encoding and decoding', () {
        final sample = samples[setting.key];
        final json = jsonDecode(jsonEncode(setting.encode(sample)));
        expect(setting.decode(json), sample);
      });

      test('${setting.key} falls back alone when malformed', () async {
        await settingsFile().writeAsString(
          jsonEncode({
            ...encodedSamples(),
            setting.key: {'malformed': true},
          }),
        );

        final settings = AppSettingsController(dataDir: dataDir.path);
        await settings.load();

        for (final other in AppSettingsController.descriptors) {
          expect(
            settings.valueOf(other),
            other == setting ? other.defaultValue : samples[other.key],
            reason: other.key,
          );
        }
      });
    }
  });
}
