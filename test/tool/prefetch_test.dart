// `just prefetch` fills the caches builds read without checking again, so what
// it lets into them is checked here: a copy of the script works on a throwaway
// checkout against a mirror this test plays on the loopback interface.

@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../packages/meteor_gstreamer/hook/src/windows_gstreamer.dart';

late Directory _root;
late Directory _checkout;
late Directory _home;
late Directory _pubCache;
late _Mirror _mirror;

String _in(Directory directory, String path) => '${directory.path}/$path';

void _write(String path, String contents) => File(path)
  ..createSync(recursive: true)
  ..writeAsStringSync(contents);

String _sha256(List<int> bytes) => sha256.convert(bytes).toString();

/// Serves [files] by their path and remembers what was asked for.
class _Mirror {
  _Mirror(this._server) {
    _server.listen((request) async {
      requests.add(request.uri.path);
      final file = files[request.uri.path];
      if (file == null) {
        request.response.statusCode = HttpStatus.notFound;
      } else {
        request.response.add(file);
      }
      await request.response.close();
    });
  }

  static Future<_Mirror> start() async =>
      _Mirror(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  final files = <String, List<int>>{};
  final requests = <String>[];

  String get url => 'http://127.0.0.1:${_server.port}';

  Future<void> stop() => _server.close(force: true);
}

/// The archive pub.dev would serve for a package with one library.
Future<List<int>> _packageArchive(String name, String version) async {
  final source = Directory(_in(_root, 'source-$name'));
  _write(
    _in(source, 'pubspec.yaml'),
    'name: $name\nversion: $version\nenvironment:\n  sdk: ^3.0.0\n',
  );
  _write(_in(source, 'lib/$name.dart'), 'const answer = 42;\n');
  final archive = _in(_root, '$name.tar.gz');
  final tar = await Process.run('tar', [
    '-czf',
    archive,
    '-C',
    source.path,
    'pubspec.yaml',
    'lib',
  ]);
  expect(tar.exitCode, 0, reason: '${tar.stderr}');
  return File(archive).readAsBytesSync();
}

String _lockFile(Map<String, (String version, String sha256)> packages) => [
  'packages:',
  for (final MapEntry(key: name, value: (version, sha256)) in packages.entries)
    '''
  $name:
    dependency: "direct main"
    description:
      name: $name
      sha256: "$sha256"
      url: "https://pub.dev"
    source: hosted
    version: "$version"''',
  'sdks:',
  '  dart: ">=3.0.0 <4.0.0"',
  '',
].join('\n');

void _mirrorEverything() =>
    _write(_in(_home, '.config/meteor-build/mirrors.toml'), '''
[rewrite]
"https://pub.dev/api/archives/{name}-{version}.tar.gz" = "${_mirror.url}/pub/{name}/{version}.tar.gz"
"https://static.crates.io/crates/{name}/{name}-{version}.crate" = "${_mirror.url}/crates/{name}/{version}/download"
"https://" = "${_mirror.url}/"
''');

Map<String, String> get _environment => {
  'HOME': _home.path,
  'PUB_CACHE': _pubCache.path,
  'XDG_CACHE_HOME': _in(_home, '.cache'),
  'XDG_CONFIG_HOME': _in(_home, '.config'),
  'PATH': '${_in(_root, 'bin')}:/usr/bin:/bin',
};

Future<ProcessResult> _prefetch([List<String> arguments = const []]) =>
    Process.run(
      'python3',
      [_in(_checkout, 'tool/prefetch.py'), ...arguments],
      environment: _environment,
      includeParentEnvironment: false,
    );

/// Every file and directory under the directories the script writes to.
Set<String> _written() => {
  for (final directory in [_home, _pubCache, _checkout])
    for (final entity in directory.listSync(recursive: true)) entity.path,
};

/// What the script prints for `--list`, as (url, sha256, destination).
List<(String, String, String)> _listed(ProcessResult result) {
  expect(result.exitCode, 0, reason: '${result.stderr}');
  return [
    for (final line in const LineSplitter().convert(result.stdout as String))
      if (line.split('\t') case [final url, final sha256, final path])
        (url, sha256, path),
  ];
}

void main() {
  late List<int> tiny;

  setUp(() async {
    _root = Directory.systemTemp.createTempSync('meteor-prefetch-test-');
    _checkout = Directory(_in(_root, 'checkout'))..createSync();
    _home = Directory(_in(_root, 'home'))..createSync();
    _pubCache = Directory(_in(_root, 'pub-cache'))..createSync();
    Directory(_in(_checkout, 'tool')).createSync();
    File('tool/prefetch.py').copySync(_in(_checkout, 'tool/prefetch.py'));
    _mirror = await _Mirror.start();

    tiny = await _packageArchive('tiny', '1.0.0');
    _mirror.files['/pub/tiny/1.0.0.tar.gz'] = tiny;
    _write(
      _in(_checkout, 'pubspec.yaml'),
      'name: fixture\nenvironment:\n  sdk: ^3.0.0\n'
      'dependencies:\n  tiny: 1.0.0\n',
    );
    final lock = _lockFile({'tiny': ('1.0.0', _sha256(tiny))});
    _write(_in(_checkout, 'pubspec.lock'), lock);
    _write(_in(_checkout, 'packages/meteor_fcm/app.pubspec.lock'), lock);
    _write(_in(_checkout, 'flatpak/generated-sources/libwebrtc.json'), '[]');
    _mirrorEverything();
  });

  tearDown(() async {
    await _mirror.stop();
    _root.deleteSync(recursive: true);
  });

  /// `pub get` with no way to reach a server, so it passes only when the
  /// cache has all the lock file names.
  Future<ProcessResult> pubGetWithoutNetwork() => Process.run(
    'dart',
    ['pub', 'get', '--enforce-lockfile'],
    workingDirectory: _checkout.path,
    environment: {
      'PUB_CACHE': _pubCache.path,
      for (final proxy in ['http_proxy', 'https_proxy'])
        proxy: 'http://127.0.0.1:9',
      'no_proxy': '',
      // pub also asks which versions exist, to tell of newer ones, and goes
      // on without an answer once it has given up asking.
      'PUB_MAX_HTTP_RETRIES': '1',
    },
  );

  test('pub resolves the lock file from fetched packages alone, and leaves it '
      'as it was', () async {
    final lock = File(_in(_checkout, 'pubspec.lock'));
    final before = lock.readAsStringSync();

    final result = await _prefetch();
    await _mirror.stop();
    final get = await pubGetWithoutNetwork();

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, contains('1 fetched, 0 already in place'));
    expect(
      File(_in(_pubCache, 'hosted/pub.dev/tiny-1.0.0/lib/tiny.dart'))
          .readAsStringSync(),
      'const answer = 42;\n',
    );
    expect(
      File(_in(_pubCache, 'hosted-hashes/pub.dev/tiny-1.0.0.sha256'))
          .readAsStringSync(),
      _sha256(tiny),
    );
    expect(get.exitCode, 0, reason: '${get.stdout}${get.stderr}');
    expect(lock.readAsStringSync(), before);
  });

