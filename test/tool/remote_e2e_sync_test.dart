// tool/e2e/remote/sync.sh removes files from another machine's copy of the
// checkout, so what it removes, and what it must never remove, is checked
// here with a throwaway checkout and a copy on this machine.

@TestOn('linux')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

late Directory _root;
late Directory _checkout;
late Directory _copy;
late Directory _outside;

final _script = File('tool/e2e/remote/sync.sh').absolute.path;

String _in(Directory directory, String path) => '${directory.path}/$path';

void _write(Directory directory, String path, [String content = 'x']) {
  File(_in(directory, path))
    ..createSync(recursive: true)
    ..writeAsStringSync(content);
}

bool _exists(Directory directory, String path) =>
    FileSystemEntity.typeSync(_in(directory, path), followLinks: false) !=
    FileSystemEntityType.notFound;

Future<void> _git(List<String> arguments) async {
  final result = await Process.run('git', [
    '-c',
    'user.name=test',
    '-c',
    'user.email=test@example.invalid',
    ...arguments,
  ], workingDirectory: _checkout.path);
  expect(result.exitCode, 0, reason: '${result.stderr}');
}

Future<ProcessResult> _sync({List<String> there = const ['bash', '-c']}) async {
  final result = await _trySync(there: there);
  expect(result.exitCode, 0, reason: '${result.stderr}');
  return result;
}

Future<ProcessResult> _trySync({List<String> there = const ['bash', '-c']}) =>
    Process.run('bash', [
      _script,
      _copy.path,
      '--',
      ...there,
    ], workingDirectory: _checkout.path);

/// A command for the other side whose PATH has only what a machine without
/// GNU coreutils' sha1sum offers, and shasum only if [withShasum].
Future<List<String>> _thereWithout({required bool withShasum}) async {
  final bin = Directory(_in(_root, 'bin'))..createSync();
  for (final tool in [
    'awk',
    'bash',
    'cat',
    'dirname',
    'grep',
    'mkdir',
    'mv',
    'rm',
    'rmdir',
    'sort',
    'tar',
    'tr',
    'xargs',
    if (withShasum) 'shasum',
  ]) {
    final found = await Process.run('bash', ['-c', 'command -v $tool']);
    expect(found.exitCode, 0, reason: '$tool not found here');
    Link(_in(bin, tool)).createSync((found.stdout as String).trim());
  }
  return ['env', 'PATH=${bin.path}', 'bash', '-c'];
}

File get _record => File(_in(_copy, 'build/e2e/sync/synced'));
File get _windowsRecord => File(_in(_copy, 'build/e2e/windows/sync/synced'));

