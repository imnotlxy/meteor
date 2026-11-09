import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/theme/app_fonts.dart';

void main() {
  group('fontconfigLanguage', () {
    test('uses the locale territory', () {
      expect(fontconfigLanguage(const Locale('en', 'US'), const []), 'en-us');
    });

    test('borrows the territory from a system locale of the language', () {
      expect(
        fontconfigLanguage(
          const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
          const [Locale('en', 'GB'), Locale('zh', 'CN')],
        ),
        'zh-cn',
      );
    });

    test('falls back to the bare language', () {
      expect(
        fontconfigLanguage(const Locale('en'), const [Locale('zh', 'CN')]),
        'en',
      );
    });
  });

  group('resolveLinuxFonts', () {
    test('uses the families fc-match reports', () async {
      final queries = <(String, String?)>[];
      final fonts = await resolveLinuxFonts(
        'zh-cn',
        start: (executable, arguments, {environment}) async {
          expect(executable, 'fc-match');
          final pattern = arguments.last;
          queries.add((pattern, environment?['FC_LANG']));
          final family = switch (pattern) {
            'sans-serif:lang=zh-cn' => 'Noto Sans CJK SC',
            'emoji' => 'Twemoji',
            'monospace:lang=en' => 'Iosevka',
            'monospace:lang=zh-cn' => 'Noto Sans Mono CJK SC',
            _ => '',
          };
          return _FakeProcess.exited(0, '$family\n');
        },
      );
      expect(
        queries,
        unorderedEquals([
          ('sans-serif:lang=zh-cn', 'zh-cn'),
          ('emoji', 'zh-cn'),
          ('monospace:lang=en', 'en'),
          ('monospace:lang=zh-cn', 'zh-cn'),
        ]),
      );
      expect(
        fonts,
        const AppFonts(
          text: 'Noto Sans CJK SC',
          emoji: 'Twemoji',
          monospace: 'Iosevka',
          monospaceFallback: ['Noto Sans Mono CJK SC'],
        ),
      );
    });

    // What fontconfig answers on a desktop with DejaVu and Noto CJK: for a
    // CJK language the language outranks the `monospace` alias, and for a
    // bare `zh` even a proportional CJK font comes first.
    for (final (language, languageMonospace) in [
      ('zh', 'Noto Sans CJK JP'),
      ('zh-cn', 'Noto Sans Mono CJK SC'),
      ('ja-jp', 'Noto Sans Mono CJK JP'),
    ]) {
      test('code in $language stays in the Latin monospace font', () async {
        final fonts = await resolveLinuxFonts(
          language,
          start: (_, arguments, {environment}) async {
            final pattern = arguments.last;
            final latin = environment?['FC_LANG'] == 'en';
            final family = switch (pattern) {
              'monospace:lang=en' when latin => 'DejaVu Sans Mono',
              'monospace:lang=en' => languageMonospace,
              _ when pattern.startsWith('monospace') => languageMonospace,
              _ => 'Noto Sans CJK SC',
            };
            return _FakeProcess.exited(0, '$family\n');
          },
        );
        expect(fonts.monospace, 'DejaVu Sans Mono');
        expect(fonts.monospaceFallback, [languageMonospace]);
      });
    }

    test('an English app needs no fallback for code', () async {
      final fonts = await resolveLinuxFonts(
        'en-us',
        start: (_, arguments, {environment}) async => _FakeProcess.exited(
          0,
          arguments.last.startsWith('monospace') ? 'DejaVu Sans Mono' : 'X',
        ),
      );
      expect(fonts.monospace, 'DejaVu Sans Mono');
      expect(fonts.monospaceFallback, isEmpty);
    });

    test('keeps the defaults without fc-match', () async {
      final fonts = await resolveLinuxFonts(
        'en',
        start: (executable, arguments, {environment}) =>
            Future.error(ProcessException(executable, arguments)),
      );
      expect(
        fonts,
        const AppFonts(emoji: 'Noto Color Emoji', monospace: 'monospace'),
      );
    });

    test('keeps the defaults when fc-match fails', () async {
      final fonts = await resolveLinuxFonts(
        'en',
        start: (_, _, {environment}) async => _FakeProcess.exited(1, ''),
      );
      expect(fonts.text, isNull);
      expect(fonts.emoji, 'Noto Color Emoji');
    });

    test('kills a hanging fc-match and keeps the defaults', () async {
      final processes = <String, _FakeProcess>{};
      final fonts = await resolveLinuxFonts(
        'en',
        timeout: const Duration(milliseconds: 20),
        start: (_, arguments, {environment}) async {
          final pattern = arguments.last;
          return processes[pattern] = pattern == 'emoji'
              ? _FakeProcess.exited(0, 'Twemoji\n')
              : _FakeProcess.hanging();
        },
      );
      expect(fonts, const AppFonts(emoji: 'Twemoji', monospace: 'monospace'));
      expect(processes['sans-serif:lang=en']!.killed, isTrue);
      expect(processes['monospace:lang=en']!.killed, isTrue);
      expect(processes['emoji']!.killed, isFalse);
    });

    test('kills a real process that outlives the timeout', () async {
      final processes = <Process>[];
      final stopwatch = Stopwatch()..start();
      final fonts = await resolveLinuxFonts(
        'en',
        timeout: const Duration(milliseconds: 100),
        start: (_, _, {environment}) async {
          final process = await Process.start('sleep', ['30']);
          processes.add(process);
          return process;
        },
      );
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(fonts, AppFonts.platformDefault(TargetPlatform.linux));
      final exitCodes = await Future.wait(
        processes.map((process) => process.exitCode),
      ).timeout(const Duration(seconds: 5));
      expect(exitCodes, everyElement(-ProcessSignal.sigkill.signalNumber));
    }, skip: Platform.isLinux ? false : 'Needs the sleep command');

    test('kills an fc-match that starts after the timeout', () async {
      final started = Completer<Process>();
      final process = _FakeProcess.hanging();
      final fonts = await resolveLinuxFonts(
        'en',
        timeout: const Duration(milliseconds: 20),
        start: (_, arguments, {environment}) => arguments.last == 'emoji'
            ? started.future
            : Future.value(_FakeProcess.exited(1, '')),
      );
      expect(fonts.emoji, 'Noto Color Emoji');
      started.complete(process);
      await pumpEventQueue();
      expect(process.killed, isTrue);
    });
  });

  test('platform defaults name a real monospace family', () {
    expect(AppFonts.platformDefault(TargetPlatform.macOS).monospace, 'Menlo');
    expect(AppFonts.platformDefault(TargetPlatform.iOS).monospace, 'Menlo');
    expect(
      AppFonts.platformDefault(TargetPlatform.windows).monospace,
      'Consolas',
    );
    expect(
      AppFonts.platformDefault(TargetPlatform.android).monospace,
      'monospace',
    );
    expect(
      AppFonts.platformDefault(TargetPlatform.linux).monospaceFallback,
      isEmpty,
    );
  });

  group('monospaceStyle', () {
    const fonts = AppFonts(
      text: 'Noto Sans CJK SC',
      emoji: 'Noto Color Emoji',
      monospace: 'DejaVu Sans Mono',
      monospaceFallback: ['Noto Sans Mono CJK SC'],
    );

    test('falls back to the language font, then emoji, on Linux', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final style = fonts.monospaceStyle(const TextStyle(fontSize: 12));
      expect(style.fontFamily, 'DejaVu Sans Mono');
      expect(style.fontFamilyFallback, [
        'Noto Sans Mono CJK SC',
        'Noto Color Emoji',
      ]);
      expect(style.fontSize, 12);
    });

    test('keeps the inherited fallback without a language font', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final style = fonts
          .copyWith(monospaceFallback: [])
          .monospaceStyle(const TextStyle());
      expect(style.fontFamilyFallback, ['Noto Color Emoji']);
    });
  });

  test('platform defaults name the color emoji font', () {
    expect(
      AppFonts.platformDefault(TargetPlatform.macOS).emoji,
      'Apple Color Emoji',
    );
    expect(
      AppFonts.platformDefault(TargetPlatform.iOS).emoji,
      'Apple Color Emoji',
    );
    expect(
      AppFonts.platformDefault(TargetPlatform.windows).emoji,
      'Segoe UI Emoji',
    );
    expect(
      AppFonts.platformDefault(TargetPlatform.android).emoji,
      'Noto Color Emoji',
    );
  });
}

/// A [Process] that has exited with fixed output, or never exits until
/// killed.
class _FakeProcess implements Process {
  _FakeProcess.exited(int exitCode, String output)
    : _exitCode = Completer()..complete(exitCode),
      _stdout = StreamController()
        ..add(utf8.encode(output))
        ..close();

  _FakeProcess.hanging()
    : _exitCode = Completer(),
      _stdout = StreamController();

  final Completer<int> _exitCode;
  final StreamController<List<int>> _stdout;
  var killed = false;

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  Future<int> get exitCode => _exitCode.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (_exitCode.isCompleted) {
      return false;
    }
    killed = true;
    _exitCode.complete(-9);
    unawaited(_stdout.close());
    return true;
  }

  @override
  int get pid => 0;

  @override
  IOSink get stdin => throw UnimplementedError();
}
