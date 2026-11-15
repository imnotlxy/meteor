// The adb server on the Mac is shared, so a run on the Android emulator may
// remove only the reverse forwards it made itself, and only while they still
// lead where it made them lead. tool/e2e/android/emulator.sh and
// tool/e2e/remote/launcher.dart are checked here against an adb and an ssh
// of their own.

@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

late Directory _home;
late Directory _bin;

const _serial = 'emulator-5554';

File get _reverses => File('${_home.path}/reverses');

/// Lines of `<device port> <target>`, as `adb reverse --list` has them after
/// its transport.
List<String> get _forwards => [
  for (final line in _reverses.readAsLinesSync())
    if (line.isNotEmpty) line.split(' ').skip(1).join(' '),
];

void _setForwards(List<String> forwards) => _reverses.writeAsStringSync(
  [for (final forward in forwards) 'host-1 $forward\n'].join(),
);

const _adb = r'''#!/usr/bin/env bash
reverses=$HOME/reverses
if [ "$1" = devices ]; then
  printf 'List of devices attached\nemulator-5554\tdevice\n\n'
  exit
fi
[ "$1" = -s ] && [ "$2" = emulator-5554 ] || exit 1
shift 2
case "$1 $2" in
  "shell getprop") echo test-avd ;;
  "wait-for-device shell") ;;
  "shell cat") ;;
  "reverse --list") cat "$reverses" ;;
  "reverse --no-rebind")
    awk -v forward="$3" '$2 == forward { exit 1 }' "$reverses" || exit 1
    echo "host-1 $3 $4" >>"$reverses"
    ;;
  "reverse --remove")
    awk -v forward="$3" '$2 != forward' "$reverses" >"$reverses.new"
    mv "$reverses.new" "$reverses"
    ;;
  *) exit 1 ;;
esac
''';

/// Runs what reaches the other machine here, and answers the control
/// commands of a master connection, whose remote forwards all get port 50000.
const _ssh = r'''#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case $1 in
    -F | -o | -S) shift 2 ;;
    -O)
      [ "$2" = forward ] && echo 50000
      exit 0
      ;;
    e2e) shift; exec bash -c "$*" ;;
    *) exit 1 ;;
  esac
done
''';

Map<String, String> get _environment => {
  'HOME': _home.path,
  'TMPDIR': _home.path,
  'AGENT_DEVICE_STATE_DIR': '${_home.path}/agent-device',
  'PATH': '${_bin.path}:${Platform.environment['PATH']}',
};

Future<void> _install(String name, String script) async {
  final file = File('${_bin.path}/$name')..writeAsStringSync(script);
  expect((await Process.run('chmod', ['+x', file.path])).exitCode, 0);
}

/// A process whose first line of output is [_firstLine].
class _Run {
  _Run(this.process) {
    process.stderr.transform(utf8.decoder).listen(_stderr.write);
    _firstLine = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
  }

  final Process process;
  final _stderr = StringBuffer();
  late final Future<String> _firstLine;

  Future<String> get firstLine => _firstLine;
  String get stderr => _stderr.toString();
}

Future<_Run> _emulator() async => _Run(
  await Process.start('bash', [
    '-c',
    File('tool/e2e/android/emulator.sh').readAsStringSync(),
    'emulator.sh',
    'test-avd',
  ], environment: _environment),
);

/// The emulator's script, once ready, and the record it made.
Future<(_Run, File)> _readyEmulator() async {
  final run = await _emulator();
  final [ready, serial, record] = (await run.firstLine).split(' ');
  expect(ready, 'ready', reason: run.stderr);
  expect(serial, _serial);
  return (run, File(record));
}

void main() {
  setUp(() async {
    _home = Directory.systemTemp.createTempSync('meteor-android-reverse-');
    _bin = Directory('${_home.path}/bin')..createSync();
    _setForwards([]);
    await _install('adb', _adb);
    await _install('ssh', _ssh);
  });

  tearDown(() => _home.deleteSync(recursive: true));

  group('the emulator script', () {
    void madeDuringTheRun(File record) {
      record.writeAsStringSync('tcp:61000 tcp:50000\ntcp:61002 tcp:50002\n');
      _setForwards([
        'tcp:5037 tcp:5037',
        'tcp:61000 tcp:50000',
        'tcp:61001 tcp:6000',
        'tcp:61002 tcp:7000',
      ]);
    }

    const leftAlone = [
      'tcp:5037 tcp:5037',
      'tcp:61001 tcp:6000',
      'tcp:61002 tcp:7000',
    ];

    test('removes only the recorded forwards that still lead to their '
        'target once its input ends', () async {
      final (run, record) = await _readyEmulator();
      madeDuringTheRun(record);

      await run.process.stdin.close();

      expect(await run.process.exitCode, 0, reason: run.stderr);
      expect(_forwards, leftAlone);
      expect(record.existsSync(), isFalse);
    });

    test('removes the same when it is stopped', () async {
      final (run, record) = await _readyEmulator();
      madeDuringTheRun(record);

      run.process.kill();

      expect(await run.process.exitCode, 143, reason: run.stderr);
      expect(_forwards, leftAlone);
      expect(record.existsSync(), isFalse);
    });
  });

  group('the launcher', () {
    late File record;

    Future<_Run> launcher() async {
      record = File('${_home.path}/record')..writeAsStringSync('');
      final dart = [
        Platform.environment['FLUTTER_ROOT']!,
        'bin',
        'dart',
      ].join(Platform.pathSeparator);
      final work = Directory('${_home.path}/work')..createSync();
      return _Run(
        await Process.start(dart, [
          'tool/e2e/remote/launcher.dart',
          '${_home.path}/control',
          'secret',
          '${_home.path}/continuwuity',
          work.path,
          work.path,
          _serial,
          record.path,
        ], environment: _environment),
      );
    }

    test('records the forward it made and removes it at the end', () async {
      final run = await launcher();
      expect(await run.firstLine, '61000', reason: run.stderr);
      expect(_forwards, ['tcp:61000 tcp:50000']);
      expect(record.readAsLinesSync(), ['tcp:61000 tcp:50000']);

      await run.process.stdin.close();

      expect(await run.process.exitCode, 0, reason: run.stderr);
      expect(_forwards, isEmpty);
      expect(record.readAsStringSync(), isEmpty);
    });

    test('leaves the port alone once it leads somewhere else', () async {
      final run = await launcher();
      expect(await run.firstLine, '61000', reason: run.stderr);
      _setForwards(['tcp:61000 tcp:7000']);

      await run.process.stdin.close();

      expect(await run.process.exitCode, 0, reason: run.stderr);
      expect(_forwards, ['tcp:61000 tcp:7000']);
      expect(record.readAsStringSync(), isEmpty);
    });
  });
}
