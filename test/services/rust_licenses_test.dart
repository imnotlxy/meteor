import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/rust_licenses.dart';

import '../../tool/rust_licenses.dart';

Set<String> _crates(Map<String, Object?> asset, String operatingSystem) => {
  for (final entry in rustLicenseEntries(asset, operatingSystem))
    ...entry.packages,
};

void main() {
  test('crates sharing a text make one entry, on their systems only', () {
    final entries = rustLicenseEntries({
      'licenses': ['MIT text', 'Apache text'],
      'crates': [
        {
          'name': 'tokio',
          'version': '1.0.0',
          'os': ['linux', 'android'],
          'licenses': [0],
        },
        {
          'name': 'bytes',
          'version': '1.0.0',
          'os': ['linux'],
          'licenses': [0, 1],
        },
        {
          'name': 'jni',
          'version': '0.21.1',
          'os': ['android'],
          'licenses': [1],
        },
      ],
    }, 'linux');

    expect(
      {
        for (final entry in entries)
          entry.paragraphs.single.text: entry.packages.toList(),
      },
      {
        'MIT text': ['tokio', 'bytes'],
        'Apache text': ['bytes'],
      },
    );
  });

  test('the asset holds what each system links', () {
    final asset = jsonDecode(
      File(rustLicensesPath).readAsStringSync(),
    ) as Map<String, Object?>;

    final linux = _crates(asset, 'linux');
    expect(linux, containsAll(['tokio', 'ruma', 'gstreamer']));
    expect(linux, isNot(contains('jni')));

    final android = _crates(asset, 'android');
    expect(android, containsAll(['tokio', 'jni']));
  });

  test('neither build tools nor proc macros are in the asset', () {
    final asset = jsonDecode(
      File(rustLicensesPath).readAsStringSync(),
    ) as Map<String, Object?>;
    final everywhere = {
      for (final os in ['android', 'linux']) ..._crates(asset, os),
    };

    expect(everywhere, isNot(contains('cc')));
    expect(everywhere, isNot(contains('serde_derive')));
    // Proc macros of the UnifiedPush helper. `syn` itself is no test: zbus
    // links it as a library, through zbus_utils.
    expect(everywhere, isNot(contains('zbus_macros')));
    expect(everywhere, isNot(contains('tokio-macros')));
    expect(everywhere, isNot(contains('hub')));
  });
}
