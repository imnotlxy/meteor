import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The queue Windows Hello's answers wait in is plain C++, so its checks run
/// wherever there is a compiler, not only on Windows.
void main() {
  final compiler = ['c++', 'g++', 'clang++'].where(_exists).firstOrNull;

  test('the Windows answer queue passes its checks', () async {
    final output = Directory.systemTemp.createTempSync('answer_queue_test');
    addTearDown(() => output.deleteSync(recursive: true));
    final binary = '${output.path}/answer_queue_test';

    final compiled = await Process.run(compiler!, [
      '-std=c++17',
      '-pthread',
      'windows/test/answer_queue_test.cpp',
      '-o',
      binary,
    ]);
    expect(compiled.exitCode, 0, reason: '${compiled.stderr}');

    final ran = await Process.run(binary, const []);
    expect(ran.exitCode, 0, reason: '${ran.stdout}${ran.stderr}');
  }, skip: compiler == null ? 'No C++ compiler on this system' : null);
}

bool _exists(String command) {
  if (Platform.isWindows) {
    return false;
  }
  return Process.runSync('which', [command]).exitCode == 0;
}
