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
          'os': ['linux', 'windows'],
          'licenses': [0],
        },
        {
          'name': 'bytes',
          'version': '1.0.0',
          'os': ['linux'],
          'licenses': [0, 1],
        },
        {
          'name': 'windows-sys',
          'version': '0.61.2',
          'os': ['windows'],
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
    expect(linux, isNot(contains('objc2')));
    expect(linux, isNot(contains('jni')));

    final macos = _crates(asset, 'macos');
    expect(macos, containsAll(['tokio', 'objc2']));
    expect(macos, isNot(contains('gstreamer')));

    expect(_crates(asset, 'android'), contains('jni'));
    expect(_crates(asset, 'windows'), contains('gstreamer'));
  });

  test('neither build tools nor proc macros are in the asset', () {
    final asset = jsonDecode(
      File(rustLicensesPath).readAsStringSync(),
    ) as Map<String, Object?>;
    final everywhere = {
      for (final os in ['android', 'ios', 'linux', 'macos', 'windows'])
        ..._crates(asset, os),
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
