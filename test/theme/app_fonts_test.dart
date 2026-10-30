import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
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
      final patterns = <String>[];
      final fonts = await resolveLinuxFonts(
        'zh-cn',
        start: (executable, arguments, {environment}) async {
          expect(executable, 'fc-match');
          expect(environment, {'FC_LANG': 'zh-cn'});
          final pattern = arguments.last;
          patterns.add(pattern);
          final family = switch (pattern) {
            'sans-serif:lang=zh-cn' => 'Noto Sans CJK SC',
            'emoji' => 'Twemoji',
            'monospace' => 'Iosevka',
            _ => '',
          };
          return _FakeProcess.exited(0, '$family\n');
        },
      );
      expect(
        patterns,
        unorderedEquals(['sans-serif:lang=zh-cn', 'emoji', 'monospace']),
      );
      expect(
        fonts,
        const AppFonts(
          text: 'Noto Sans CJK SC',
          emoji: 'Twemoji',
          monospace: 'Iosevka',
        ),
      );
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
      expect(processes['monospace']!.killed, isTrue);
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
