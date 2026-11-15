// The way the end-to-end app starts meteor-headless on iOS, by posix_spawn
// with named pipes, run on this machine: the child has to see the end of its
// input when the app closes it, or when the app is gone, or meteor-headless
// outlives the scenario.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../integration_test/support/processes.dart';

const _fixture = 'test/integration_support/spawning_fixture.dart';

String get _dart {
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  return flutterRoot == null ? 'dart' : '$flutterRoot/bin/dart';
}

Future<Directory> _scratch() async {
  final directory = await Directory.systemTemp.createTemp('spawned_process');
  addTearDown(() => directory.delete(recursive: true));
  return directory;
}

void main() {
  test('the child reads its input to the end once stdin is closed', () async {
    final process = await spawnProcess('/bin/cat', const [], await _scratch());
    var ended = false;
    unawaited(process.exitCode.whenComplete(() => ended = true));
    addTearDown(() => ended || process.kill(ProcessSignal.sigkill));
    final output = process.stdout.transform(utf8.decoder).join();
    process.stdin.writeln('hello');
    await process.stdin.close();

    expect(await output, 'hello\n');
    expect(await process.exitCode, 0);
  });

  test(
    'the child reads its input to the end once its caller is killed',
    () async {
      final caller = await Process.start(_dart, [
        'run',
        _fixture,
        (await _scratch()).path,
        '/bin/cat',
      ]);
      final [pipes, pid] =
          (await caller.stdout
                  .transform(utf8.decoder)
                  .transform(const LineSplitter())
                  .first)
              .split(' ');
      var childEnded = false;
      addTearDown(() {
        if (!childEnded) {
          Process.killPid(int.parse(pid), ProcessSignal.sigkill);
        }
      });
      // A reader of the child's output of its own, which sees its end once
      // the child, the only one left writing into it, exits.
      final childOutput = File('$pipes/stdout').openRead().drain<void>();

      caller.kill(ProcessSignal.sigkill);
      await caller.exitCode;
      await childOutput;
      childEnded = true;
    },
  );
}
