import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:meteor_cargo/meteor_cargo.dart';

/// Builds the GStreamer player crate (`rust`), which the Linux plugin links
/// and Dart opens by name.
void main(List<String> args) async {
  await build(args, (input, output) async {
    await CargoLibrary(
      crateDirectory: 'rust',
      assetName: 'meteor_gstreamer',
      targetOSes: {OS.linux},
    ).build(input, output);
  });
}
