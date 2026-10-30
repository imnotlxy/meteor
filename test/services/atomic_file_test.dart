import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/atomic_file.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('meteor_atomic_file_test');
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  List<String> entryNames() => dir
      .listSync()
      .map((entry) => entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty))
      .toList();

  test('replaces the contents and leaves no temp file', () async {
    final file = File('${dir.path}/state.json');
    await file.writeAsString('old');

    await writeFileAtomically(file, 'new');

    expect(await file.readAsString(), 'new');
    expect(entryNames(), ['state.json']);
  });

  test('creates missing parent directories', () async {
    final file = File('${dir.path}/nested/state.json');

    await writeFileAtomically(file, 'new');

    expect(await file.readAsString(), 'new');
  });

  test('ignores a stale temp file left by an older writer', () async {
    final file = File('${dir.path}/state.json');
    final stale = File('${file.path}.tmp');
    await stale.writeAsString('stale');

    await writeFileAtomically(file, 'new');

    expect(await file.readAsString(), 'new');
    expect(await stale.readAsString(), 'stale');
  });

  test('concurrent writers each publish a whole file', () async {
    final file = File('${dir.path}/state.json');
    final contents = List.generate(20, (i) => 'writer $i ' * 2000);

    await Future.wait(contents.map((c) => writeFileAtomically(file, c)));

    expect(contents, contains(await file.readAsString()));
    expect(entryNames(), ['state.json']);
  });

  test('a write that fails keeps the previous contents whole', () async {
    final file = File('${dir.path}/state.json');
    await file.writeAsString('old');
    await Process.run('chmod', ['a-w', dir.path]);
    addTearDown(() => Process.run('chmod', ['u+w', dir.path]));

    await expectLater(
      writeFileAtomically(file, 'new'),
      throwsA(isA<FileSystemException>()),
    );
    expect(await file.readAsString(), 'old');
  }, testOn: 'linux || mac-os');

  test('a failed rename removes its temp file and rethrows', () async {
    final file = File('${dir.path}/state.json');
    await Directory(file.path).create();
    await File('${file.path}/child').writeAsString('');

    await expectLater(
      writeFileAtomically(file, 'secret'),
      throwsA(isA<FileSystemException>()),
    );
    expect(entryNames(), ['state.json']);
  });
}
