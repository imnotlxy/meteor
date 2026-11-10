import 'dart:io';

import 'windows_gstreamer.dart';

/// A project whose code is in files of GStreamer's Windows release, named as
/// the release names it in `share/versions.txt` and `share/licenses`.
final class Component {
  const Component(
    this.name, {
    required this.source,
    required this.files,
    this.licensedLike,
  });

  final String name;

  /// Where the project publishes its source.
  final String source;

  /// The bundled files with code of the project, in lower case.
  final List<String> files;

  /// The component whose licence texts apply when the release has none
  /// under this one's name: it leaves them out for some of GStreamer's own
  /// modules, which all are under the same licence.
  final String? licensedLike;
}

const _gstreamerSource = 'https://gitlab.freedesktop.org/gstreamer/gstreamer';

/// Every project with code in a file the app may carry. A bundled file none
/// of them claims fails the build, as the app would ship without its
/// licence.
const components = [
  Component(
    'gstreamer-1.0',
    source: _gstreamerSource,
    files: ['gstreamer-1.0-0.dll', 'gstbase-1.0-0.dll', 'gstcoreelements.dll'],
  ),
  Component(
    'gst-plugins-base-1.0',
    source: _gstreamerSource,
    files: [
      'gstapp-1.0-0.dll',
      'gstaudio-1.0-0.dll',
      'gstfft-1.0-0.dll',
      'gstpbutils-1.0-0.dll',
      'gstriff-1.0-0.dll',
      'gstrtp-1.0-0.dll',
      'gsttag-1.0-0.dll',
      'gstvideo-1.0-0.dll',
      'gstapp.dll',
      'gstaudioconvert.dll',
      'gstaudioresample.dll',
      'gstogg.dll',
      'gstopus.dll',
      'gstplayback.dll',
      'gstsubparse.dll',
      'gsttheora.dll',
      'gsttypefindfunctions.dll',
      'gstvideoconvertscale.dll',
      'gstvolume.dll',
      'gstvorbis.dll',
    ],
  ),
  Component(
    'gst-plugins-good-1.0',
    source: _gstreamerSource,
    licensedLike: 'gstreamer-1.0',
    files: [
      'gstapetag.dll',
      'gstaudiofx.dll',
      'gstaudioparsers.dll',
      'gstautodetect.dll',
      'gstavi.dll',
      'gstdeinterlace.dll',
      'gstdirectsound.dll',
      'gstflac.dll',
      'gsticydemux.dll',
      'gstid3demux.dll',
      'gstisomp4.dll',
      'gstmatroska.dll',
      'gstvideofilter.dll',
      'gstvpx.dll',
      'gstwavparse.dll',
    ],
  ),
  Component(
    'gst-plugins-bad-1.0',
    source: _gstreamerSource,
    files: [
      'gstcodecparsers-1.0-0.dll',
      'gstcodecs-1.0-0.dll',
      'gstd3d11-1.0-0.dll',
      'gstd3d12-1.0-0.dll',
      'gstd3dshader-1.0-0.dll',
      'gstdxva-1.0-0.dll',
      'gstmpegts-1.0-0.dll',
      'gstd3d11.dll',
      'gstd3d12.dll',
      'gstmpegtsdemux.dll',
      'gstvideoparsersbad.dll',
      'gstwasapi2.dll',
    ],
  ),
  Component(
    'gst-libav-1.0',
    source: _gstreamerSource,
    licensedLike: 'gstreamer-1.0',
    files: ['gstlibav.dll'],
  ),
  Component(
    'ffmpeg',
    source: 'https://ffmpeg.org/releases/',
    files: [
      'avcodec-61.dll',
      'avfilter-10.dll',
      'avformat-61.dll',
      'avutil-59.dll',
      'swresample-5.dll',
      'swscale-8.dll',
    ],
  ),
  Component(
    'glib',
    source: 'https://download.gnome.org/sources/glib/',
    files: [
      'gio-2.0-0.dll',
      'glib-2.0-0.dll',
      'gmodule-2.0-0.dll',
      'gobject-2.0-0.dll',
    ],
  ),
  Component(
    'proxy-libintl',
    source: 'https://github.com/frida/proxy-libintl',
    files: ['intl-8.dll'],
  ),
  Component(
    'libffi',
    source: 'https://gitlab.freedesktop.org/gstreamer/meson-ports/libffi',
    files: ['ffi-7.dll'],
  ),
  Component(
    'pcre2',
    source: 'https://github.com/PCRE2Project/pcre2',
    files: ['pcre2-8-0.dll'],
  ),
  Component(
    'orc',
    source: 'https://gstreamer.freedesktop.org/src/orc/',
    files: ['orc-0.4-0.dll'],
  ),
  Component('zlib', source: 'https://zlib.net/fossils/', files: ['z-1.dll']),
  Component(
    'bzip2',
    source: 'https://sourceware.org/pub/bzip2/',
    files: ['bz2.dll'],
  ),
  Component(
    'libogg',
    source: 'https://downloads.xiph.org/releases/ogg/',
    files: ['ogg-0.dll'],
  ),
  Component(
    'libvorbis',
    source: 'https://downloads.xiph.org/releases/vorbis/',
    files: ['vorbis-0.dll', 'vorbisenc-2.dll'],
  ),
  Component(
    'libtheora',
    source: 'https://downloads.xiph.org/releases/theora/',
    files: ['theoradec-1.dll', 'theoraenc-1.dll'],
  ),
  Component(
    'opus',
    source: 'https://downloads.xiph.org/releases/opus/',
    files: ['opus-0.dll'],
  ),
  Component(
    'flac',
    source: 'https://downloads.xiph.org/releases/flac/',
    files: ['flac-8.dll'],
  ),
  Component(
    'libvpx',
    source: 'https://github.com/webmproject/libvpx',
    // The release has no libvpx of its own: the plugin contains it.
    files: ['gstvpx.dll'],
  ),
];

