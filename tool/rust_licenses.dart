// Collects the licenses of the Rust crates linked into the app into
// assets/licenses/rust_crates.json, which `lib/services/rust_licenses.dart`
// adds to the app's license list. Run `just rust-licenses` after changing a
// Cargo.lock dependency; `just rust-licenses-check` fails until then.

import 'dart:convert';
import 'dart:io';

const rustLicensesPath = 'assets/licenses/rust_crates.json';

/// The crates whose libraries the build hooks bundle, and the operating
/// systems they are built for (`targetOSes` in each hook), and the crates of
/// the programs that ship beside the app: the UnifiedPush helper of the
/// Flatpak (`flatpak/cc.lxy.meteor.yml`).
const _libraries = {
  'hub': {'android', 'ios', 'linux', 'macos', 'windows'},
  'meteor_files': {'macos', 'windows'},
  'meteor_gstreamer': {'linux', 'windows'},
  'unifiedpush-helper': {'linux'},
};

/// The Rust targets the app is built for on each operating system, named as
/// `Platform.operatingSystem` names them.
const _targets = {
  'android': [
    'aarch64-linux-android',
    'armv7-linux-androideabi',
    'x86_64-linux-android',
  ],
  'ios': ['aarch64-apple-ios', 'aarch64-apple-ios-sim', 'x86_64-apple-ios'],
  'linux': ['aarch64-unknown-linux-gnu', 'x86_64-unknown-linux-gnu'],
  'macos': ['aarch64-apple-darwin', 'x86_64-apple-darwin'],
  'windows': ['aarch64-pc-windows-msvc', 'x86_64-pc-windows-msvc'],
};

/// Texts in tool/rust_licenses for crates whose packages leave out the
/// license texts their repositories have, by crate name, or by
/// `name@version` for one version only. They are added to what the package
/// ships when that lacks the full text of its licenses.
const supplementedLicenses = {
  'block2': ['objc2/LICENSE-MIT.txt'],
  'dispatch2': _objc2Triple,
  'eyeball': ['MPL-2.0.txt'],
  'eyeball-im': ['MPL-2.0.txt'],
  'htmlescape': ['MPL-2.0.txt'],
  'jni': ['jni-rs/LICENSE-MIT', 'jni-rs/LICENSE-APACHE'],
  'matrix-pickle': ['Apache-2.0.txt'],
  'matrix-sdk-common': ['Apache-2.0.txt'],
  'matrix-sdk-crypto': ['Apache-2.0.txt'],
  'matrix-sdk-qrcode': ['Apache-2.0.txt'],
  'oauth2-reqwest': ['oauth2-rs/LICENSE-MIT', 'oauth2-rs/LICENSE-APACHE'],
  'objc2': ['objc2/LICENSE-MIT.txt'],
  'objc2-app-kit': _objc2Triple,
  'objc2-cloud-kit': _objc2Triple,
  'objc2-core-data': _objc2Triple,
  'objc2-core-foundation': _objc2Triple,
  'objc2-core-graphics': _objc2Triple,
  'objc2-core-image': _objc2Triple,
  'objc2-core-text': _objc2Triple,
  'objc2-core-video': _objc2Triple,
  'objc2-encode': ['objc2/LICENSE-MIT.txt'],
  'objc2-foundation': ['objc2/LICENSE-MIT.txt'],
  'objc2-image-io': _objc2Triple,
  'objc2-metal': _objc2Triple,
  'objc2-quartz-core': _objc2Triple,
  'objc2-uniform-type-identifiers': _objc2Triple,
  'ownedbytes': ['tantivy/LICENSE'],
  'readlock': ['MPL-2.0.txt'],
  'ruma': ['ruma/LICENSE'],
  'ruma-client-api': ['ruma/LICENSE'],
  'ruma-common': ['ruma/LICENSE'],
  'ruma-events': ['ruma/LICENSE'],
  'ruma-html': ['ruma/LICENSE'],
  'ruma-identifiers-validation': ['ruma/LICENSE'],
  'rustls-platform-verifier-android': [
    'rustls-platform-verifier/LICENSE-MIT',
    'rustls-platform-verifier/LICENSE-APACHE',
  ],
  'tantivy-bitpacker': ['tantivy/LICENSE'],
  'tantivy-columnar': ['tantivy/LICENSE'],
  'tantivy-common': ['tantivy/LICENSE'],
  'tantivy-query-grammar': ['tantivy/LICENSE'],
  'tantivy-sstable': ['tantivy/LICENSE'],
  'tantivy-stacker': ['tantivy/LICENSE'],
  'tantivy-tokenizer-api': ['tantivy/LICENSE'],
};

