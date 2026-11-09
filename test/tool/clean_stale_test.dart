// `just clean-stale` deletes build output, so what it must never delete is
// checked here on a throwaway checkout with a copy of the script.

@TestOn('linux')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _unit = 'foo-0123456789abcdef';

late Directory _root;
late Directory _checkout;
late Directory _outside;

String _in(Directory directory, String path) => '${directory.path}/$path';

void _write(String path) {
  File(path)
    ..createSync(recursive: true)
    ..writeAsStringSync('x');
}

/// Makes everything under each path look last used three days ago.
Future<void> _age(List<String> paths) async {
  final result = await Process.run('python3', [
    '-c',
    '''
import os, sys, time
then = time.time() - 3 * 86400
for top in sys.argv[1:]:
    for root, dirs, files in os.walk(top):
        for name in dirs + files:
            os.utime(os.path.join(root, name), (then, then), follow_symlinks=False)
    os.utime(top, (then, then), follow_symlinks=False)
''',
    ...paths,
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
}

Future<ProcessResult> _clean([List<String> arguments = const []]) =>
    Process.run('python3', [
      _in(_checkout, 'tool/clean_stale.py'),
      ...arguments,
    ]);

/// A cargo unit with its fingerprint and artifact, used three days ago.
Future<List<String>> _staleUnit(String build) async {
  final fingerprint = '$build/.fingerprint/$_unit/lib-foo';
  final artifact = '$build/deps/lib$_unit.rlib';
  _write(fingerprint);
  _write(artifact);
  await _age(['$build/.fingerprint/$_unit', artifact]);
  return [fingerprint, artifact];
}

void main() {
  setUp(() {
    _root = Directory.systemTemp.createTempSync('meteor-clean-stale-test-');
    _checkout = Directory(_in(_root, 'checkout'))..createSync();
    _outside = Directory(_in(_root, 'outside'))..createSync();
    Directory(_in(_checkout, 'tool')).createSync();
    File('tool/clean_stale.py').copySync(_in(_checkout, 'tool/clean_stale.py'));
  });

  tearDown(() => _root.deleteSync(recursive: true));

  test('deletes a unit no build used, even after a dry run looked at it, and '
      'keeps one a build used', () async {
    final stale = await _staleUnit(_in(_checkout, 'target/debug'));
    _write(_in(_checkout, 'target/debug/.fingerprint/bar-0123456789abcdee/x'));
    _write(_in(_checkout, 'target/debug/deps/libbar-0123456789abcdee.rlib'));

    final dryRun = await _clean(['--dry-run']);
    final keptByDryRun = [for (final path in stale) File(path).existsSync()];
    final result = await _clean();

    expect(dryRun.stdout, contains('target/debug: unused units: 2 entries'));
    expect(keptByDryRun, everyElement(isTrue));
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    for (final path in stale) {
      expect(File(path).existsSync(), isFalse, reason: path);
    }
    expect(
      File(_in(_checkout, 'target/debug/deps/libbar-0123456789abcdee.rlib'))
          .existsSync(),
      isTrue,
    );
  });

  for (final (link, under) in [
    ('target', 'target/debug'),
    ('target/debug', 'target/debug'),
    ('target/debug/deps', 'target/debug'),
    ('target/debug/.fingerprint', 'target/debug'),
  ]) {
    test('leaves the outside alone when $link links out', () async {
      final stale = await _staleUnit(_in(_outside, under));
      final linkPath = _in(_checkout, link);
      final target = _in(_outside, link);
      if (link != under) {
        Directory(_in(_checkout, under)).createSync(recursive: true);
        _write(_in(_checkout, '$under/.fingerprint/.keep'));
      }
      Directory(linkPath).parent.createSync(recursive: true);
      if (Directory(linkPath).existsSync()) {
        Directory(linkPath).deleteSync(recursive: true);
      }
      Link(linkPath).createSync(target);

      final result = await _clean();

      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('is a link or leads out of'));
      for (final path in stale) {
        expect(File(path).existsSync(), isTrue, reason: path);
      }
    });
  }

  for (final link in ['.dart_tool/flutter_build', 'build/e2e']) {
    test('leaves the outside alone when $link links out', () async {
      final stale = _in(_outside, '$link/old/file');
      _write(stale);
      await _age([_in(_outside, '$link/old')]);
      Directory(_in(_checkout, link)).parent.createSync(recursive: true);
      Link(_in(_checkout, link)).createSync(_in(_outside, link));

      final result = await _clean();

      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('is a link or leads out of'));
      expect(File(stale).existsSync(), isTrue);
    });
  }

  test('deletes an unused Flutter configuration only when no process is in '
      'the checkout', () async {
    final configuration = _in(_checkout, '.dart_tool/flutter_build/abc');
    _write('$configuration/app.dill');
    await _age([configuration]);
    final process = await Process.start(
      'cat',
      [],
      workingDirectory: _checkout.path,
    );

    final whileBuilding = await _clean();
    process.kill();
    await process.exitCode;
    final afterwards = await _clean();

    expect(whileBuilding.exitCode, 0, reason: '${whileBuilding.stderr}');
    expect(whileBuilding.stdout, contains('${process.pid} cat'));
    expect(afterwards.exitCode, 0);
    expect(Directory(configuration).existsSync(), isFalse);
    expect(
      Directory(_in(_checkout, '.dart_tool/flutter_build'))
          .listSync()
          .map((entry) => entry.path),
      isEmpty,
    );
  });

  test('refuses where reading a file leaves no trace', () async {
    final result = await Process.run('python3', [
      '-c',
      '''
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import clean_stale
# What a noatime mount does: the read happens, its time is not recorded.
Path.read_bytes = lambda self: b''
clean_stale.require_read_times(Path(sys.argv[2]))
''',
      _in(_checkout, 'tool'),
      _root.path,
    ]);

    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('does not record reads'));
  });
}