  test('a package the mirror changed is refused and leaves nothing '
      'behind', () async {
    _mirror.files['/pub/tiny/1.0.0.tar.gz'] = await _packageArchive(
      'tiny',
      '1.0.1',
    );
    final before = _written();

    final result = await _prefetch();

    expect(result.exitCode, 1);
    expect(result.stderr, contains('expected ${_sha256(tiny)}'));
    expect(_written().difference(before), {
      _in(_pubCache, '_temp'),
    }, reason: 'only the empty directory downloads wait in may stay');
    expect(Directory(_in(_pubCache, '_temp')).listSync(), isEmpty);
  });

  test('a file the mirror changed is refused, and so is one that is not an '
      'archive', () async {
    _write(_in(_checkout, 'flatpak/cc.lxy.meteor.yml'), '''
modules:
  - name: meteor
    sources:
      - generated-sources/files.json
''');
    final pinned = utf8.encode('pinned');
    _write(
      _in(_checkout, 'flatpak/generated-sources/files.json'),
      jsonEncode([
        {
          'type': 'file',
          'url': 'https://files.invalid/a/file.bin',
          'sha256': _sha256(pinned),
        },
      ]),
    );
    _mirror.files['/files.invalid/a/file.bin'] = utf8.encode('changed');
    final before = _written();

    final changed = await _prefetch(['flatpak']);

    expect(changed.exitCode, 1);
    expect(changed.stderr, contains('expected ${_sha256(pinned)}'));
    expect(_written().difference(before), {
      _in(_checkout, '.flatpak-builder'),
      _in(_checkout, '.flatpak-builder/downloads'),
      _in(_checkout, '.flatpak-builder/downloads/${_sha256(pinned)}'),
    });

    final notAnArchive = utf8.encode('not an archive');
    _write(
      _in(_checkout, 'pubspec.lock'),
      _lockFile({'tiny': ('1.0.0', _sha256(notAnArchive))}),
    );
    _write(
      _in(_checkout, 'packages/meteor_fcm/app.pubspec.lock'),
      _lockFile({'tiny': ('1.0.0', _sha256(notAnArchive))}),
    );
    _mirror.files['/pub/tiny/1.0.0.tar.gz'] = notAnArchive;

    final unreadable = await _prefetch();

    expect(unreadable.exitCode, 1);
    expect(Directory(_in(_pubCache, 'hosted')).existsSync(), isFalse);
    expect(Directory(_in(_pubCache, 'hosted-hashes')).existsSync(), isFalse);
    expect(Directory(_in(_pubCache, '_temp')).listSync(), isEmpty);
  });

