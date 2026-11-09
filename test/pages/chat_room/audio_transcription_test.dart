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

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async => NativeCommandResult(
    ok: true,
    error: null,
    json: name == 'message_media_file'
        ? jsonEncode({'path': path, 'lease': 1})
        : null,
    bytes: null,
  );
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
  late AppSettingsController settings;
  late List<Map<Object?, Object?>> requests;
  late Future<Object?> Function() answer;
  var nextMessage = 0;

  ChatMessage nextVoice() => _voice('voice${nextMessage++}');

  setUp(() {
    dataDir = Directory.systemTemp.createTempSync('meteor_transcription_test');
    final audio = File('${dataDir.path}/voice.ogg')
      ..writeAsBytesSync([1, 2, 3]);
    MeteorNative.instanceForTesting = _MediaCacheNative(audio.path);
    settings = AppSettingsController(dataDir: dataDir.path);
    requests = [];
    answer = () async => {'text': 'hello', 'mayBeIncomplete': false};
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

  Future<void> pumpVoice(WidgetTester tester, ChatMessage message) async {
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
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

    test('keeps audio on the device by default', () async {
      expect((await request())['allowServer'], isFalse);
    });

    test('passes on the choice to allow servers', () async {
      await settings.setAllowAppleSpeechServers(true);
      expect((await request())['allowServer'], isTrue);
    });

    test('tells how long the message says the recording is', () async {
      expect((await request())['durationMillis'], 4000);
    });

    test('leaves the length out when the message has none', () async {
      await transcribeAudioForTesting(
        roomId: _roomId,
        message: _voice('voiceWithoutDuration', durationMillis: null),
        settings: settings,
      );
      expect(requests.last['durationMillis'], isNull);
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

  group('explains a failure where the transcript would be', () {
    for (final (code, text) in const [
      ('on_device_unsupported', 'on-device model for this language'),
      ('dictation_disabled', 'which is off in system settings'),
    ]) {
      testWidgets('$code leads to the setting', variant: _apple, (
        tester,
      ) async {
        answer = () async => throw PlatformException(code: code);
        final message = nextVoice();
        await pumpVoice(tester, message);

        await transcribe(tester, message);

        expect(find.textContaining(text), findsOneWidget);
        await tester.tap(find.text('Open settings'));
        await tester.pumpAndSettle();
        expect(find.byType(SpeechRecognitionSettingsPage), findsOneWidget);

        await tester.tap(find.byType(SwitchListTile));
        await tester.pump();
        expect(settings.allowAppleSpeechServers, isTrue);
      });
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

        expect(find.textContaining("doesn't support"), findsOneWidget);
        expect(find.text('Open settings'), findsNothing);
      },
    );
  });

  testWidgets('says when a transcript may be incomplete', variant: _apple, (
    tester,
  ) async {
    answer = () async => {'text': 'hello', 'mayBeIncomplete': true};
    final message = nextVoice();
    await pumpVoice(tester, message);

    await transcribe(tester, message);

    expect(find.text('hello'), findsOneWidget);
    expect(find.text('This transcript may be incomplete.'), findsOneWidget);
  });

  testWidgets('says nothing about a complete transcript', variant: _apple, (
    tester,
  ) async {
    final message = nextVoice();
    await pumpVoice(tester, message);

    await transcribe(tester, message);

    expect(find.text('hello'), findsOneWidget);
    expect(find.text('This transcript may be incomplete.'), findsNothing);
  });

  group('the server setting', () {
    final tile = find.text(
      'Use Apple servers for transcription',
      skipOffstage: false,
    );

    Future<void> pumpGeneralSettings(WidgetTester tester) async {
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
    }

    testWidgets('starts off on Apple platforms', variant: _apple, (
      tester,
    ) async {
      await pumpGeneralSettings(tester);
      await tester.scrollUntilVisible(tile, 300);
      final toggle = find.ancestor(
        of: tile,
        matching: find.byType(SwitchListTile, skipOffstage: false),
      );
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    });

    testWidgets(
      'is absent elsewhere',
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
      (tester) async {
        await pumpGeneralSettings(tester);
        await tester.scrollUntilVisible(
          find.byType(SegmentedButton<VoicePlaybackSpeed>),
          300,
        );
        expect(tile, findsNothing);
      },
    );
  });
}
