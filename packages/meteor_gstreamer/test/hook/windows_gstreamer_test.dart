import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../hook/src/windows_gstreamer.dart';
import 'fake_pe.dart';

void main() {
  late Directory temp;

  setUp(() => temp = Directory.systemTemp.createTempSync('gstreamer_hook'));
  tearDown(() => temp.deleteSync(recursive: true));

  group('GStreamerRelease.of', () {
    test('pins an official installer for each Windows architecture', () {
      final arm64 = GStreamerRelease.of(Architecture.arm64)!;
      final x64 = GStreamerRelease.of(Architecture.x64)!;

      expect(arm64.installer, 'gstreamer-1.0-msvc-arm64-1.28.8.exe');
      expect(
        '${arm64.download}',
        'https://gstreamer.freedesktop.org/data/pkg/windows/1.28.8/msvc/'
            'gstreamer-1.0-msvc-arm64-1.28.8.exe',
      );
      expect(x64.installer, 'gstreamer-1.0-msvc-x86_64-1.28.8.exe');
      expect(arm64.sha256, hasLength(64));
      expect(x64.sha256, isNot(arm64.sha256));
    });

    test('has none for an architecture GStreamer does not publish', () {
      expect(GStreamerRelease.of(Architecture.ia32), isNull);
    });
  });

  group('fetch', () {
    final content = Uint8List.fromList(List.generate(4096, (i) => i % 251));
    late HttpServer server;
    late List<String?> ranges;
    late bool honoursRanges;

    setUp(() async {
      ranges = [];
      honoursRanges = true;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final range = request.headers.value(HttpHeaders.rangeHeader);
        ranges.add(range);
        if (range != null && honoursRanges) {
          final from = int.parse(
            range.substring('bytes='.length).split('-')[0],
          );
          if (from >= content.length) {
            request.response.statusCode =
                HttpStatus.requestedRangeNotSatisfiable;
          } else {
            request.response
              ..statusCode = HttpStatus.partialContent
              ..add(Uint8List.sublistView(content, from));
          }
        } else {
          request.response.add(content);
        }
        await request.response.close();
      });
    });
    tearDown(() => server.close(force: true));

    GStreamerRelease release({Uint8List? expected}) => GStreamerRelease(
      version: '1.0',
      architecture: 'arm64',
      installer: 'gstreamer.exe',
      sha256: '${sha256.convert(expected ?? content)}',
      download: Uri.parse('http://127.0.0.1:${server.port}/gstreamer.exe'),
    );

    File installer() => File.fromUri(temp.uri.resolve('gstreamer.exe'));
    File partial() => File.fromUri(temp.uri.resolve('gstreamer.exe.part'));

    test('downloads the installer and checks it', () async {
      final file = await release().fetch(temp);

      expect(file.path, installer().path);
      expect(file.readAsBytesSync(), content);
      expect(partial().existsSync(), isFalse);
      expect(ranges, [null]);
    });

    test('does not download an installer that is already there', () async {
      installer().writeAsBytesSync(content);

      await release().fetch(temp);

      expect(ranges, isEmpty);
    });

    test('replaces an installer with another checksum', () async {
      installer().writeAsBytesSync([1, 2, 3]);

      final file = await release().fetch(temp);

      expect(file.readAsBytesSync(), content);
    });

    test('continues a download that broke off', () async {
      partial().writeAsBytesSync(Uint8List.sublistView(content, 0, 1000));

      final file = await release().fetch(temp);

      expect(ranges, ['bytes=1000-']);
      expect(file.readAsBytesSync(), content);
    });

    test('starts over when the server sends the whole file again', () async {
      honoursRanges = false;
      partial().writeAsBytesSync(Uint8List.sublistView(content, 0, 1000));

      final file = await release().fetch(temp);

      expect(file.readAsBytesSync(), content);
    });

    test('refuses a download with another checksum and drops it', () async {
      final pinned = release(expected: Uint8List.fromList([1, 2, 3]));

      await expectLater(pinned.fetch(temp), throwsStateError);

      expect(installer().existsSync(), isFalse);
      expect(partial().existsSync(), isFalse);
    });

    test('starts over when the server has nothing left to send', () async {
      partial().writeAsBytesSync([...content, 0]);

      final file = await release().fetch(temp);

      expect(ranges, ['bytes=4097-', null]);
      expect(file.readAsBytesSync(), content);
    });

    test('uses a finished download that was not renamed yet without asking '
        'the server', () async {
      partial().writeAsBytesSync(content);

      final file = await release().fetch(temp);

      expect(ranges, isEmpty);
      expect(file.path, installer().path);
      expect(file.readAsBytesSync(), content);
      expect(partial().existsSync(), isFalse);
    });
  });

  group('install', () {
    final content = Uint8List.fromList([4, 5, 6]);
    GStreamerRelease pinned(Uint8List installer) => GStreamerRelease(
      version: '1.0',
      architecture: 'arm64',
      installer: 'gstreamer.exe',
      sha256: '${sha256.convert(installer)}',
      // Nothing listens there, as when the machine is offline.
      download: Uri.parse('http://127.0.0.1:1/gstreamer.exe'),
    );
    final release = pinned(content);
    late List<List<String>> runs;

    File cached(String path) => File.fromUri(temp.uri.resolve(path));
    void provideInstaller([Uint8List? bytes]) =>
        cached('gstreamer.exe').writeAsBytesSync(bytes ?? content);

    setUp(() {
      runs = [];
      provideInstaller();
    });

    Future<ProcessResult> Function(String, List<String>) installer({
      int exitCode = 0,
    }) => (executable, arguments) async {
      runs.add([executable, ...arguments]);
      final target = arguments
          .singleWhere((argument) => argument.startsWith('/DIR='))
          .substring('/DIR='.length);
      File('$target/bin/gstreamer-1.0-0.dll')
        ..createSync(recursive: true)
        ..writeAsStringSync('core ${runs.length}');
      File('$target/lib/gstreamer-1.0/gstplayback.dll')
        ..createSync(recursive: true)
        ..writeAsStringSync('playback');
      return ProcessResult(1, exitCode, '', '');
    };

    test('installs portably into the cache and drops the installer', () async {
      final installed = await release.install(temp, run: installer());

      expect(installed.path, temp.uri.resolve('gstreamer/').toFilePath());
      expect(cached('gstreamer/bin/gstreamer-1.0-0.dll').existsSync(), isTrue);
      expect(runs.single.first, temp.uri.resolve('gstreamer.exe').toFilePath());
      expect(
        runs.single,
        containsAll(['/VERYSILENT', '/CURRENTUSER', '/portable=1']),
      );
      expect(cached('gstreamer.exe').existsSync(), isFalse);
    });

    test('uses what an earlier build installed', () async {
      await release.install(temp, run: installer());

      await release.install(temp, run: installer());

      expect(runs, hasLength(1));
    });

    test('an installer that fails leaves nothing a build would use', () async {
      await expectLater(
        release.install(temp, run: installer(exitCode: 3)),
        throwsA(isA<ProcessException>()),
      );
      expect(
        Directory.fromUri(temp.uri.resolve('gstreamer/')).existsSync(),
        isFalse,
      );

      await release.install(temp, run: installer());

      expect(runs, hasLength(2));
      expect(
        Directory.fromUri(temp.uri.resolve('gstreamer/')).existsSync(),
        isTrue,
      );
    });

    test('installs anew into a directory that is there but empty', () async {
      Directory.fromUri(temp.uri.resolve('gstreamer/')).createSync();

      await release.install(temp, run: installer());

      expect(runs, hasLength(1));
      expect(cached('gstreamer/bin/gstreamer-1.0-0.dll').existsSync(), isTrue);
    });

    for (final (damage, inflict) in [
      ('lost a file', (File file) => file.deleteSync()),
      ('a file of another size', (File file) => file.writeAsStringSync('?')),
    ]) {
      test('installs anew over an installation with $damage', () async {
        await release.install(temp, run: installer());
        inflict(cached('gstreamer/lib/gstreamer-1.0/gstplayback.dll'));
        provideInstaller();

        await release.install(temp, run: installer());

        expect(runs, hasLength(2));
        expect(
          cached('gstreamer/lib/gstreamer-1.0/gstplayback.dll')
              .readAsStringSync(),
          'playback',
        );
        expect(
          cached('gstreamer/bin/gstreamer-1.0-0.dll').readAsStringSync(),
          'core 2',
        );
      });
    }

    test('installs anew when the record of the installation is unreadable, '
        'and keeps what that one installs', () async {
      await release.install(temp, run: installer());
      cached('gstreamer/${GStreamerRelease.installRecord}')
          .writeAsStringSync('{"version"');
      provideInstaller();

      await release.install(temp, run: installer());
      await release.install(temp, run: installer());

      expect(runs, hasLength(2));
    });

    test('installs anew when another installer is pinned for the same '
        'version', () async {
      await release.install(temp, run: installer());
      final replaced = Uint8List.fromList([7, 8, 9]);
      provideInstaller(replaced);

      await pinned(replaced).install(temp, run: installer());

      expect(runs, hasLength(2));
      expect(
        cached('gstreamer/bin/gstreamer-1.0-0.dll').readAsStringSync(),
        'core 2',
      );
    });

    test('offline, tells what is wrong with the installation and how to '
        'get another', () async {
      await release.install(temp, run: installer());
      cached('gstreamer/lib/gstreamer-1.0/gstplayback.dll').deleteSync();

      await expectLater(
        release.install(temp, run: installer()),
        throwsA(
          isA<GStreamerUnavailable>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('GStreamer 1.0 for arm64'),
              contains(temp.uri.resolve('gstreamer/').toFilePath()),
              contains('has lost or changed lib/gstreamer-1.0/gstplayback.dll'),
              contains('http://127.0.0.1:1/gstreamer.exe'),
              contains(temp.uri.resolve('gstreamer.exe').toFilePath()),
              contains(release.sha256),
            ),
          ),
        ),
      );

      expect(runs, hasLength(1));
      expect(cached('gstreamer/bin/gstreamer-1.0-0.dll').existsSync(), isTrue);
    });

    test('offline without any installation says so', () async {
      cached('gstreamer.exe').deleteSync();

      await expectLater(
        release.install(temp, run: installer()),
        throwsA(
          isA<GStreamerUnavailable>().having(
            (error) => error.message,
            'message',
            contains('does not exist'),
          ),
        ),
      );
    });

    test('builds in several processes install once between them', () async {
      final dart = File(
        '${Platform.environment['FLUTTER_ROOT']}/bin/cache/dart-sdk/bin/'
        '${Platform.isWindows ? 'dart.exe' : 'dart'}',
      );
      final workers = [
        for (var index = 0; index < 4; index++)
          await Process.start(dart.path, [
            'test/hook/install_worker.dart',
            temp.path,
            release.sha256,
          ]),
      ];
      addTearDown(() {
        for (final worker in workers) {
          worker.kill();
        }
      });
      var ready = 0;
      var installing = 0;
      final allReady = Completer<void>();
      final output = [
        for (final worker in workers)
          worker.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .forEach((line) {
                if (line == 'ready' && ++ready == workers.length) {
                  allReady.complete();
                }
                if (line == 'installing') {
                  installing++;
                  // Lets this one finish; the others have long reached
                  // the lock or, without one, their own installer.
                  worker.stdin.writeln();
                }
              }),
      ];

      await allReady.future;
      for (final worker in workers) {
        worker.stdin.writeln();
      }

      expect(
        await Future.wait([for (final worker in workers) worker.exitCode]),
        everyElement(0),
      );
      await Future.wait(output);
      expect(installing, 1);
      expect(cached('gstreamer/bin/gstreamer-1.0-0.dll').existsSync(), isTrue);
    });
  });

  test('the build looks for GStreamer in the installation only', () {
    final installed = Directory.fromUri(temp.uri.resolve('gstreamer/'));

    final environment = buildEnvironment(installed);

    expect(
      environment['PKG_CONFIG'],
      installed.uri.resolve('bin/pkg-config.exe').toFilePath(),
    );
    expect(
      environment['PKG_CONFIG_PATH'],
      installed.uri.resolve('lib/pkgconfig').toFilePath(),
    );
    expect(environment['PKG_CONFIG_ALLOW_CROSS'], '1');
  });

  group('runtimeLibraries', () {
    late Directory installed;

    File write(String path, Uint8List image) =>
        File.fromUri(installed.uri.resolve(path))
          ..createSync(recursive: true)
          ..writeAsBytesSync(image);

    setUp(() {
      installed = Directory.fromUri(temp.uri.resolve('gstreamer/'));
      write(
        'lib/gstreamer-1.0/gstplayback.dll',
        fakeDll(imports: ['GSTREAMER-1.0-0.DLL', 'KERNEL32.dll']),
      );
      write(
        'lib/gstreamer-1.0/gstlibav.dll',
        fakeDll(imports: ['gstreamer-1.0-0.dll', 'AVCODEC-61.DLL']),
      );
      write('lib/gstreamer-1.0/gstunused.dll', fakeDll());
      write('bin/gstreamer-1.0-0.dll', fakeDll(imports: ['glib-2.0-0.dll']));
      write('bin/glib-2.0-0.dll', fakeDll(imports: ['gstreamer-1.0-0.dll']));
      write('bin/avcodec-61.dll', fakeDll(delayImports: ['avutil-59.dll']));
      write('bin/avutil-59.dll', fakeDll(imports: ['VCRUNTIME140.dll']));
      write('bin/gstvideo-1.0-0.dll', fakeDll());
      write('bin/x264-164.dll', fakeDll());
      write('bin/gst-inspect-1.0.exe', fakeDll());
    });

    List<String> names(List<File> files) =>
        [for (final file in files) file.uri.pathSegments.last]..sort();

    test('are the plugins and every library they load in turn', () {
      final library = write(
        'meteor_gstreamer.dll',
        fakeDll(imports: ['gstvideo-1.0-0.dll', 'ntdll.dll']),
      );

      final files = runtimeLibraries(
        installed,
        library: library,
        plugins: ['playback', 'libav'],
      );

      expect(names(files), [
        'avcodec-61.dll',
        'avutil-59.dll',
        'glib-2.0-0.dll',
        'gstlibav.dll',
        'gstplayback.dll',
        'gstreamer-1.0-0.dll',
        'gstvideo-1.0-0.dll',
      ]);
    });

    test('fail the build when a library a bundled one loads is in neither '
        'the installation nor Windows', () {
      File.fromUri(installed.uri.resolve('bin/avutil-59.dll')).deleteSync();
      final library = write('meteor_gstreamer.dll', fakeDll());

      expect(
        () => runtimeLibraries(
          installed,
          library: library,
          plugins: ['playback', 'libav'],
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(
              contains(
                'gstlibav.dll loads avcodec-61.dll loads avutil-59.dll, '
                'which is neither in',
              ),
              contains(installed.uri.resolve('bin/').toFilePath()),
              contains('delete ${installed.path} and build again'),
            ),
          ),
        ),
      );
    });

    test('name the plugin the installation lacks', () {
      final library = write('meteor_gstreamer.dll', fakeDll());

      expect(
        () => runtimeLibraries(
          installed,
          library: library,
          plugins: ['playback', 'dav1d'],
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('gstdav1d.dll'),
          ),
        ),
      );
    });
  });

  test('Windows provides its own libraries and the Visual C++ runtime', () {
    for (final name in [
      'kernel32.dll',
      'api-ms-win-crt-runtime-l1-1-0.dll',
      'ext-ms-win-gdi-dc-l1-2-0.dll',
      'vcruntime140.dll',
      'vcruntime140_1.dll',
      'msvcp140.dll',
      'msvcp140_1.dll',
      'ucrtbase.dll',
    ]) {
      expect(providedByWindows(name), isTrue, reason: name);
    }
    for (final name in [
      'avcodec-61.dll',
      'glib-2.0-0.dll',
      'msvcp140d.dll',
      'vcruntime140d.dll',
      'api-ms-win.dll',
      'kernel32.dll.dll',
    ]) {
      expect(providedByWindows(name), isFalse, reason: name);
    }
  });

  test('the app carries each plugin once', () {
    expect(bundledPlugins.toSet(), hasLength(bundledPlugins.length));
  });

  test('the app carries the hardware decoders along with the software '
      'ones', () {
    expect(bundledPlugins, containsAll(['d3d12', 'd3d11', 'libav', 'vpx']));
  });
}
