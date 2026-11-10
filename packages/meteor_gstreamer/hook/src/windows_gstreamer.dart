import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';

import 'pe_imports.dart';

/// The GStreamer plugins the Windows app carries. The Direct3D ones only
/// offer the decoders the graphics hardware has, which GStreamer ranks above
/// the software decoders that play everything else.
const bundledPlugins = [
  'coreelements',
  'playback',
  'typefindfunctions',
  'app',
  'videoconvertscale',
  'videofilter',
  'deinterlace',
  'audioconvert',
  'audioresample',
  'audiofx',
  'volume',
  'autodetect',
  'wasapi2',
  'directsound',
  'isomp4',
  'matroska',
  'ogg',
  'avi',
  'wavparse',
  'mpegtsdemux',
  'audioparsers',
  'videoparsersbad',
  'id3demux',
  'apetag',
  'icydemux',
  'subparse',
  'd3d12',
  'd3d11',
  'libav',
  'vpx',
  'opus',
  'vorbis',
  'theora',
  'flac',
];

/// An official GStreamer release for Windows: one installer per architecture
/// with the libraries the crate links and the ones the app carries.
final class GStreamerRelease {
  const GStreamerRelease({
    required this.version,
    required this.architecture,
    required this.installer,
    required this.sha256,
    required this.download,
  });

  /// The release the app is built with, or null when GStreamer publishes
  /// none for [architecture].
  static GStreamerRelease? of(Architecture architecture) {
    final (name, checksum) = switch (architecture) {
      Architecture.arm64 => (
        'arm64',
        '52974e1717bb680272bd3db79a0bde231464eca54b6db83f0b3e57d202fe1600',
      ),
      Architecture.x64 => (
        'x86_64',
        'e4c41ee6ee9c6c32a45d198463ec08d79bac3bd5fa58adc93d13fe4a08abc9d9',
      ),
      _ => (null, null),
    };
    if (name == null || checksum == null) {
      return null;
    }
    final installer = 'gstreamer-1.0-msvc-$name-$_version.exe';
    return GStreamerRelease(
      version: _version,
      architecture: name,
      installer: installer,
      sha256: checksum,
      download: Uri.https(
        'gstreamer.freedesktop.org',
        '/data/pkg/windows/$_version/msvc/$installer',
      ),
    );
  }

  static const _version = '1.28.8';

  /// What an installation keeps of the release it came from, and of the
  /// files it had when the installer was done.
  static const installRecord = 'meteor-install.json';

  final String version;
  final String architecture;
  final String installer;
  final String sha256;
  final Uri download;

  /// The directory GStreamer is installed in below [cache], downloading and
  /// installing it when it is not there, comes from another installer than
  /// the pinned one, or has lost files.
  ///
  /// Nothing but that directory changes: the installer runs in its portable
  /// mode, which leaves the registry and the environment alone.
  Future<Directory> install(
    Directory cache, {
    Future<ProcessResult> Function(String, List<String>) run = Process.run,
    HttpClient? client,
  }) async {
    final name = installer.substring(0, installer.length - '.exe'.length);
    final installed = Directory.fromUri(cache.uri.resolve('$name/'));
    await cache.create(recursive: true);
    // Builds of several checkouts share the cache.
    final lock = await File.fromUri(cache.uri.resolve('$name.lock'))
        .open(mode: FileMode.write);
    try {
      await lock.lock(FileLock.blockingExclusive);
      final damage = _damage(installed);
      if (damage == null) {
        return installed;
      }
      final File file;
      try {
        file = await fetch(cache, client: client);
      } on IOException catch (error) {
        if (error is! SocketException &&
            error is! HttpException &&
            error is! TlsException) {
          rethrow;
        }
        throw GStreamerUnavailable(
          'Building for Windows needs GStreamer $version for $architecture, '
          'but ${installed.path} $damage, and its installer could not be '
          'downloaded from $download ($error). Build again with a network '
          'connection, or put the installer at '
          '${cache.uri.resolve(installer).toFilePath()}; it is used when its '
          'SHA-256 checksum is $sha256.',
        );
      }
      // The damaged installation stays until its replacement can be made.
      if (installed.existsSync()) {
        await installed.delete(recursive: true);
      }
      final unfinished = Directory.fromUri(cache.uri.resolve('$name.part/'));
      if (unfinished.existsSync()) {
        await unfinished.delete(recursive: true);
      }
      final arguments = [
        '/VERYSILENT',
        '/SUPPRESSMSGBOXES',
        '/NORESTART',
        '/CURRENTUSER',
        '/portable=1',
        '/TYPE=devel',
        '/DIR=${unfinished.path}',
      ];
      final result = await run(file.path, arguments);
      if (result.exitCode != 0) {
        throw ProcessException(
          file.path,
          arguments,
          'The GStreamer installer exited with code ${result.exitCode}',
          result.exitCode,
        );
      }
      _writeRecord(unfinished);
      await unfinished.rename(installed.path);
      await file.delete();
      return installed;
    } finally {
      await lock.close();
    }
  }