void main() {
  setUp(() async {
    _root = Directory.systemTemp.createTempSync('meteor-remote-sync-test-');
    _checkout = Directory(_in(_root, 'checkout'))..createSync();
    _copy = Directory(_in(_root, 'copy'))..createSync();
    _outside = Directory(_in(_root, 'outside'))..createSync();
    await _git(['init', '-q']);
    _write(_checkout, '.gitignore', 'build/\n');
    _write(_checkout, 'src/lib.rs', 'mod foo;');
    _write(_checkout, 'src/foo.rs', 'fn foo() {}');
  });

  tearDown(() => _root.deleteSync(recursive: true));

  test('a module moved into a directory leaves only the new file there, '
      'and moved back, only the old one', () async {
    await _sync();
    expect(File(_in(_copy, 'src/foo.rs')).readAsStringSync(), 'fn foo() {}');

    File(_in(_checkout, 'src/foo.rs')).deleteSync();
    _write(_checkout, 'src/foo/mod.rs', 'fn foo() {}');
    await _sync();

    expect(_exists(_copy, 'src/foo.rs'), isFalse);
    expect(
      File(_in(_copy, 'src/foo/mod.rs')).readAsStringSync(),
      'fn foo() {}',
    );

    Directory(_in(_checkout, 'src/foo')).deleteSync(recursive: true);
    _write(_checkout, 'src/foo.rs', 'fn foo() {}');
    await _sync();

    expect(_exists(_copy, 'src/foo'), isFalse);
    expect(File(_in(_copy, 'src/foo.rs')).readAsStringSync(), 'fn foo() {}');
    expect(File(_in(_copy, 'src/lib.rs')).readAsStringSync(), 'mod foo;');
  });

  test('keeps what it never sent and what changed there since', () async {
    _write(_checkout, 'src/changed.rs');
    await _sync();
    _write(_copy, 'src/changed.rs', 'changed there');
    _write(_copy, 'build/windows/meteor.exe');
    _write(_copy, 'notes.txt');
    _write(_copy, 'src/theirs.rs');
    _write(_checkout, 'build/ignored.rs');

    File(_in(_checkout, 'src/changed.rs')).deleteSync();
    File(_in(_checkout, 'src/foo.rs')).deleteSync();
    final result = await _sync();

    expect(_exists(_copy, 'src/foo.rs'), isFalse);
    expect(
      File(_in(_copy, 'src/changed.rs')).readAsStringSync(),
      'changed there',
    );
    expect(result.stderr, contains('keeping "src/changed.rs"'));
    for (final kept in [
      'build/windows/meteor.exe',
      'notes.txt',
      'src/theirs.rs',
    ]) {
      expect(_exists(_copy, kept), isTrue, reason: kept);
    }
    expect(_exists(_copy, 'build/ignored.rs'), isFalse);
  });

  test('removes nothing outside the copy, whatever the record says', () async {
    await _sync();
    _write(_outside, 'victim');
    Link(_in(_copy, 'escape')).createSync(_outside.path);
    final sum =
        (await Process.run('sha1sum', [_in(_outside, 'victim')])).stdout
            as String;
    final hash = sum.substring(0, 40);
    final record = File(_in(_copy, 'build/e2e/sync/synced'));
    record.writeAsStringSync(
      [
        record.readAsStringSync().trimRight(),
        '$hash  ../outside/victim',
        '$hash  ${_in(_outside, 'victim')}',
        '$hash  escape/victim',
        '$hash  src/./../../outside/victim',
      ].join('\n'),
    );

    final result = await _sync();

    expect(File(_in(_outside, 'victim')).existsSync(), isTrue);
    expect(_exists(_copy, 'escape'), isTrue);
    expect(result.stderr, contains('not removing "escape/victim"'));
  });

  test('still removes what copies on Windows recorded where they used to, '
      'and then forgets that place', () async {
    _write(_checkout, 'src/changed.rs');
    _write(_checkout, 'tool/e2e/windows/sync.sh');
    await _sync();
    final recorded = _record.readAsLinesSync();
    bool onWindowsOnly(String line) =>
        line.endsWith('/sync.sh') || line.endsWith('/changed.rs');
    _windowsRecord
      ..createSync(recursive: true)
      ..writeAsStringSync(recorded.where(onWindowsOnly).join('\n'));
    _record.writeAsStringSync(
      recorded.where((line) => !onWindowsOnly(line)).join('\n'),
    );
    _write(_copy, 'build/e2e/windows/work/profile');
    _write(_copy, 'src/changed.rs', 'changed there');

    File(_in(_checkout, 'src/changed.rs')).deleteSync();
    File(_in(_checkout, 'src/foo.rs')).deleteSync();
    File(_in(_checkout, 'tool/e2e/windows/sync.sh')).deleteSync();
    final result = await _sync();

    expect(_exists(_copy, 'tool'), isFalse);
    expect(_exists(_copy, 'src/foo.rs'), isFalse);
    expect(
      File(_in(_copy, 'src/changed.rs')).readAsStringSync(),
      'changed there',
    );
    expect(result.stderr, contains('keeping "src/changed.rs"'));
    expect(_exists(_copy, 'build/e2e/windows/sync'), isFalse);
    expect(_exists(_copy, 'build/e2e/windows/work/profile'), isTrue);
  });

  test('sums with shasum where there is no sha1sum', () async {
    final there = await _thereWithout(withShasum: true);
    _write(_checkout, 'src/gone.rs');
    await _sync(there: there);
    _write(_copy, 'src/foo.rs', 'changed there');
    File(_in(_checkout, 'src/gone.rs')).deleteSync();
    File(_in(_checkout, 'src/foo.rs')).deleteSync();

    final result = await _sync(there: there);

    expect(_exists(_copy, 'src/gone.rs'), isFalse);
    expect(File(_in(_copy, 'src/foo.rs')).readAsStringSync(), 'changed there');
    expect(result.stderr, contains('keeping "src/foo.rs"'));
  });

  test('fails without sending anything where there is no SHA-1 tool', () async {
    await _sync();
    _write(_checkout, 'src/lib.rs', 'mod bar;');

    final result = await _trySync(
      there: await _thereWithout(withShasum: false),
    );

    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('neither sha1sum nor shasum found there'));
    expect(File(_in(_copy, 'src/lib.rs')).readAsStringSync(), 'mod foo;');
  });
}
