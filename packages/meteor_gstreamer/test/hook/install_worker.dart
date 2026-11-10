import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../hook/src/windows_gstreamer.dart';

/// One of several builds installing GStreamer into the cache given as the
/// first argument, for the test of what happens when they do so at once.
///
/// It waits for a line on stdin before it starts, and its installer says
/// `installing` and waits for another before it is done, so that the test
/// decides how the processes overlap.
Future<void> main(List<String> arguments) async {
  final [cache, checksum] = arguments;
  final lines = StreamIterator(
    stdin.transform(utf8.decoder).transform(const LineSplitter()),
  );
  final release = GStreamerRelease(
    version: '1.0',
    architecture: 'arm64',
    installer: 'gstreamer.exe',
    sha256: checksum,
    download: Uri.parse('http://127.0.0.1:1/unused'),
  );
  stdout.writeln('ready');
  await lines.moveNext();
  await release.install(
    Directory(cache),
    run: (executable, arguments) async {
      stdout.writeln('installing');
      await lines.moveNext();
      final target = arguments
          .singleWhere((argument) => argument.startsWith('/DIR='))
          .substring('/DIR='.length);
      File('$target/bin/gstreamer-1.0-0.dll').createSync(recursive: true);
      return ProcessResult(pid, 0, '', '');
    },
  );
  stdout.writeln('done');
  await lines.cancel();
}