  test('fetching again asks the mirror for nothing, and for a package only '
      'when its checksum is not on record', () async {
    await _prefetch();
    final afterFirst = _mirror.requests.length;

    final again = await _prefetch();

    expect(again.exitCode, 0, reason: '${again.stderr}');
    expect(again.stdout, contains('0 fetched, 1 already in place'));
    expect(_mirror.requests, hasLength(afterFirst));

    // A directory without its checksum is one nothing vouches for.
    File(_in(_pubCache, 'hosted-hashes/pub.dev/tiny-1.0.0.sha256'))
        .deleteSync();
    _write(_in(_pubCache, 'hosted/pub.dev/tiny-1.0.0/lib/tiny.dart'), 'evil');

    final repaired = await _prefetch();

    expect(repaired.exitCode, 0, reason: '${repaired.stderr}');
    expect(_mirror.requests, hasLength(afterFirst + 1));
    expect(
      File(_in(_pubCache, 'hosted/pub.dev/tiny-1.0.0/lib/tiny.dart'))
          .readAsStringSync(),
      'const answer = 42;\n',
    );
  });

  test('a lock file that PUB_HOSTED_URL rewrote is refused', () async {
    final lock = File(_in(_checkout, 'pubspec.lock'));
    lock.writeAsStringSync(
      lock.readAsStringSync().replaceFirst(
        'https://pub.dev',
        'https://mirror.invalid/pub',
      ),
    );

    final result = await _prefetch();

    expect(result.exitCode, 1);
    expect(
      result.stderr,
      contains('takes tiny from https://mirror.invalid/pub'),
    );
    expect(_mirror.requests, isEmpty);
  });

