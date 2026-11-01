import 'package:hooks/hooks.dart';
import 'package:meteor_cargo/meteor_cargo.dart';

/// Builds the `hub` crate (`native/hub`), which `lib/services/native` binds
/// to as the `package:meteor/hub` asset.
void main(List<String> args) async {
  await build(args, (input, output) async {
    await const CargoLibrary(
      crateDirectory: 'native/hub',
      assetName: 'hub',
    ).build(input, output);
  });
}
