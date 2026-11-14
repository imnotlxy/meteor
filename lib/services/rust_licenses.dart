// The Rust crates linked into the app ask, like the Dart packages, that their
// licenses travel with it. tool/rust_licenses.dart collects them into an
// asset; docs/licenses.md tells how.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The license of Rust crates linked into the app, which the license page
/// lists apart from the Dart packages.
class RustLicenseEntry extends LicenseEntryWithLineBreaks {
  const RustLicenseEntry(super.packages, super.text);
}

const _assetKey = 'assets/licenses/rust_crates.json';

/// Adds the licenses of the Rust crates linked into the app on this system
/// to the app's license registry. The asset is read only when the licenses
/// are asked for.
void registerRustLicenses() {
  LicenseRegistry.addLicense(() async* {
    final asset = await rootBundle.loadString(_assetKey, cache: false);
    yield* Stream.fromIterable(
      rustLicenseEntries(
        jsonDecode(asset) as Map<String, Object?>,
        Platform.operatingSystem,
      ),
    );
  });
}

/// One entry per license text in [asset], naming the crates linked on
/// [operatingSystem] that carry it.
@visibleForTesting
List<RustLicenseEntry> rustLicenseEntries(
  Map<String, Object?> asset,
  String operatingSystem,
) {
  final texts = (asset['licenses']! as List).cast<String>();
  final cratesByText = <int, Set<String>>{};
  for (final crate in (asset['crates']! as List).cast<Map<String, Object?>>()) {
    if (!(crate['os']! as List).contains(operatingSystem)) continue;
    for (final text in (crate['licenses']! as List).cast<int>()) {
      cratesByText.putIfAbsent(text, () => {}).add(crate['name']! as String);
    }
  }
  return [
    for (final MapEntry(key: text, value: crates) in cratesByText.entries)
      RustLicenseEntry(crates.toList(), texts[text]),
  ];
}
