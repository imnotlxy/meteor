// tool/e2e/macos/hold.sh takes over a ~/gui.lock that the Mac's desktop users
// share, so when it takes over a lock and when it leaves one alone is
// checked here, with the same script and a home directory of its own.

@TestOn('linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

late Directory _home;
late Directory _bin;

final _script = File('tool/e2e/macos/hold.sh').readAsStringSync();

Directory get _lock => Directory('${_home.path}/gui.lock');
File get _holder => File('${_lock.path}/meteor-e2e-holder');

/// A run of the script, as tool/e2e/remote.sh starts it.
class _Hold {
  _Hold._(this.process) {
    process.stderr.transform(utf8.decoder).listen(_stderr.write);
    _lines = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter());
  }

  final Process process;
  final _stderr = StringBuffer();
  late final Stream<String> _lines;

  /// With [command], the script runs that under the lock.
  static Future<_Hold> start([List<String> command = const []]) async =>
      _Hold._(
        await Process.start(
          'bash',
          [
            '-c',
            _script,
            if (command.isNotEmpty) ...['hold.sh', ...command],
          ],
          environment: {
            'HOME': _home.path,
            'PATH': '${_bin.path}:${Platform.environment['PATH']}',
          },
        ),
      );

  /// Whether it took the lock.
  Future<bool> get ready async =>
      await _lines.cast<String?>().firstWhere(
        (_) => true,
        orElse: () => null,
      ) ==
      'ready';

  Future<int> end() async {
    await process.stdin.close();
    return process.exitCode;
  }

  String get stderr => _stderr.toString();
}

Future<String> _bootId() =>
    File('/proc/sys/kernel/random/boot_id').readAsString();

Future<String> _started(int pid) async {
  final result = await Process.run(
    'ps',
    ['-o', 'lstart=', '-p', '$pid'],
    environment: {'LC_ALL': 'C', 'TZ': 'UTC0'},
  );
  expect(result.exitCode, 0);
  return (result.stdout as String).trim().split(RegExp(r'\s+')).join(' ');
}

void _writeHolder({
  required String boot,
  required int pid,
  required String start,
}) {
  _lock.createSync();
  _holder.writeAsStringSync(
    'tool/e2e/macos/hold.sh\n${boot.trim()}\n$pid\n$start',
  );
}

void main() {
  setUp(() async {
    _home = Directory.systemTemp.createTempSync('meteor-gui-lock-test-');
    _bin = Directory('${_home.path}/bin')..createSync();
    // caffeinate -d -u -w <pid> waits for that process to end.
    final caffeinate = File('${_bin.path}/caffeinate')
      ..writeAsStringSync('#!/bin/sh\nexec tail -f /dev/null --pid="\$4"\n');
    expect((await Process.run('chmod', ['+x', caffeinate.path])).exitCode, 0);
  });

  tearDown(() => _home.deleteSync(recursive: true));

  test('holds the lock until its input ends, and keeps others out', () async {
    final first = await _Hold.start();
    expect(await first.ready, isTrue, reason: first.stderr);
    expect(_holder.readAsStringSync(), contains('\n${first.process.pid}\n'));

    final second = await _Hold.start();
    expect(await second.ready, isFalse);
    expect(await second.end(), 75);
    expect(_holder.existsSync(), isTrue);

    expect(await first.end(), 0);
    expect(_lock.existsSync(), isFalse);
  });

  test('runs a command under the lock, which says when it is ready, and '
      'ends with it', () async {
    final hold = await _Hold.start([
      'bash',
      '-c',
      'test -f "\$HOME/gui.lock/meteor-e2e-holder" || exit 1; '
          'echo ready; cat >/dev/null; exit 7',
    ]);
    expect(await hold.ready, isTrue, reason: hold.stderr);
    expect(await hold.end(), 7);
    expect(_lock.existsSync(), isFalse);

    final refused = await _Hold.start(['bash', '-c', 'exit 75']);
    expect(await refused.ready, isFalse);
    expect(await refused.end(), 75);
    expect(_lock.existsSync(), isFalse);
  });

  test('leaves alone a lock that does not say who holds it', () async {
    _lock.createSync();
    File('${_lock.path}/note').writeAsStringSync('mine');

    final hold = await _Hold.start();

    expect(await hold.ready, isFalse);
    expect(await hold.end(), 75);
    expect(File('${_lock.path}/note').readAsStringSync(), 'mine');
    expect(_lock.listSync(), hasLength(1));
  });

  test('takes over the lock of a run that was killed', () async {
    final killed = await _Hold.start();
    expect(await killed.ready, isTrue, reason: killed.stderr);
    killed.process.kill(ProcessSignal.sigkill);
    await killed.process.exitCode;
    expect(_holder.existsSync(), isTrue);

    final next = await _Hold.start();

    expect(await next.ready, isTrue, reason: next.stderr);
    expect(next.stderr, contains('taking over'));
    expect(_holder.readAsStringSync(), contains('\n${next.process.pid}\n'));
    expect(await next.end(), 0);
    expect(_lock.existsSync(), isFalse);
  });

  test('takes over a lock held before a restart or by a process whose pid '
      'another one has now, and not one whose holder still runs', () async {
    final boot = await _bootId();
    final start = await _started(pid);

    _writeHolder(boot: 'before the restart', pid: pid, start: start);
    var hold = await _Hold.start();
    expect(await hold.ready, isTrue, reason: hold.stderr);
    expect(await hold.end(), 0);

    _writeHolder(boot: boot, pid: pid, start: 'Thu Jan  1 00:00:00 1970');
    hold = await _Hold.start();
    expect(await hold.ready, isTrue, reason: hold.stderr);
    expect(await hold.end(), 0);

    _writeHolder(boot: boot, pid: pid, start: start);
    hold = await _Hold.start();
    expect(await hold.ready, isFalse, reason: hold.stderr);
    expect(await hold.end(), 75);
    expect(_holder.readAsStringSync(), contains('\n$pid\n'));
  });

  test('does not remove the lock once someone else took it over', () async {
    final hold = await _Hold.start();
    expect(await hold.ready, isTrue, reason: hold.stderr);
    _writeHolder(boot: await _bootId(), pid: pid, start: await _started(pid));

    expect(await hold.end(), 0);

    expect(_holder.readAsStringSync(), contains('\n$pid\n'));
  });
}