  void _writeRecord(Directory installation) {
    final root = installation.absolute.uri;
    final files = <String, int>{
      for (final file
          in installation.listSync(recursive: true).whereType<File>())
        file.absolute.uri.path.substring(root.path.length): file.lengthSync(),
    };
    File.fromUri(installation.uri.resolve(installRecord)).writeAsStringSync(
      jsonEncode({
        'version': version,
        'architecture': architecture,
        'sha256': sha256,
        'files': files,
      }),
    );
  }

  /// What keeps [installed] from being used, in words that follow its path,
  /// or null when it is what this release installed. Files are told by
  /// their size: reading all of them would take longer than the build.
  String? _damage(Directory installed) {
    if (!installed.existsSync()) {
      return 'does not exist';
    }
    final record = File.fromUri(installed.uri.resolve(installRecord));
    if (!record.existsSync()) {
      return 'has no record of a finished installation';
    }
    final Object? recorded;
    try {
      recorded = jsonDecode(record.readAsStringSync());
    } on FormatException {
      return 'has an unreadable $installRecord';
    }
    if (recorded is! Map<String, Object?>) {
      return 'has an unreadable $installRecord';
    }
    final files = recorded['files'];
    if (recorded['version'] != version ||
        recorded['architecture'] != architecture ||
        recorded['sha256'] != sha256 ||
        files is! Map<String, Object?>) {
      return 'was installed from another installer '
          '(${recorded['version']} for ${recorded['architecture']}, '
          'SHA-256 ${recorded['sha256']})';
    }
    final changed = [
      for (final MapEntry(key: path, value: size) in files.entries)
        if (FileStat.statSync(File.fromUri(installed.uri.resolve(path)).path)
            case final stat
            when stat.type != FileSystemEntityType.file || stat.size != size)
          path,
    ];
    if (changed.isEmpty) {
      return null;
    }
    const shown = 5;
    final more = changed.length > shown
        ? ' and ${changed.length - shown} more'
        : '';
    final paths = changed.take(shown).map(Uri.decodeFull).join(', ');
    return 'has lost or changed $paths$more';
  }

  /// The installer in [cache], downloaded when it is not there and checked
  /// against the pinned checksum either way. A download that broke off is
  /// continued by the next build, and one that only was not renamed yet is
  /// used without asking the server.
  Future<File> fetch(Directory cache, {HttpClient? client}) async {
    final file = File.fromUri(cache.uri.resolve(installer));
    if (file.existsSync()) {
      if (await _matches(file)) {
        return file;
      }
      await file.delete();
    }
    final partial = File('${file.path}.part');
    if (partial.existsSync() && await _matches(partial)) {
      return partial.rename(file.path);
    }
    final ownClient = client == null;
    final http = client ?? HttpClient();
    try {
      await _download(http, partial);
    } finally {
      if (ownClient) {
        http.close(force: true);
      }
    }
    if (!await _matches(partial)) {
      await partial.delete();
      throw StateError(
        '$download does not have the SHA-256 checksum $sha256 pinned for it',
      );
    }
    return partial.rename(file.path);
  }

  Future<void> _download(HttpClient http, File partial) async {
    final have = partial.existsSync() ? partial.lengthSync() : 0;
    final request = await http.getUrl(download);
    if (have > 0) {
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
    }
    final response = await request.close();
    final resumed = response.statusCode == HttpStatus.partialContent;
    if (!resumed && response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      if (have > 0 &&
          response.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
        // What is there is not the start of the installer, and the request
        // without it asks for no range, so this happens once.
        await partial.delete();
        return _download(http, partial);
      }
      throw HttpException(
        'Downloading GStreamer failed with status ${response.statusCode}',
        uri: download,
      );
    }
    final sink = partial.openWrite(
      mode: resumed ? FileMode.append : FileMode.write,
    );
    try {
      await sink.addStream(response);
    } finally {
      await sink.close();
    }
  }

  Future<bool> _matches(File file) async =>
      '${await sha256Digest(file)}' == sha256;
}

