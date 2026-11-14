// Keeps assets/licenses/rust_crates.json equal to what the Rust dependencies
// in Cargo.lock ship, and checks how tool/rust_licenses.dart collects them.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/rust_licenses.dart';

const _mit = '''
MIT License

Copyright (c) Someone

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction.

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.''';
const _apache = '''
Apache License
Version 2.0, January 2004

TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

3. Grant of Patent License.''';
const _zlib = '''
This software is provided 'as-is', without any express or implied
warranty.

3. Altered source versions must be plainly marked as such.''';
const _notice = 'Copyright (C) Someone\n\nAvailable under the MIT license.';

Crate _crate(String name, [String version = '1.0.0']) =>
    (name: name, version: version);

Map<String, Object?> _render({
  required Map<String, Set<Crate>> cratesByOs,
  required Map<Crate, List<String>> ownTexts,
  Map<Crate, String?> expressions = const {},
  Map<String, List<String>> suppliedTexts = const {},
}) => jsonDecode(
  renderRustLicenses(
    cratesByOs: cratesByOs,
    ownTexts: ownTexts,
    expressions: {
      for (final linked in cratesByOs.values)
        for (final crate in linked) crate: 'MIT OR Apache-2.0',
      ...expressions,
    },
    suppliedTexts: suppliedTexts,
  ),
) as Map<String, Object?>;

