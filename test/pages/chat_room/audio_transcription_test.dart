import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';

const _roomId = '!room:localhost';
const _channel = MethodChannel('cc.lxy.meteor/audio_transcription');
final _apple = TargetPlatformVariant.only(TargetPlatform.macOS);

/// Serves every voice message from one real file, as Rust's media cache would.
class _MediaCacheNative extends MeteorNative {
  _MediaCacheNative(this.path) : super.forTesting();

  final String path;
  final List<String> commands = [];

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    commands.add(name);
    return NativeCommandResult(
      ok: true,
      error: null,
      json: name == 'message_media_file'
          ? jsonEncode({'path': path, 'lease': 1})
          : null,
      bytes: null,
    );
  }
}

/// Stands in for every file Dart opens, so a test sees which it touched.
class _WatchedFile implements File {
  _WatchedFile(this.path);

  @override
  final String path;

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('$path was opened in Dart');
}

ChatMessage _voice(String id, {int? durationMillis = 4000}) => ChatMessage(
  id: id,
  senderId: '@alice:localhost',
  senderName: 'Alice',
  body: '',
  content: AudioContent(
    ChatAudio(
      source: 'mxc://localhost/$id',
      mimeType: 'audio/ogg',
      duration: durationMillis == null
          ? null
          : Duration(milliseconds: durationMillis),
      size: 3,
      fileName: '$id.ogg',
    ),
    isVoiceMessage: true,
  ),
  timestamp: DateTime(2026),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dataDir;
  late File audio;
  late AppSettingsController settings;
  late List<Map<Object?, Object?>> requests;
  late Future<Object?> Function() answer;
  var nextMessage = 0;

  ChatMessage nextVoice() => _voice('voice${nextMessage++}');

  setUp(() {
    dataDir = Directory.systemTemp.createTempSync('meteor_transcription_test');
    audio = File('${dataDir.path}/voice.ogg')..writeAsBytesSync([1, 2, 3]);
    MeteorNative.instanceForTesting = _MediaCacheNative(audio.path);
    settings = AppSettingsController(dataDir: dataDir.path);
    requests = [];
    answer = () async => {'text': 'hello'};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) {
          requests.add(call.arguments as Map<Object?, Object?>);
          return answer();
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    clearAudioTranscriptionsForTesting();
    MeteorNative.instanceForTesting = null;
    settings.dispose();
    dataDir.deleteSync(recursive: true);
  });

  Future<void> pumpVoice(
    WidgetTester tester,
    ChatMessage message, {
    Locale locale = const Locale('en'),
  }) async {
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: locale,
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 360,
                child: audioMessageContentForTesting(
                  roomId: _roomId,
                  message: message,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> transcribe(WidgetTester tester, ChatMessage message) async {
    await tester.runAsync(
      () => transcribeAudioForTesting(
        roomId: _roomId,
        message: message,
        settings: settings,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
  }

  group('what the recognizer is asked for', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.macOS);
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    Future<Map<Object?, Object?>> request() async {
      await transcribeAudioForTesting(
        roomId: _roomId,
        message: nextVoice(),
        settings: settings,
      );
      return requests.last;
    }

    test('offers the recognizer no way off the device', () async {
      expect((await request()).keys, {
        'audioPath',
        'mimeType',
        'localeIdentifier',
      });
    });

    test('follows the language chosen in the app', () async {
      await settings.setLanguage(AppLanguage.english);
      expect((await request())['localeIdentifier'], 'en');
      await settings.setLanguage(AppLanguage.simplifiedChinese);
      expect((await request())['localeIdentifier'], 'zh-Hans');
    });

    test('falls back to the system language', () async {
      final dispatcher = TestWidgetsFlutterBinding.instance.platformDispatcher;
      dispatcher.localeTestValue = const Locale('ja', 'JP');
      addTearDown(dispatcher.clearLocaleTestValue);
      expect((await request())['localeIdentifier'], 'ja-JP');
    });
  });

  group('the recording', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.macOS);
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    test('is read by the recognizer from the cache, never by Dart', () async {
      final recording = File('${dataDir.path}/long voice.ogg');
      recording.openSync(mode: FileMode.write)
        ..truncateSync(8 << 30)
        ..closeSync();
      MeteorNative.instanceForTesting = _MediaCacheNative(recording.path);
      final openedInDart = <String>[];

      await IOOverrides.runZoned(
        () => transcribeAudioForTesting(
          roomId: _roomId,
          message: nextVoice(),
          settings: settings,
        ),
        createFile: (path) {
          openedInDart.add(path);
          return _WatchedFile(path);
        },
      );

      expect(openedInDart, isEmpty);
      expect(requests.single['audioPath'], recording.path);
      expect(requests.single.values, isNot(contains(isA<Uint8List>())));
    });

    test('stays leased until the recognizer is done with it', () async {
      final native = _MediaCacheNative(audio.path);
      MeteorNative.instanceForTesting = native;
      late List<String> commandsWhileRecognizing;
      answer = () async {
        commandsWhileRecognizing = [...native.commands];
        return {'text': 'hello'};
      };

      await transcribeAudioForTesting(
        roomId: _roomId,
        message: nextVoice(),
        settings: settings,
      );
      await pumpEventQueue();

      int outstanding(List<String> commands) =>
          commands.where((name) => name == 'message_media_file').length -
          commands.where((name) => name == 'message_media_file_release').length;
      expect(outstanding(commandsWhileRecognizing), 1);
      expect(outstanding(native.commands), 0);
    });
  });

  testWidgets(
    'a recording the recognizer cannot read is fetched again next time',
    variant: _apple,
    (tester) async {
      answer = () async => throw PlatformException(code: 'audio_unavailable');
      final message = nextVoice();
      await pumpVoice(tester, message);

      await transcribe(tester, message);

      expect(find.text('Audio could not be loaded.'), findsOneWidget);
      final key = MessageAudioRepository.instance.buildKey(
        _roomId,
        message.audio!.source,
      );
      expect(MessageAudioRepository.instance.cachedPathFor(key), isNull);
    },
  );

  group('explains a failure where the transcript would be', () {
    for (final (code, english, chinese) in const [
      (
        'on_device_unsupported',
        "This device doesn't support on-device transcription for this "
            'language.',
        '此设备不支持在本机转写这种语言。',
      ),
      (
        'dictation_disabled',
        'Transcribing on this device needs Dictation, which is off in system '
            'settings. You can turn it on there.',
        '在本机转写需要听写功能，但系统设置中已关闭听写。可以在系统设置中打开。',
      ),
    ]) {
      for (final (locale, text) in [
        (const Locale('en'), english),
        (const Locale('zh', 'Hans'), chinese),
      ]) {
        testWidgets(
          '$code in ${locale.toLanguageTag()} points nowhere but the device',
          variant: _apple,
          (tester) async {
            answer = () async => throw PlatformException(code: code);
            final message = nextVoice();
            await pumpVoice(tester, message, locale: locale);

            await transcribe(tester, message);

            expect(find.text(text), findsOneWidget);
            expect(find.byType(TextButton), findsNothing);
          },
        );
      }
    }

    testWidgets(
      'an unknown language has no setting to offer',
      variant: _apple,
      (tester) async {
        answer = () async =>
            throw PlatformException(code: 'language_unsupported');
        final message = nextVoice();
        await pumpVoice(tester, message);

        await transcribe(tester, message);

        expect(
          find.text("Speech recognition doesn't support this language."),
          findsOneWidget,
        );
        expect(find.byType(TextButton), findsNothing);
      },
    );
  });

  testWidgets(
    'a long transcript stands without a word on being incomplete',
    variant: _apple,
    (tester) async {
      answer = () async => {'text': 'hello', 'mayBeIncomplete': true};
      final message = _voice('longVoice', durationMillis: 5 * 60 * 1000);
      await pumpVoice(tester, message);

      await transcribe(tester, message);

      expect(find.text('hello'), findsOneWidget);
      expect(find.textContaining('incomplete'), findsNothing);
    },
  );

  testWidgets(
    'the settings offer no Apple servers for transcription',
    variant: _apple,
    (tester) async {
      await tester.pumpWidget(
        AppSettingsScope(
          controller: settings,
          child: MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: appLocalizationsDelegates,
            supportedLocales: appSupportedLocales,
            home: generalSettingsPageForTesting(),
          ),
        ),
      );
      await tester.scrollUntilVisible(
        find.byType(SegmentedButton<VoicePlaybackSpeed>),
        300,
      );

      expect(
        find.textContaining('Apple servers', skipOffstage: false),
        findsNothing,
      );
    },
  );
}