  test('Flatpak sources of this machine go where flatpak-builder keeps '
      'downloads, and the prebuilt libwebrtc into its package', () async {
    final crate = utf8.encode('a crate');
    final other = utf8.encode('for another machine');
    final library = utf8.encode('a library');
    final machine = (await Process.run('uname', ['-m'])).stdout.trim();
    final otherMachine = machine == 'aarch64' ? 'x86_64' : 'aarch64';
    _write(_in(_checkout, 'flatpak/cc.lxy.meteor.yml'), '''
modules:
  - generated-sources/sdk.json
  - name: meteor
    sources:
      - type: dir
        path: ..
      - generated-sources/cargo.json
''');
    _write(
      _in(_checkout, 'flatpak/generated-sources/sdk.json'),
      jsonEncode({
        'name': 'flutter',
        'sources': [
          {
            'type': 'git',
            'url': 'https://github.com/flutter/flutter.git',
            'commit': 'c0ffee',
          },
          {
            'type': 'archive',
            'only-arches': [otherMachine],
            'url': 'https://storage.googleapis.com/other/artifacts.zip',
            'sha256': _sha256(other),
          },
          {'type': 'patch', 'path': '../patches/shared.sh.patch'},
        ],
      }),
    );
    _write(
      _in(_checkout, 'flatpak/generated-sources/cargo.json'),
      jsonEncode([
        {
          'type': 'archive',
          'archive-type': 'tar-gzip',
          'url': 'https://static.crates.io/crates/cfg-if/cfg-if-1.0.4.crate',
          'sha256': _sha256(crate),
          'dest': 'cargo/vendor/cfg-if-1.0.4',
        },
        {'type': 'inline', 'contents': '{}', 'dest': 'cargo/vendor'},
      ]),
    );
    // Not in the manifest, so not a source of the Flatpak.
    _write(
      _in(_checkout, 'flatpak/generated-sources/libwebrtc.json'),
      jsonEncode([
        for (final (arch, contents) in [
          (machine, library),
          (otherMachine, other),
        ])
          {
            'type': 'file',
            'url': 'https://github.com/webrtc/releases/libwebrtc-$arch.zip',
            'sha256': _sha256(contents),
            'dest':
                '.pub-cache/hosted/pub.dev/tiny-1.0.0/third_party/downloads',
            'only-arches': [arch],
          },
      ]),
    );
    _mirror.files['/crates/cfg-if/1.0.4/download'] = crate;
    _mirror.files['/github.com/webrtc/releases/libwebrtc-$machine.zip'] =
        library;

    final withoutPackage = await _prefetch(['flatpak', 'app']);
    Directory(_in(_pubCache, 'hosted/pub.dev/tiny-1.0.0/third_party'))
        .createSync();
    final result = await _prefetch(['flatpak', 'app']);

    expect(withoutPackage.exitCode, 1);
    expect(withoutPackage.stderr, contains('third_party is missing'));
    expect(result.exitCode, 0, reason: '${result.stderr}');
    final downloads = Directory(_in(_checkout, '.flatpak-builder/downloads'));
    expect(
      {
        for (final file
            in downloads.listSync(recursive: true).whereType<File>())
          file.path.substring(downloads.path.length + 1),
      },
      {'${_sha256(crate)}/cfg-if-1.0.4.crate'},
    );
    expect(
      File(
        _in(
          _pubCache,
          'hosted/pub.dev/tiny-1.0.0/third_party/downloads/'
          'libwebrtc-$machine.zip',
        ),
      ).readAsBytesSync(),
      library,
    );
    expect(_mirror.requests, isNot(contains(contains('other'))));

    // A file that is there counts by what it holds, not by its name.
    final placed = File(
      '${downloads.path}/${_sha256(crate)}/cfg-if-1.0.4.crate',
    )..writeAsStringSync('cut short');
    final repaired = await _prefetch(['flatpak']);

    expect(repaired.stdout, contains('1 fetched, 0 already in place'));
    expect(placed.readAsBytesSync(), crate);
  });

