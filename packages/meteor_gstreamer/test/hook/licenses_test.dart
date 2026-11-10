import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../hook/src/licenses.dart';
import '../../hook/src/windows_gstreamer.dart';

void main() {
  late Directory temp;
  late Directory installed;
  late Directory output;

  final release = GStreamerRelease(
    version: '1.0',
    architecture: 'arm64',
    installer: 'gstreamer.exe',
    sha256: 'c0ffee',
    download: Uri.parse('https://gstreamer.example/gstreamer.exe'),
  );
  const known = [
    Component(
      'gstreamer-1.0',
      source: 'https://source.example/gstreamer',
      files: ['gstreamer-1.0-0.dll', 'gstcoreelements.dll'],
    ),
    Component(
      'gst-libav-1.0',
      source: 'https://source.example/gstreamer',
      licensedLike: 'gstreamer-1.0',
      files: ['gstlibav.dll'],
    ),
    Component(
      'ffmpeg',
      source: 'https://source.example/ffmpeg',
      files: ['avcodec-61.dll', 'avutil-59.dll'],
    ),
    Component(
      'flac',
      source: 'https://source.example/flac',
      files: ['flac-8.dll'],
    ),
    Component(
      'libvpx',
      source: 'https://source.example/libvpx',
      files: ['gstvpx.dll'],
    ),
    Component(
      'gst-plugins-good-1.0',
      source: 'https://source.example/gstreamer',
      files: ['gstvpx.dll'],
    ),
  ];

  File write(String path, [String text = '']) =>
      File.fromUri(installed.uri.resolve(path))
        ..createSync(recursive: true)
        ..writeAsStringSync(text);

  String read(String path) =>
      File.fromUri(output.uri.resolve(path)).readAsStringSync();

  List<String> written() {
    final root = output.absolute.uri.path;
    return [
      for (final file in output.listSync(recursive: true).whereType<File>())
        file.absolute.uri.path.substring(root.length),
    ]..sort();
  }

  setUp(() {
    temp = Directory.systemTemp.createTempSync('gstreamer_licenses');
    installed = Directory.fromUri(temp.uri.resolve('gstreamer/'));
    output = Directory.fromUri(temp.uri.resolve('app/licenses/gstreamer/'));
    write(
      'share/versions.txt',
      'gstreamer-1.0 1.0+git~abc\n'
          'gst-libav-1.0 1.0+git~abc\n'
          'gst-plugins-good-1.0 1.0+git~abc\n'
          'ffmpeg 7.1\n'
          'flac 1.4.3\n'
          'libvpx v1.14.1\n',
    );
    write('share/licenses/gstreamer-1.0/LGPL-2.0-or-later.txt', 'lgpl 2.0');
    write('share/licenses/gstreamer-1.0/README-LICENSE-INFO.txt', 'info');
    write('share/licenses/ffmpeg/LGPL-2.1-or-later.txt', 'lgpl 2.1');
    write('share/licenses/flac/COPYING.Xiph', 'xiph');
    write('share/licenses/flac/bins/GPL-2.0-or-later.txt', 'gpl');
    write('share/licenses/libvpx/LICENSE', 'bsd');
    write('share/licenses/libvpx/PATENTS', 'patents');
    write('share/licenses/gst-plugins-good-1.0/LGPL-2.0-or-later.txt', 'good');
    write('share/licenses/x264/GPL-2.0-or-later.txt', 'gpl');
  });
  tearDown(() => temp.deleteSync(recursive: true));

  void license(List<String> bundled) => writeLicenses(
    installed: installed,
    release: release,
    bundled: bundled,
    output: output,
    known: known,
  );

  group('writeLicenses', () {
    test('places the texts of the projects in the bundled files, and of no '
        'other', () {
      license(['gstreamer-1.0-0.dll', 'AVCODEC-61.dll', 'FLAC-8.dll']);

      expect(written(), [
        'README.txt',
        'ffmpeg/LGPL-2.1-or-later.txt',
        'flac/COPYING.Xiph',
        'gstreamer-1.0/LGPL-2.0-or-later.txt',
        'gstreamer-1.0/README-LICENSE-INFO.txt',
      ]);
      expect(read('ffmpeg/LGPL-2.1-or-later.txt'), 'lgpl 2.1');
      expect(read('gstreamer-1.0/LGPL-2.0-or-later.txt'), 'lgpl 2.0');
    });

    test('tells the release, and the version, source and files of each '
        'project', () {
      license(['gstreamer-1.0-0.dll', 'avcodec-61.dll', 'avutil-59.dll']);

      final readme = read('README.txt');
      expect(readme, contains('GStreamer 1.0'));
      expect(readme, contains('https://gstreamer.example/gstreamer.exe'));
      expect(readme, contains('SHA-256 c0ffee'));
      expect(readme, contains('cerbero (tag 1.0)'));
      expect(
        readme,
        contains(
          'ffmpeg 7.1\n'
          '  https://source.example/ffmpeg\n'
          '  avcodec-61.dll, avutil-59.dll\n',
        ),
      );
      expect(
        readme,
        contains(
          'gstreamer-1.0 1.0+git~abc\n'
          '  https://source.example/gstreamer\n'
          '  gstreamer-1.0-0.dll\n',
        ),
      );
      expect(readme, isNot(contains('flac')));
    });

    test('a file with the code of two projects brings the texts of '
        'both', () {
      license(['gstvpx.dll']);

      expect(written(), [
        'README.txt',
        'gst-plugins-good-1.0/LGPL-2.0-or-later.txt',
        'libvpx/LICENSE',
        'libvpx/PATENTS',
      ]);
    });

    test('a module the release has no texts for gets those of the one it '
        'is licensed like', () {
      license(['gstlibav.dll']);

      expect(written(), [
        'README.txt',
        'gst-libav-1.0/LGPL-2.0-or-later.txt',
        'gst-libav-1.0/README-LICENSE-INFO.txt',
      ]);
    });

    test('replaces what an earlier build placed', () {
      license(['flac-8.dll']);

      license(['avcodec-61.dll']);

      expect(written(), ['README.txt', 'ffmpeg/LGPL-2.1-or-later.txt']);
    });

    test('fails for a bundled file no project claims, and names it', () {
      expect(
        () => license(['gstreamer-1.0-0.dll', 'x264-164.dll']),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(contains('x264-164.dll'), contains('licenses.dart')),
          ),
        ),
      );
      expect(output.existsSync(), isFalse);
    });

    test('fails when the release has no text for a project', () {
      Directory.fromUri(installed.uri.resolve('share/licenses/ffmpeg/'))
          .deleteSync(recursive: true);

      expect(
        () => license(['avcodec-61.dll']),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('no licence text for ffmpeg'),
          ),
        ),
      );
    });

    test('fails when the release does not tell the version of a project', () {
      write('share/versions.txt', 'gstreamer-1.0 1.0\n');

      expect(
        () => license(['avcodec-61.dll']),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('version of ffmpeg'),
          ),
        ),
      );
    });

    test('fails when nothing of GStreamer is bundled', () {
      expect(() => license([]), throwsStateError);
    });
  });

  test('filesOfGStreamer are the candidates the installation has in bin or '
      'among its plugins', () {
    write('bin/gstreamer-1.0-0.dll');
    write('lib/gstreamer-1.0/gstlibav.dll');
    write('lib/avcodec.lib');
    final app = Directory.fromUri(temp.uri.resolve('app/'))..createSync();
    final candidates = [
      for (final name in [
        'GStreamer-1.0-0.dll',
        'gstlibav.dll',
        'hub.dll',
        'avcodec.lib',
      ])
        File.fromUri(app.uri.resolve(name)),
    ];

    expect(filesOfGStreamer(installed, candidates), [
      'GStreamer-1.0-0.dll',
      'gstlibav.dll',
    ]);
  });

  group('components', () {
    test('claim every plugin the app carries', () {
      expect(
        componentsOf([for (final plugin in bundledPlugins) 'gst$plugin.dll']),
        isNotEmpty,
      );
    });

    test('name files in lower case, as they are compared', () {
      for (final component in components) {
        for (final file in component.files) {
          expect(file, file.toLowerCase());
        }
      }
    });

    test('have one entry for each project', () {
      final names = [for (final component in components) component.name];

      expect(names.toSet(), hasLength(names.length));
    });
  });
}