const _objc2Triple = [
  'objc2/LICENSE-MIT.txt',
  'objc2/LICENSE-APACHE.txt',
  'objc2/LICENSE-ZLIB.txt',
];

/// A crate of the dependency graph, by name and version.
typedef Crate = ({String name, String version});

/// Passages each license's full text has, for telling a full text from a
/// mere name, SPDX line or copyright notice. Compared in [_comparable] form.
const _licensePassages = {
  '0BSD': [
    'permission to use copy modify and or distribute this software for any '
        'purpose with or without fee is hereby granted',
  ],
  'Apache-2.0': [
    'terms and conditions for use reproduction and distribution',
    'grant of patent license',
  ],
  'BSD-1-Clause': ['redistribution and use in source and binary forms'],
  'BSD-2-Clause': [
    'redistribution and use in source and binary forms',
    'this software is provided by the copyright holders and contributors',
  ],
  'BSD-3-Clause': [
    'redistribution and use in source and binary forms',
    'may be used to endorse or promote products derived from this software',
  ],
  'BSL-1.0': [
    'boost software license version 1 0',
    'permission is hereby granted free of charge to any person or '
        'organization',
  ],
  'CC0-1.0': ['cc0 1 0 universal', 'statement of purpose'],
  'CDLA-Permissive-2.0': [
    'community data license agreement permissive version 2 0',
  ],
  'ISC': [
    'permission to use copy modify and or distribute this software for any '
        'purpose with or without fee is hereby granted provided that the '
        'above copyright notice and this permission notice appear in all '
        'copies',
  ],
  'LLVM-exception': ['llvm exceptions to the apache 2 0 license'],
  'MIT': [
    'permission is hereby granted free of charge to any person obtaining a '
        'copy',
    'the above copyright notice and this permission notice shall be included',
  ],
  'MIT-0': [
    'permission is hereby granted free of charge to any person obtaining a '
        'copy',
  ],
  'MPL-2.0': ['mozilla public license version 2 0', '1 1 contributor means'],
  'Unicode-3.0': [
    'unicode license v3',
    'permission is hereby granted free of charge to any person obtaining a '
        'copy of data files',
  ],
  'Unlicense': [
    'this is free and unencumbered software released into the public domain',
  ],
  'Zlib': [
    'this software is provided as is without any express or implied warranty',
    'altered source versions must be plainly marked as such',
  ],
};

String _comparable(String text) =>
    text.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();

/// Whether [texts] hold the full text of a choice of licenses that
/// [expression], an SPDX license expression as Cargo manifests give it,
/// allows. A crate without an expression has its terms in its
/// `license-file`, so any text of it will do.
bool hasFullLicenseText(String? expression, List<String> texts) {
  if (expression == null) return texts.isNotEmpty;
  final comparable = _comparable(texts.join('\n'));
  bool hasText(String id) {
    final passages = _licensePassages[id.replaceFirst(RegExp(r'\+$'), '')];
    return passages != null && passages.every(comparable.contains);
  }

  final tokens = RegExp(r'[()/]|[^\s()/]+')
      .allMatches(expression)
      .map((match) => match[0]!)
      .toList();
  var position = 0;
  String? peek() => position < tokens.length ? tokens[position] : null;
  bool isOperator(String name) => peek()?.toUpperCase() == name;

  late bool Function() anyOf;
  bool term() {
    final token = tokens[position++];
    final bool satisfied;
    if (token == '(') {
      satisfied = anyOf();
      position++;
    } else {
      satisfied = hasText(token);
    }
    if (!isOperator('WITH')) return satisfied;
    position++;
    return hasText(tokens[position++]) && satisfied;
  }

  bool allOf() {
    var satisfied = term();
    while (isOperator('AND')) {
      position++;
      satisfied = term() && satisfied;
    }
    return satisfied;
  }

  anyOf = () {
    var satisfied = allOf();
    while (isOperator('OR') || peek() == '/') {
      position++;
      satisfied = allOf() || satisfied;
    }
    return satisfied;
  };
  return anyOf();
}

