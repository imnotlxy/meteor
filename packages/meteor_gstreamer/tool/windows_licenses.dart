import 'dart:io';

import 'package:code_assets/code_assets.dart';

import '../hook/src/licenses.dart';
import '../hook/src/windows_gstreamer.dart';

/// Writes the licences of the GStreamer files among the app's native
/// libraries. The Windows build runs it while it puts the app together:
///
///     dart tool/windows_licenses.dart <arm64|x64> <libraries> <output>
///
/// A build hook can only add libraries to the app, so the texts that go
/// with them are placed from here, by what the hook really added.
Future<void> main(List<String> arguments) async {
  if (arguments.length != 3) {
    stderr.writeln(
      'usage: windows_licenses.dart <arm64|x64> <libraries> <output>',
    );
    exitCode = 64;
    return;
  }
  final [architecture, libraries, output] = arguments;
  try {
    final release = GStreamerRelease.of(Architecture.fromString(architecture));
    final cache = gstreamerCache();
    if (release == null || cache == null) {
      throw UnsupportedError('No GStreamer to build with for $architecture');
    }
    final installed = await release.install(cache);
    writeLicenses(
      installed: installed,
      release: release,
      bundled: filesOfGStreamer(
        installed,
        Directory(libraries).listSync().whereType<File>(),
      ),
      output: Directory(output),
    );
  } on Object catch (error) {
    stderr.writeln('GStreamer licences: $error');
    exitCode = 1;
  }
}
