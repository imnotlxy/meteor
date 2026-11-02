import 'package:hooks/hooks.dart';
import 'package:meteor_cargo/meteor_cargo.dart';

/// Builds the `hub` crate (`native/hub`), which `lib/services/native` binds
/// to as the `package:meteor/hub` asset.
///
/// Extra cargo features of `hub` come from the `cargo_features` user-define
/// in `pubspec.yaml`, e.g. `memdebug` for the memory scenarios in
/// `tool/perf`.
void main(List<String> args) async {
  await build(args, (input, output) async {
    final features = switch (input.userDefines['cargo_features']) {
      null => const <String>[],
      final List<Object?> names => names.cast<String>(),
      final other => throw ArgumentError.value(
        other,
        'cargo_features',
        'must be a list of feature names',
      ),
    };
    await CargoLibrary(
      crateDirectory: 'native/hub',
      assetName: 'hub',
      features: features,
    ).build(input, output);
  });
}