  test('a pin that leads out of its cache is refused before anything is '
      'fetched', () async {
    final sha256 = _sha256(tiny);
    final lock = File(_in(_checkout, 'pubspec.lock'));
    final packages = lock.readAsStringSync();
    final outside = File(_in(_root, 'outside-1.0.0/kept'));
    _write(outside.path, 'kept');
    void flatpakSource(Map<String, Object> source) {
      _write(_in(_checkout, 'flatpak/cc.lxy.meteor.yml'), '''
modules:
  - name: meteor
    sources:
      - generated-sources/cargo.json
''');
      _write(
        _in(_checkout, 'flatpak/generated-sources/cargo.json'),
        jsonEncode([
          {'type': 'file', ...source},
        ]),
      );
    }

    void libwebrtc(String dest) => _write(
      _in(_checkout, 'flatpak/generated-sources/libwebrtc.json'),
      jsonEncode([
        {
          'type': 'file',
          'url': 'https://github.com/webrtc/libwebrtc.zip',
          'sha256': sha256,
          'dest': dest,
        },
      ]),
    );

    final refused = <(String, List<String>, void Function())>[
      (
        "'../../../outside-1.0.0' is not the name of a file",
        ['app'],
        () => lock.writeAsStringSync(
          _lockFile({'../../../outside': ('1.0.0', sha256)}),
        ),
      ),
      (
        "pinned to '../../../outside', which is not a SHA-256",
        ['app'],
        () => lock.writeAsStringSync(
          _lockFile({'tiny': ('1.0.0', '../../../outside')}),
        ),
      ),
      (
        "'/tmp/payload' is not the name of a file",
        ['flatpak'],
        () => flatpakSource({
          'url': 'https://static.crates.io/crates/%2Ftmp%2Fpayload',
          'sha256': sha256,
        }),
      ),
      (
        "'C:payload' is not the name of a file",
        ['flatpak'],
        () => flatpakSource({
          'url': 'https://static.crates.io/crates/C%3Apayload',
          'sha256': sha256,
        }),
      ),
      (
        "'..' is not the name of a file",
        ['flatpak'],
        () => flatpakSource({
          'url': 'https://static.crates.io/crates/payload',
          'sha256': '..',
        }),
      ),
      (
        '/outside/downloads is not in a package of the pub cache',
        ['app'],
        () => libwebrtc('/outside/downloads'),
      ),
      (
        'outside ${_in(_pubCache, 'hosted/pub.dev')}',
        ['app'],
        () => libwebrtc('.pub-cache/hosted/pub.dev/../../../outside-1.0.0'),
      ),
    ];
    for (final (problem, groups, arrange) in refused) {
      lock.writeAsStringSync(packages);
      arrange();
      for (final arguments in [
        groups,
        ['--list', ...groups],
      ]) {
        final result = await _prefetch(arguments);

        expect(result.exitCode, 1, reason: problem);
        expect(result.stderr, contains(problem));
      }
    }

    expect(_mirror.requests, isEmpty);
    expect(_pubCache.listSync(), isEmpty);
    expect(Directory(_in(_checkout, '.flatpak-builder')).existsSync(), isFalse);
    expect(outside.parent.listSync().single.path, outside.path);
    expect(outside.readAsStringSync(), 'kept');
  });

