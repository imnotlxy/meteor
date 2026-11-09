import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:meteor_cargo/meteor_cargo.dart';

/// Builds the clipboard crate (`rust`) for macOS and Windows, which
/// `lib/src/native_clipboard.dart` binds to as the
/// `package:meteor_files/clipboard` asset.
void main(List<String> args) async {
  await build(args, (input, output) async {
    await CargoLibrary(
      crateDirectory: 'rust',
      assetName: 'clipboard',
      targetOSes: {OS.macOS, OS.windows},
    ).build(input, output);
  });
}
