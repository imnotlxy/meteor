import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:meteor_cargo/meteor_cargo.dart';

import 'src/licenses.dart';
import 'src/windows_gstreamer.dart';

/// Builds the GStreamer player crate (`rust`), which the platform's plugin
/// loads and Dart opens by name.
///
/// Linux links the GStreamer of the system or the Flatpak runtime. Windows
/// has none, so there the hook fetches an official release, links it and
/// bundles the part of it the player needs with the app.
void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) {
      return;
    }
    final code = input.config.code;
    final gstreamer = code.targetOS == OS.windows
        ? await _installedGStreamer(code.targetArchitecture)
        : null;
    final library = await CargoLibrary(
      crateDirectory: 'rust',
      assetName: 'meteor_gstreamer',
      targetOSes: {OS.linux, OS.windows},
      environment: gstreamer == null ? const {} : buildEnvironment(gstreamer),
    ).build(input, output);
    if (gstreamer == null || library == null) {
      return;
    }
    final files = runtimeLibraries(gstreamer, library: File.fromUri(library));
    // Their licences are placed by `tool/windows_licenses.dart`; a file
    // without one stops the build here already.
    componentsOf([for (final file in files) file.uri.pathSegments.last]);
    for (final file in files) {
      output.assets.code.add(
        CodeAsset(
          package: input.packageName,
          name: 'gstreamer/${file.uri.pathSegments.last}',
          linkMode: DynamicLoadingBundled(),
          file: file.uri,
        ),
      );
    }
  });
}

Future<Directory> _installedGStreamer(Architecture architecture) {
  final release = GStreamerRelease.of(architecture);
  final cache = gstreamerCache();
  if (release == null || cache == null) {
    throw UnsupportedError('No GStreamer to build with for $architecture');
  }
  return release.install(cache);
}