/// Crates whose texts, supplied ones included, lack the full text of the
/// licenses their manifests name.
class MissingLicensesException implements Exception {
  MissingLicensesException(this.crates);

  /// Each as `name version (license expression)`.
  final List<String> crates;

  @override
  String toString() =>
      'No full license text for ${crates.join(', ')}: add the texts of their '
      'repositories to tool/rust_licenses and to `supplementedLicenses`, or, '
      'when a license is new to the tool, its passages to `_licensePassages`.';
}

/// Supplied texts that no crate needs any more, as the crate left the graph
/// or ships the full text itself now.
class UnneededLicensesException implements Exception {
  UnneededLicensesException(this.crates);

  final List<String> crates;

  @override
  String toString() =>
      'Supplied license texts for ${crates.join(', ')} are no longer '
      'needed: remove them from `supplementedLicenses`.';
}

/// The crates in the output of `cargo tree --prefix none --format {p}`.
Set<Crate> parseCargoTree(String output) => {
  for (final match in RegExp(
    r'^(\S+) v(\S+)',
    multiLine: true,
  ).allMatches(output))
    (name: match[1]!, version: match[2]!),
};

/// Whether a file at the root of a crate package holds license terms.
bool isLicenseFileName(String name) => RegExp(
  r'^(copying|notice)|licen[cs]e',
  caseSensitive: false,
).hasMatch(name);

/// Makes texts that differ only in line endings and trailing blanks equal,
/// so that the asset holds each once.
String normalizeLicenseText(String text) => text
    .replaceAll('\r\n', '\n')
    .split('\n')
    .map((line) => line.trimRight())
    .join('\n')
    .trim();

/// The asset's content: each text once, and each crate with the operating
/// systems it is linked on and the indexes of its texts.
///
/// [cratesByOs] are the linked crates of each operating system, [ownTexts]
/// the texts each crate's package ships, [expressions] the license
/// expressions of their manifests, and [suppliedTexts] those of
/// [supplementedLicenses] by their keys there.
String renderRustLicenses({
  required Map<String, Set<Crate>> cratesByOs,
  required Map<Crate, List<String>> ownTexts,
  required Map<Crate, String?> expressions,
  required Map<String, List<String>> suppliedTexts,
}) {
  final crates = {for (final linked in cratesByOs.values) ...linked}.toList()
    ..sort(
      (a, b) => a.name == b.name
          ? a.version.compareTo(b.version)
          : a.name.compareTo(b.name),
    );
  final missing = <String>[];
  final supplied = <String>{};
  final texts = <String, int>{};
  final entries = <Object>[];
  for (final crate in crates) {
    final expression = expressions[crate];
    var crateTexts = ownTexts[crate] ?? const <String>[];
    if (!hasFullLicenseText(expression, crateTexts)) {
      final key = suppliedTexts.containsKey('${crate.name}@${crate.version}')
          ? '${crate.name}@${crate.version}'
          : crate.name;
      if (suppliedTexts[key] case final extra?) {
        supplied.add(key);
        crateTexts = [...crateTexts, ...extra];
      }
    }
    if (!hasFullLicenseText(expression, crateTexts)) {
      missing.add('${crate.name} ${crate.version} (${expression ?? 'none'})');
      continue;
    }
    entries.add({
      'name': crate.name,
      'version': crate.version,
      'license': ?expression,
      'os': [
        for (final MapEntry(key: os, value: linked) in cratesByOs.entries)
          if (linked.contains(crate)) os,
      ]..sort(),
      'licenses': [
        for (final text in crateTexts.map(normalizeLicenseText).toSet())
          texts.putIfAbsent(text, () => texts.length),
      ],
    });
  }
  if (missing.isNotEmpty) throw MissingLicensesException(missing);
  final unneeded =
      suppliedTexts.keys.where((name) => !supplied.contains(name)).toList()
        ..sort();
  if (unneeded.isNotEmpty) throw UnneededLicensesException(unneeded);
  return '${const JsonEncoder.withIndent(' ').convert({'crates': entries, 'licenses': texts.keys.toList()})}\n';
}