/// The [components] with code in the [bundled] files, which are named as
/// they are in the app.
///
/// Throws a [StateError] naming the files no component claims.
List<Component> componentsOf(
  Iterable<String> bundled, {
  List<Component> known = components,
}) {
  final names = {for (final name in bundled) name.toLowerCase()};
  final claimed = {for (final component in known) ...component.files};
  final unclaimed = names.difference(claimed).toList()..sort();
  if (unclaimed.isNotEmpty) {
    throw StateError(
      'The app would carry ${unclaimed.join(', ')} without the licence of '
      'the project it comes from. Name that project for it in `components` '
      'of packages/meteor_gstreamer/hook/src/licenses.dart.',
    );
  }
  return [
    for (final component in known)
      if (component.files.any(names.contains)) component,
  ];
}

/// The names of the files in [candidates] that come from the GStreamer in
/// [installed]: its plugins and the libraries in its `bin`.
List<String> filesOfGStreamer(Directory installed, Iterable<File> candidates) {
  final shipped = {
    for (final directory in ['bin/', 'lib/gstreamer-1.0/'])
      for (final file in Directory.fromUri(
        installed.uri.resolve(directory),
      ).listSync().whereType<File>())
        file.uri.pathSegments.last.toLowerCase(),
  };
  return [
    for (final file in candidates)
      if (shipped.contains(file.uri.pathSegments.last.toLowerCase()))
        file.uri.pathSegments.last,
  ];
}

/// Fills [output] with what has to accompany the [bundled] files of the
/// GStreamer in [installed] wherever the app goes: the licence texts of
/// every project with code in them, one directory each, and a `README.txt`
/// telling which versions they are and where their source is.
///
/// The texts are the ones the release itself comes with. Throws a
/// [StateError] when a bundled file, a version or a text cannot be
/// accounted for.
void writeLicenses({
  required Directory installed,
  required GStreamerRelease release,
  required Iterable<String> bundled,
  required Directory output,
  List<Component> known = components,
}) {
  final used = componentsOf(bundled, known: known);
  if (used.isEmpty) {
    throw StateError('The app carries nothing of GStreamer to license');
  }
  final versions = _versions(installed);
  final texts = <Component, List<File>>{};
  for (final component in used) {
    if (!versions.containsKey(component.name)) {
      throw StateError(
        '${installed.path} does not tell the version of ${component.name}',
      );
    }
    final own = _licenceTexts(installed, component.name);
    final files = own.isEmpty && component.licensedLike != null
        ? _licenceTexts(installed, component.licensedLike!)
        : own;
    if (files.isEmpty) {
      throw StateError(
        '${installed.path} has no licence text for ${component.name}',
      );
    }
    texts[component] = files;
  }
  if (output.existsSync()) {
    output.deleteSync(recursive: true);
  }
  final readme = StringBuffer()
    ..writeln(
      'This app plays video with GStreamer ${release.version}. The GStreamer '
      'libraries next to the app are taken unchanged from the official '
      'release for Windows:',
    )
    ..writeln()
    ..writeln('  ${release.download}')
    ..writeln('  SHA-256 ${release.sha256}')
    ..writeln()
    ..writeln(
      'The GStreamer project builds that release with Cerbero, whose '
      'recipes name the source archive and the patches of every part:',
    )
    ..writeln()
    ..writeln(
      '  https://gitlab.freedesktop.org/gstreamer/cerbero '
      '(tag ${release.version})',
    )
    ..writeln()
    ..writeln(
      'The parts the app carries, the version of each, where its source is '
      'published, and the files with its code. The licence of each part is '
      'in the directory with its name.',
    );
  for (final component in used) {
    final directory = Directory.fromUri(
      output.uri.resolve('${component.name}/'),
    )..createSync(recursive: true);
    for (final text in texts[component]!) {
      text.copySync(
        directory.uri.resolve(text.uri.pathSegments.last).toFilePath(),
      );
    }
    final names = {for (final name in bundled) name.toLowerCase()};
    readme
      ..writeln()
      ..writeln('${component.name} ${versions[component.name]}')
      ..writeln('  ${component.source}')
      ..writeln('  ${component.files.where(names.contains).join(', ')}');
  }
  File.fromUri(output.uri.resolve('README.txt')).writeAsStringSync('$readme');
}

Map<String, String> _versions(Directory installed) {
  final file = File.fromUri(installed.uri.resolve('share/versions.txt'));
  if (!file.existsSync()) {
    throw StateError('GStreamer has no ${file.path}');
  }
  return {
    for (final line in file.readAsLinesSync())
      if (line.split(' ') case [final name, final version]) name: version,
  };
}

/// The texts directly in the component's directory. Directories below it
/// are for programs of the project, which the app does not carry.
List<File> _licenceTexts(Directory installed, String component) {
  final directory = Directory.fromUri(
    installed.uri.resolve('share/licenses/$component/'),
  );
  if (!directory.existsSync()) {
    return const [];
  }
  return directory.listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
}