void main() {
  test('every crate of the asset has the full text of its licenses', () {
    final asset = jsonDecode(
      File(rustLicensesPath).readAsStringSync(),
    ) as Map<String, Object?>;
    final texts = (asset['licenses']! as List).cast<String>();
    final crates = (asset['crates']! as List).cast<Map<String, Object?>>();

    expect(crates, isNotEmpty);
    for (final crate in crates) {
      final crateTexts = [
        for (final index in (crate['licenses']! as List).cast<int>())
          texts[index],
      ];
      expect(
        hasFullLicenseText(crate['license'] as String?, crateTexts),
        isTrue,
        reason: '${crate['name']} ${crate['version']} (${crate['license']})',
      );
    }
  });

  test('full texts are told from names and notices', () {
    expect(hasFullLicenseText('MIT', [_mit]), isTrue);
    expect(hasFullLicenseText('MIT', [_notice]), isFalse);
    expect(
      hasFullLicenseText('MIT', ['SPDX-License-Identifier: MIT']),
      isFalse,
    );
    expect(
      hasFullLicenseText('Apache-2.0', [
        'Licensed under the Apache License, Version 2.0. You may obtain a '
            'copy at http://www.apache.org/licenses/LICENSE-2.0',
      ]),
      isFalse,
    );
    expect(hasFullLicenseText('Zlib', [_zlib]), isTrue);
  });

  test('license expressions take any alternative but every conjunct', () {
    expect(hasFullLicenseText('MIT OR Apache-2.0', [_apache]), isTrue);
    expect(hasFullLicenseText('MIT/Apache-2.0', [_mit]), isTrue);
    expect(hasFullLicenseText('zlib-acknowledgement OR MIT', [_mit]), isTrue);
    expect(hasFullLicenseText('MIT AND Apache-2.0', [_mit]), isFalse);
    expect(hasFullLicenseText('MIT AND Apache-2.0', [_mit, _apache]), isTrue);
    expect(
      hasFullLicenseText('(MIT OR Apache-2.0) AND Zlib', [_apache]),
      isFalse,
    );
    expect(
      hasFullLicenseText('(MIT OR Apache-2.0) AND Zlib', [_apache, _zlib]),
      isTrue,
    );
    expect(
      hasFullLicenseText('Apache-2.0 WITH LLVM-exception', [_apache]),
      isFalse,
    );
    expect(hasFullLicenseText('Unknown-1.0', [_mit]), isFalse);
    expect(hasFullLicenseText(null, [_notice]), isTrue);
    expect(hasFullLicenseText(null, []), isFalse);
  });

  test('cargo tree output gives each crate once, deduplicated or not', () {
    const output = '''
hub v0.1.0 (/src/native/hub)
tokio v1.54.1
bytes v1.11.0
tokio v1.54.1 (*)
windows-sys v0.59.0
windows-sys v0.61.2
''';
    expect(parseCargoTree(output), {
      _crate('hub', '0.1.0'),
      _crate('tokio', '1.54.1'),
      _crate('bytes', '1.11.0'),
      _crate('windows-sys', '0.59.0'),
      _crate('windows-sys', '0.61.2'),
    });
  });

  test('license files are told by their names', () {
    for (final name in [
      'LICENSE',
      'LICENSE-MIT',
      'license-apache-2.0',
      'LICENCE.md',
      'COPYING',
      'NOTICE',
      'UNLICENSE',
      'LICENSE-THIRD-PARTY',
      'MIT-LICENSE.txt',
      'ZLIB-LICENSE.txt',
    ]) {
      expect(isLicenseFileName(name), isTrue, reason: name);
    }
    for (final name in ['Cargo.toml', 'README.md', 'src', 'build.rs']) {
      expect(isLicenseFileName(name), isFalse, reason: name);
    }
  });

  test('a text shared by crates is stored once', () {
    final rendered = _render(
      cratesByOs: {
        'linux': {_crate('a'), _crate('b')},
      },
      ownTexts: {
        _crate('a'): [_mit, _apache],
        _crate('b'): ['$_apache\r\n\r\n'],
      },
    );

    expect(rendered['licenses'], [_mit.trim(), _apache.trim()]);
    expect(rendered['crates'], [
      {
        'name': 'a',
        'version': '1.0.0',
        'license': 'MIT OR Apache-2.0',
        'os': ['linux'],
        'licenses': [0, 1],
      },
      {
        'name': 'b',
        'version': '1.0.0',
        'license': 'MIT OR Apache-2.0',
        'os': ['linux'],
        'licenses': [1],
      },
    ]);
  });

  test('each crate lists the systems it is linked on', () {
    final rendered = _render(
      cratesByOs: {
        'windows': {_crate('windows-sys'), _crate('tokio')},
        'linux': {_crate('tokio')},
        'android': {_crate('tokio'), _crate('jni')},
      },
      ownTexts: {
        _crate('windows-sys'): [_mit],
        _crate('tokio'): [_mit],
        _crate('jni'): [_mit],
      },
    );

    expect(
      {
        for (final crate in (rendered['crates']! as List).cast<Map>())
          crate['name']: crate['os'],
      },
      {
        'jni': ['android'],
        'tokio': ['android', 'linux', 'windows'],
        'windows-sys': ['windows'],
      },
    );
  });

  test('crates without a text of their own take the supplied one', () {
    final rendered = _render(
      cratesByOs: {
        'linux': {_crate('ruma')},
      },
      ownTexts: {_crate('ruma'): []},
      suppliedTexts: {
        'ruma': [_mit],
      },
    );

    expect(rendered['licenses'], [_mit.trim()]);
  });

  test('a supplied text completes a notice without the license text', () {
    final rendered = _render(
      cratesByOs: {
        'linux': {_crate('fastdivide')},
      },
      ownTexts: {
        _crate('fastdivide'): [_notice],
      },
      expressions: {_crate('fastdivide'): 'zlib-acknowledgement OR MIT'},
      suppliedTexts: {
        'fastdivide': [_mit],
      },
    );

    expect(rendered['licenses'], [_notice, _mit.trim()]);
  });

  test('a text supplied for a version applies to that version only', () {
    expect(
      () => _render(
        cratesByOs: {
          'linux': {_crate('a', '1.0.0'), _crate('a', '2.0.0')},
        },
        ownTexts: {
          _crate('a', '1.0.0'): [_notice],
          _crate('a', '2.0.0'): [_notice],
        },
        suppliedTexts: {
          'a@1.0.0': [_mit],
        },
      ),
      throwsA(
        isA<MissingLicensesException>().having(
          (error) => error.crates,
          'crates',
          ['a 2.0.0 (MIT OR Apache-2.0)'],
        ),
      ),
    );
  });

  test('crates without a full text fail the generation by name', () {
    expect(
      () => _render(
        cratesByOs: {
          'linux': {_crate('a'), _crate('b', '2.0.0'), _crate('c')},
        },
        ownTexts: {
          _crate('a'): [_mit],
          _crate('b', '2.0.0'): [_notice],
        },
        expressions: {_crate('c'): null},
      ),
      throwsA(
        isA<MissingLicensesException>().having(
          (error) => error.crates,
          'crates',
          ['b 2.0.0 (MIT OR Apache-2.0)', 'c 1.0.0 (none)'],
        ),
      ),
    );
  });

  test('supplied texts no crate needs fail the generation', () {
    expect(
      () => _render(
        cratesByOs: {
          'linux': {_crate('a')},
        },
        ownTexts: {
          _crate('a'): [_mit],
        },
        suppliedTexts: {
          'a': [_apache],
          'gone': [_apache],
        },
      ),
      throwsA(
        isA<UnneededLicensesException>().having(
          (error) => error.crates,
          'crates',
          ['a', 'gone'],
        ),
      ),
    );
  });
}
