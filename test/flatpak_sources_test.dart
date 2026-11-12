// Fails when flatpak/generated-sources no longer matches the lock files or the
// Flutter SDK, so a stale source list shows up here and not in a Flatpak build.
// `just flatpak-sources` regenerates them.

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const _regenerate = 'Run `just flatpak-sources`.';

List<Map<String, dynamic>> _sources(String name) {
  final file = File('flatpak/generated-sources/$name');
  return (jsonDecode(file.readAsStringSync()) as List)
      .cast<Map<String, dynamic>>();
}

/// The sandbox permissions of the manifest.
List<String> _finishArgs() {
  final manifest = File('flatpak/cc.lxy.meteor.yml').readAsStringSync();
  final section = RegExp(
    r'^finish-args:\n((?:  .*\n)+)',
    multiLine: true,
  ).firstMatch(manifest)![1]!;
  return [
    for (final match in RegExp(
      r'^  - (.+)$',
      multiLine: true,
    ).allMatches(section))
      match[1]!,
  ];
}

/// Where the package the app is built with lies in the pub cache.
Uri _packageRoot(String name) {
  final configuration = jsonDecode(
    File('.dart_tool/package_config.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final package = (configuration['packages'] as List)
      .cast<Map<String, dynamic>>()
      .singleWhere((package) => package['name'] == name);
  return Uri.parse(package['rootUri'] as String);
}

Set<String> _sha256s(List<Map<String, dynamic>> sources) => {
  for (final source in sources)
    if (source['sha256'] case final String sha256) sha256,
};

Set<String> _matches(String pattern, File lockFile) => {
  for (final match in RegExp(
    pattern,
    multiLine: true,
  ).allMatches(lockFile.readAsStringSync()))
    match[1]!,
};

Set<String> _gitPins(List<Map<String, dynamic>> sources) => {
  for (final source in sources)
    if (source['type'] == 'git') '${source['url']}@${source['commit']}',
};

/// Git packages in a pubspec.lock, as `url@commit`.
Set<String> _pubGitPins(String lock) => {
  for (final match in RegExp(
    r'resolved-ref: "?([0-9a-f]{40})"?\n\s+url: "?([^"\n]+)"?\n\s+source: git',
  ).allMatches(lock))
    '${match[2]}@${match[1]}',
};

/// Offline `pub get` finds a Git package through its bare clone in the cache,
/// so every checkout needs the step that creates that clone right after it.
void _expectPubGitSourcesUsable(List<Map<String, dynamic>> sources) {
  for (final (index, source) in sources.indexed) {
    if (source['type'] != 'git') continue;
    final url = source['url'] as String;
    final name = url.split('/').last.replaceFirst(RegExp(r'\.git$'), '');
    final dest = '.pub-cache/git/$name-${source['commit']}';
    final cache =
        '.pub-cache/git/cache/$name-${sha1.convert(utf8.encode(url))}';

    expect(source['dest'], dest, reason: _regenerate);
    expect(sources[index + 1]['commands'], [
      'mkdir -p $cache',
      'cp -rf $dest/.git/* $cache',
    ], reason: _regenerate);
  }
}

/// A Git package in a Cargo.lock, with its URL as the cargo generator writes it.
typedef _CargoGitPackage = ({String name, String url, String commit});

List<_CargoGitPackage> _cargoGitPackages(String lock) => [
  for (final match in RegExp(
    r'^name = "([^"]+)"\nversion = "[^"]+"\n'
    r'source = "git\+([^"?#]+)[^"#]*#([0-9a-f]{40})"$',
    multiLine: true,
  ).allMatches(lock))
    (name: match[1]!, url: _canonicalGitUrl(match[2]!), commit: match[3]!),
];

String _canonicalGitUrl(String url) {
  final trimmed = url
      .replaceFirst(RegExp(r'/+$'), '')
      .replaceFirst(RegExp(r'\.git$'), '');
  return trimmed.startsWith('https://github.com/')
      ? trimmed.toLowerCase()
      : trimmed;
}

void _expectCargoGitSourcesMatch(
  String lock,
  List<Map<String, dynamic>> sources,
) {
  final packages = _cargoGitPackages(lock);
  final vendored = {
    for (final source in sources)
      if (source['dest-filename'] == '.cargo-checksum.json') source['dest'],
  };
  final config = sources.last['contents'] as String;

  expect(_gitPins(sources), {
    for (final package in packages) '${package.url}@${package.commit}',
  }, reason: _regenerate);
  for (final package in packages) {
    final short = package.commit.substring(0, 7);
    expect(
      vendored,
      contains('cargo/vendor/${package.name}-$short'),
      reason: _regenerate,
    );
    expect(config, contains('git = "${package.url}"'), reason: _regenerate);
  }
}

void main() {
  final flutterRoot = Platform.environment['FLUTTER_ROOT']!;

  test('the manifest gives the build no network access', () {
    final manifest = File('flatpak/cc.lxy.meteor.yml').readAsStringSync();

    expect(manifest, isNot(contains('build-args')));
  });

  test(
    'the sandbox reaches devices and the system bus only through portals',
    () {
      final permissions = _finishArgs();

      // Cameras come from the Camera portal and sound from the PulseAudio
      // socket, and calls connect without NetworkManager, so neither all
      // devices nor anything on the system bus is to come back for calls.
      expect(
        permissions.where((argument) => argument.startsWith('--device=')),
        ['--device=dri'],
      );
      expect(
        permissions.where(
          (argument) =>
              argument.startsWith('--system-') ||
              argument == '--socket=system-bus',
        ),
        isEmpty,
      );
      expect(permissions, contains('--socket=pulseaudio'));
    },
  );

  test('libwebrtc is pinned for the flutter_webrtc in use on every arch', () {
    final package = _packageRoot('flutter_webrtc');
    final release = File('${package.path}/third_party/libwebrtc_version.ini')
        .readAsStringSync();
    String setting(String name) => RegExp(
      '^$name *= *(.+)\$',
      multiLine: true,
    ).firstMatch(release)![1]!.trim();
    final assets = '${setting('download_url')}/${setting('binary_version')}';
    // The plugin's CMake takes the archive named after the system and the
    // arch it builds for, and downloads it when it is not there.
    for (final MapEntry(key: pins, value: system) in {
      'libwebrtc.json': 'linux',
      'libwebrtc-windows.json': 'win',
    }.entries) {
      final sources = _sources(pins);
      expect(
        {
          for (final source in sources)
            for (final arch in (source['only-arches'] as List).cast<String>())
              arch: source['url'],
        },
        {
          'x86_64': '$assets/libwebrtc-$system-x64-release.zip',
          'aarch64': '$assets/libwebrtc-$system-arm64-release.zip',
        },
        reason: _regenerate,
      );
      for (final source in sources) {
        expect(
          source['dest'],
          '.pub-cache/hosted/pub.dev/${package.pathSegments.last}/third_party/downloads',
          reason: _regenerate,
        );
        expect(source['sha256'], matches(RegExp(r'^[0-9a-f]{64}$')));
      }
    }
  });

  test('the Flutter module is pinned to the SDK in use', () {
    final version = jsonDecode(
      File('$flutterRoot/bin/cache/flutter.version.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final module = jsonDecode(
      File('flatpak/generated-sources/flutter-sdk.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final git = (module['sources'] as List).cast<Map<String, dynamic>>().first;

    expect(git['commit'], version['frameworkRevision'], reason: _regenerate);
  });

  test('pub sources match pubspec.lock and the SDK lock file', () {
    const sha256 = r'^\s+sha256: "?([0-9a-f]{64})"?$';

    expect(_sha256s(_sources('pub.json')), {
      ..._matches(sha256, File('pubspec.lock')),
      ..._matches(sha256, File('$flutterRoot/pubspec.lock')),
    }, reason: _regenerate);
  });

  test('pub Git sources match the lock files', () {
    final sources = _sources('pub.json');

    expect(_gitPins(sources), {
      ..._pubGitPins(File('pubspec.lock').readAsStringSync()),
      ..._pubGitPins(File('$flutterRoot/pubspec.lock').readAsStringSync()),
    }, reason: _regenerate);
    _expectPubGitSourcesUsable(sources);
  });

  test('cargo sources match Cargo.lock', () {
    expect(
      _sha256s(_sources('cargo.json')),
      _matches(r'^checksum = "([0-9a-f]{64})"$', File('Cargo.lock')),
      reason: _regenerate,
    );
  });

  test('cargo Git sources match Cargo.lock', () {
    _expectCargoGitSourcesMatch(
      File('Cargo.lock').readAsStringSync(),
      _sources('cargo.json'),
    );
  });

  group('a Cargo.lock with a Git package', () {
    const commit = '8ee97f64bf3cbfa42d357a2c39955fd062492e7d';
    const lock =
        '''
[[package]]
name = "itoa"
version = "1.0.15"
source = "git+https://github.com/dtolnay/itoa.git?tag=1.0.15#$commit"
''';
    // What the generator writes for that lock file, less the unchecked parts.
    final generated = <Map<String, dynamic>>[
      {
        'type': 'git',
        'url': 'https://github.com/dtolnay/itoa',
        'commit': commit,
        'dest': 'flatpak-cargo/git/itoa-8ee97f6',
      },
      {
        'type': 'inline',
        'dest': 'cargo/vendor/itoa-8ee97f6',
        'dest-filename': '.cargo-checksum.json',
      },
      {
        'type': 'inline',
        'contents': 'git = "https://github.com/dtolnay/itoa"',
        'dest': 'cargo',
        'dest-filename': 'config.toml',
      },
    ];

    test('matches the generated sources', () {
      _expectCargoGitSourcesMatch(lock, generated);
    });

    test('is stale without its source', () {
      expect(
        () => _expectCargoGitSourcesMatch(lock, generated.skip(1).toList()),
        throwsA(isA<TestFailure>()),
      );
    });

    test('is stale when the commit differs', () {
      final moved = lock.replaceAll(commit, 'a' * 40);

      expect(
        () => _expectCargoGitSourcesMatch(moved, generated),
        throwsA(isA<TestFailure>()),
      );
    });
  });
}