/// Generates the asset's content from the checkout at [root], with the crate
/// sources cargo has downloaded, and only those when [offline].
Future<String> generateRustLicenses(
  Directory root, {
  bool offline = false,
}) async {
  Future<String> cargo(List<String> args) async {
    final result = await Process.run('cargo', [
      ...args,
      if (offline) '--offline',
    ], workingDirectory: root.path);
    if (result.exitCode != 0) {
      throw ProcessException(
        'cargo',
        args,
        '${result.stderr}',
        result.exitCode,
      );
    }
    return result.stdout as String;
  }

  final cratesByOs = <String, Set<Crate>>{};
  for (final MapEntry(key: os, value: targets) in _targets.entries) {
    final linked = cratesByOs[os] = {};
    for (final MapEntry(key: library, value: systems) in _libraries.entries) {
      if (!systems.contains(os)) continue;
      linked.addAll(
        parseCargoTree(
          await cargo([
            'tree',
            '--locked',
            '--package',
            library,
            for (final target in targets) ...['--target', target],
            '--edges',
            'normal,no-proc-macro',
            '--prefix',
            'none',
            '--format',
            '{p}',
          ]),
        ),
      );
    }
  }

  final metadata = jsonDecode(
    await cargo(['metadata', '--locked', '--format-version', '1']),
  ) as Map<String, Object?>;
  final ownTexts = <Crate, List<String>>{};
  final expressions = <Crate, String?>{};
  final workspaceCrates = <Crate>{};
  for (final package in (metadata['packages']! as List).cast<Map>()) {
    final crate = (
      name: package['name'] as String,
      version: package['version'] as String,
    );
    if (package['source'] == null) {
      workspaceCrates.add(crate);
      continue;
    }
    expressions[crate] = package['license'] as String?;
    final directory = File(package['manifest_path'] as String).parent;
    final files = <String>{
      for (final entry in directory.listSync())
        if (entry is File && isLicenseFileName(entry.uri.pathSegments.last))
          entry.path,
      if (package['license_file'] case final String file)
        '${directory.path}/$file',
    }.toList()..sort();
    ownTexts[crate] = [for (final file in files) File(file).readAsStringSync()];
  }
  for (final linked in cratesByOs.values) {
    linked.removeAll(workspaceCrates);
  }

  final supplements = '${root.path}/tool/rust_licenses';
  return renderRustLicenses(
    cratesByOs: cratesByOs,
    ownTexts: ownTexts,
    expressions: expressions,
    suppliedTexts: {
      for (final MapEntry(key: name, value: files)
          in supplementedLicenses.entries)
        name: [
          for (final file in files)
            File('$supplements/$file').readAsStringSync(),
        ],
    },
  );
}

/// Writes the asset, or with `--check` fails when it differs from what
/// the crate sources cargo has downloaded give.
Future<void> main(List<String> args) async {
  final check = args.contains('--check');
  final root = Directory.current;
  final asset = File('${root.path}/$rustLicensesPath');
  try {
    final generated = await generateRustLicenses(root, offline: check);
    if (!check) {
      asset.writeAsStringSync(generated);
    } else if (asset.readAsStringSync() != generated) {
      stderr.writeln(
        '$rustLicensesPath does not match Cargo.lock: run '
        '`just rust-licenses` and commit it.',
      );
      exitCode = 1;
    }
  } on ProcessException catch (error) {
    stderr
      ..writeln(error.message)
      ..writeln(
        check
            ? 'The check reads crate sources offline. When cargo misses '
                  'some, run `cargo fetch --locked` once, which downloads '
                  'those of every target, and then the check again.'
            : 'cargo failed.',
      );
    exitCode = 1;
  } on MissingLicensesException catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  } on UnneededLicensesException catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  }
}
