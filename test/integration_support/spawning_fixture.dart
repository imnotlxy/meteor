// The caller of spawned_process_test.dart that the test kills: starts the
// command its arguments give the way the end-to-end app does on iOS, with the
// named pipes in the directory of the first argument, prints the directory of
// the pipes and the child's pid, and waits for the child.

import 'dart:io';

import '../../integration_test/support/processes.dart';

Future<void> main(List<String> arguments) async {
  final [pipesIn, executable, ...rest] = arguments;
  final process = await spawnProcess(executable, rest, Directory(pipesIn));
  final [pipes] = Directory(pipesIn).listSync();
  stdout.writeln('${pipes.path} ${process.pid}');
  await stdout.flush();
  await process.exitCode;
}