  test('the homeserver and the compilers are fetched as their scripts pin '
      'them, and without rules from where they pin them', () async {
    final server = utf8.encode('#!/bin/sh\n');
    final archive = utf8.encode('an archive');
    // The pins as they are, but of files this test has, on a server it plays.
    String onMirror(String path, List<int> contents) =>
        File(path)
            .readAsStringSync()
            .replaceAll('https://', '${_mirror.url}/')
            .replaceAll(RegExp(r'\b[0-9a-f]{64}\b'), _sha256(contents));
    const script = 'tool/e2e/homeservers/continuwuity.sh';
    _write(_in(_checkout, script), onMirror(script, server));
    _write(
      _in(_checkout, 'tool/libwebrtc/sources.json'),
      onMirror('tool/libwebrtc/sources.json', archive),
    );
    File(_in(_home, '.config/meteor-build/mirrors.toml')).deleteSync();
    const groups = ['e2e', 'libwebrtc', 'libwebrtc-windows'];
    final pins = _listed(await _prefetch(['--list', ...groups]));
    for (final (url, sha256, _) in pins) {
      _mirror.files[Uri.parse(url).path] = sha256 == _sha256(server)
          ? server
          : archive;
    }

    final result = await _prefetch(groups);
    await _mirror.stop();
    final binary = await Process.run(
      'bash',
      [_in(_checkout, script)],
      environment: {'HOME': _home.path, 'PATH': '/usr/bin:/bin'},
      includeParentEnvironment: false,
    );

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, contains('5 fetched, 1 already in place'));
    expect(
      {
        for (final file in Directory(
          _in(_home, '.cache/meteor-libwebrtc/downloads'),
        ).listSync())
          file.uri.pathSegments.last,
      },
      {
        for (final (url, sha256, _) in pins)
          if (sha256 == _sha256(archive)) Uri.parse(url).pathSegments.last,
      },
    );
    // A build for the other architecture takes its runtime libraries from
    // that one's LLVM, so both are fetched whatever this machine is.
    expect(
      pins.map((pin) => pin.$1),
      containsAll([
        endsWith('-Linux-ARM64.tar.zst'),
        endsWith('-Linux-X64.tar.zst'),
        endsWith('-aarch64-pc-windows-msvc.tar.xz'),
        endsWith('-x86_64-pc-windows-msvc.tar.xz'),
      ]),
    );
    // The script that runs the server takes it without downloading.
    expect(binary.exitCode, 0, reason: '${binary.stderr}');
    final path = (binary.stdout as String).trim();
    expect(path, startsWith(_in(_home, '.cache/meteor-e2e/continuwuity-')));
    expect(File(path).readAsBytesSync(), server);
    expect(File(path).statSync().modeString(), 'rwxr-xr-x');
  });

  test('the packages of the Flutter tool come from the lock file of the SDK '
      'on PATH', () async {
    final tool = await _packageArchive('tool_dependency', '2.0.0');
    _mirror.files['/pub/tool_dependency/2.0.0.tar.gz'] = tool;
    _write(_in(_root, 'sdk/bin/flutter'), '');
    _write(
      _in(_root, 'sdk/pubspec.lock'),
      _lockFile({'tool_dependency': ('2.0.0', _sha256(tool))}),
    );
    Directory(_in(_root, 'bin')).createSync();
    Link(_in(_root, 'bin/flutter')).createSync(_in(_root, 'sdk/bin/flutter'));
    await Process.run('chmod', ['+x', _in(_root, 'sdk/bin/flutter')]);

    final result = await _prefetch(['flutter']);

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(
      Directory(_in(_pubCache, 'hosted/pub.dev')).listSync().single.path,
      endsWith('/tool_dependency-2.0.0'),
    );
  });

  group('this repository', () {
    Future<List<(String, String, String)>> listed(List<String> groups) async =>
        _listed(
          await Process.run(
            'python3',
            [
              'tool/prefetch.py',
              '--list',
              '--mirrors',
              _in(_home, '.config/meteor-build/mirrors.toml'),
              ...groups,
            ],
            environment: {'PUB_CACHE': _pubCache.path, 'HOME': _home.path},
          ),
        );

    test('lists every hosted package of the lock files once', () async {
      final locked = {
        for (final lock in [
          'pubspec.lock',
          'packages/meteor_fcm/app.pubspec.lock',
        ])
          for (final match in RegExp(
            r'sha256: "?([0-9a-f]{64})',
          ).allMatches(File(lock).readAsStringSync()))
            match[1]!,
      };

      final pins = [
        for (final (url, sha256, path) in await listed(['app']))
          if (path.startsWith(_in(_pubCache, 'hosted/pub.dev/')) &&
              !path.contains('/third_party/'))
            (url, sha256),
      ];

      expect(locked.length, greaterThan(100));
      expect({for (final (_, sha256) in pins) sha256}, locked);
      expect(pins, hasLength(locked.length));
      expect(
        pins.map((pin) => pin.$1),
        everyElement(
          matches(RegExp(r'^http://127\.0\.0\.1:\d+/pub/\w+/[^/]+\.tar\.gz$')),
        ),
      );
    });

    test('lists every download of the Flatpak manifest for this machine, '
        'crates by the rule for them', () async {
      final machine = (await Process.run('uname', ['-m'])).stdout.trim();
      final pinned = <String>{};
      for (final name in ['cargo', 'flutter-sdk', 'libwebrtc', 'pub']) {
        final decoded = jsonDecode(
          File('flatpak/generated-sources/$name.json').readAsStringSync(),
        );
        final sources = (decoded is Map ? decoded['sources'] : decoded) as List;
        for (final source in sources.cast<Map<String, dynamic>>()) {
          final arches = source['only-arches'] as List?;
          if (source['url'] != null &&
              source['sha256'] != null &&
              (arches == null || arches.contains(machine))) {
            pinned.add(source['sha256'] as String);
          }
        }
      }

      final pins = await listed(['flatpak']);

      expect(pinned.length, greaterThan(500));
      expect({for (final (_, sha256, _) in pins) sha256}, pinned);
      for (final (url, sha256, path) in pins) {
        expect(
          path,
          startsWith(
            '${Directory.current.path}/.flatpak-builder/downloads/$sha256/',
          ),
        );
        expect(url, startsWith(_mirror.url));
      }
      expect(
        pins.map((pin) => pin.$1),
        contains(matches(RegExp(r'/crates/[\w-]+/[^/]+/download$'))),
      );
    });

    test('takes the libwebrtc of a Windows build from its own pins', () async {
      final pinned = (jsonDecode(
        File('flatpak/generated-sources/libwebrtc-windows.json')
            .readAsStringSync(),
      ) as List).cast<Map<String, dynamic>>();
      for (final (machine, arch) in [
        ('ARM64', 'aarch64'),
        ('AMD64', 'x86_64'),
      ]) {
        final source = pinned.singleWhere(
          (source) => (source['only-arches'] as List).contains(arch),
        );
        final url = source['url'] as String;
        final result = await Process.run('python3', [
          '-c',
          '''
import sys
sys.path.insert(0, 'tool')
import prefetch
host = prefetch.Host('Windows', prefetch.FLATPAK_ARCHES[sys.argv[1].lower()], prefetch.Path('/home/me'), {'PUB_CACHE': '/pub'})
for pin in prefetch.prebuilt_libwebrtc(host):
    print(pin.url, pin.sha256, pin.path.as_posix(), sep='\\t')
''',
          machine,
        ]);

        expect(url, contains('libwebrtc-win-'));
        expect(_listed(result), [
          (
            url,
            source['sha256'],
            '/pub/${(source['dest'] as String).substring('.pub-cache/'.length)}/${url.split('/').last}',
          ),
        ]);
      }
    });

    test('finds the pub cache of Windows where pub does', () async {
      Future<ProcessResult> pubCache(Map<String, String> environment) =>
          Process.run('python3', [
            '-c',
            '''
import json, sys
sys.path.insert(0, 'tool')
import prefetch
host = prefetch.Host('Windows', 'aarch64', prefetch.Path('/home/me'), json.loads(sys.argv[1]))
try:
    print(host.pub_cache.as_posix())
except prefetch.Problem as problem:
    sys.exit(str(problem))
''',
            jsonEncode(environment),
          ]);

      final moved = await pubCache({'LOCALAPPDATA': '/data/local'});
      final chosen = await pubCache({
        'LOCALAPPDATA': '/data/local',
        'PUB_CACHE': '/pub',
      });
      final neither = await pubCache({});

      expect(moved.stdout, '/data/local/Pub/Cache\n');
      expect(chosen.stdout, '/pub\n');
      expect(neither.exitCode, 1);
      expect(neither.stderr, contains('neither PUB_CACHE nor LOCALAPPDATA'));
    });

    test('reads the GStreamer installer as the hook pins it', () async {
      for (final (machine, architecture) in [
        ('ARM64', Architecture.arm64),
        ('AMD64', Architecture.x64),
      ]) {
        final release = GStreamerRelease.of(architecture)!;
        final result = await Process.run('python3', [
          '-c',
          '''
import sys
sys.path.insert(0, 'tool')
import prefetch
host = prefetch.Host('Windows', prefetch.FLATPAK_ARCHES[sys.argv[1].lower()], prefetch.Path('/home/me'), {'USERPROFILE': '/home/me'})
for pin in prefetch.gstreamer_installer(host):
    print(pin.url, pin.sha256, pin.path.as_posix(), sep='\\t')
''',
          machine,
        ]);

        expect(_listed(result), [
          (
            '${release.download}',
            release.sha256,
            '/home/me/AppData/Local/meteor-build/gstreamer/${release.installer}',
          ),
        ]);
      }
    });
  });
}