/// Thrown when the cache has no usable GStreamer and none can be downloaded.
final class GStreamerUnavailable implements Exception {
  const GStreamerUnavailable(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Where builds of every checkout keep GStreamer, or null when the user has
/// no profile directory to keep it in.
Directory? gstreamerCache() {
  final home = Platform.environment['USERPROFILE'];
  if (home == null) {
    return null;
  }
  return Directory.fromUri(
    Uri.directory(home).resolve('AppData/Local/meteor-build/gstreamer/'),
  );
}

Future<Digest> sha256Digest(File file) => sha256.bind(file.openRead()).first;

/// What the build of the crate needs to find the GStreamer in [installed].
Map<String, String> buildEnvironment(Directory installed) => {
  'PKG_CONFIG': installed.uri.resolve('bin/pkg-config.exe').toFilePath(),
  'PKG_CONFIG_PATH': installed.uri.resolve('lib/pkgconfig').toFilePath(),
  // Its libraries are for the target, whatever the host is.
  'PKG_CONFIG_ALLOW_CROSS': '1',
};

/// The files of the GStreamer in [installed] the app has to carry to run
/// [library] with the [plugins]: the plugins, and every library of the
/// installation one of them or [library] loads.
///
/// A library that is neither in the installation nor [providedByWindows]
/// would be missing on the user's machine, so it fails the build.
List<File> runtimeLibraries(
  Directory installed, {
  required File library,
  List<String> plugins = bundledPlugins,
}) {
  final bin = Directory.fromUri(installed.uri.resolve('bin/'));
  final libraries = {
    for (final file in bin.listSync().whereType<File>())
      if (_fileName(file).toLowerCase().endsWith('.dll'))
        _fileName(file).toLowerCase(): file,
  };
  final pluginFiles = [
    for (final plugin in plugins)
      File.fromUri(installed.uri.resolve('lib/gstreamer-1.0/gst$plugin.dll')),
  ];
  for (final plugin in pluginFiles) {
    if (!plugin.existsSync()) {
      throw StateError('GStreamer has no plugin ${plugin.path}');
    }
  }
  final needed = <String, File>{};
  final loadedBy = <String, File>{};
  final unread = [library, ...pluginFiles];
  while (unread.isNotEmpty) {
    final loader = unread.removeLast();
    for (final name in peImports(loader.readAsBytesSync())) {
      final key = name.toLowerCase();
      if (needed.containsKey(key) || providedByWindows(key)) {
        continue;
      }
      final file = libraries[key];
      if (file == null) {
        final chain = [name];
        for (File? at = loader; at != null;) {
          chain.insert(0, _fileName(at));
          at = loadedBy[_fileName(at).toLowerCase()];
        }
        throw StateError(
          '${chain.join(' loads ')}, which is neither in ${bin.path} nor '
          'part of Windows, so ${chain.first} would not load in the app. '
          'If the installation lost the file, delete ${installed.path} and '
          'build again to install GStreamer anew. If this GStreamer release '
          'has no such file, ${chain.first} cannot be bundled.',
        );
      }
      needed[key] = file;
      loadedBy[key] = loader;
      unread.add(file);
    }
  }
  return [...pluginFiles, ...needed.values];
}

/// Whether the library called [name], in lower case, is on every machine
/// the app runs on: a part of Windows, or of the Visual C++ runtime that
/// Flutter's own libraries need as well.
bool providedByWindows(String name) =>
    name.startsWith('api-ms-win-') ||
    name.startsWith('ext-ms-win-') ||
    _visualCppRuntime.hasMatch(name) ||
    _windowsLibraries.contains(name);

final _visualCppRuntime = RegExp(
  r'^(vcruntime140(_1)?|msvcp140(_\d|_atomic_wait|_codecvt_ids)?|ucrtbase)'
  r'\.dll$',
);

/// What the libraries and plugins of the release load from Windows itself.
const _windowsLibraries = {
  'advapi32.dll',
  'avrt.dll',
  'bcrypt.dll',
  'bcryptprimitives.dll',
  'cfgmgr32.dll',
  'comctl32.dll',
  'comdlg32.dll',
  'coremessaging.dll',
  'crypt32.dll',
  'd2d1.dll',
  'd3d11.dll',
  'd3d12.dll',
  'd3d9.dll',
  'dcomp.dll',
  'dnsapi.dll',
  'dsound.dll',
  'dwmapi.dll',
  'dwrite.dll',
  'dxgi.dll',
  'gdi32.dll',
  'hid.dll',
  'imm32.dll',
  'iphlpapi.dll',
  'kernel32.dll',
  'ksuser.dll',
  'mf.dll',
  'mfplat.dll',
  'mfreadwrite.dll',
  'mmdevapi.dll',
  'msimg32.dll',
  'ntdll.dll',
  'ole32.dll',
  'oleaut32.dll',
  'opengl32.dll',
  'propsys.dll',
  'rpcrt4.dll',
  'setupapi.dll',
  'shell32.dll',
  'shlwapi.dll',
  'uiautomationcore.dll',
  'user32.dll',
  'userenv.dll',
  'winmm.dll',
  'wldap32.dll',
  'ws2_32.dll',
  'winspool.drv',
};

String _fileName(File file) => file.uri.pathSegments.last;
