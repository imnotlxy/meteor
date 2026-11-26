import 'dart:io';
import 'dart:typed_data';

import 'package:xml/xml.dart';

/// Checks the minimum system versions in a built iOS or macOS app:
///
/// ```sh
/// dart tool/apple_minimum_versions.dart <.app, .xcarchive or .ipa>
/// dart tool/apple_minimum_versions.dart --flutter-build <target> [flutter build arguments]
/// ```
///
/// The second form checks what `flutter build <target>` with those arguments
/// produced; `just build` and `just fcm-build` run it after building for iOS
/// and macOS. Running the file without `dart run` keeps Dart from running the
/// package's build hooks for the host first.
///
/// No bundle in the app (the app, its extensions and frameworks) may be built
/// for a later system than its `Info.plist` states, as App Store Connect
/// rejects such a framework (error 90208), and no binary in the app may
/// require a later system than the app does. Prints one line per bundle and
/// exits with 1 on a problem.
Future<void> main(List<String> arguments) async {
  exitCode = await checkMinimumVersions(arguments, out: stdout, err: stderr);
}

/// Runs the check as [main] does and returns its exit code.
Future<int> checkMinimumVersions(
  List<String> arguments, {
  required StringSink out,
  required StringSink err,
}) async {
  final String path;
  final bool simulator;
  switch (arguments) {
    case ['--flutter-build', _, ...final buildArguments]
        when buildArguments.contains('--config-only'):
      out.writeln('flutter build --config-only built no app to check');
      return 0;
    case ['--flutter-build', final target, ...final buildArguments]:
      path = flutterBuildOutput(target, buildArguments);
      simulator = target == 'ios' && buildArguments.contains('--simulator');
    case [final single] when !single.startsWith('-'):
      path = single;
      simulator = false;
    default:
      err.writeln(
        'usage: dart tool/apple_minimum_versions.dart <app>\n'
        '       dart tool/apple_minimum_versions.dart --flutter-build '
        '<target> [flutter build arguments]',
      );
      return 64;
  }

  final scratch = await Directory.systemTemp.createTemp('meteor-minos-');
  try {
    final Directory app;
    try {
      app = await findApp(path, scratch);
    } on AppNotFound catch (error) {
      err.writeln(error);
      return 1;
    } on ProcessException catch (error) {
      err.writeln(error);
      return 1;
    }
    final reports = checkApp(app, readPlist: _readPlist, simulator: simulator);
    for (final report in reports) {
      out.writeln(report.describe(app.path));
    }
    if (reports.any((report) => report.problems.isNotEmpty)) {
      err.writeln('${app.path}: minimum system versions do not match');
      return 1;
    }
    return 0;
  } finally {
    await scratch.delete(recursive: true);
  }
}

/// Where `flutter build <target>` with [arguments] leaves the app.
String flutterBuildOutput(String target, List<String> arguments) {
  final mode = arguments.contains('--debug')
      ? 'Debug'
      : arguments.contains('--profile')
      ? 'Profile'
      : 'Release';
  return switch (target) {
    'ios' when arguments.contains('--simulator') =>
      'build/ios/iphonesimulator/Runner.app',
    'ios' => 'build/ios/iphoneos/Runner.app',
    'ipa' => 'build/ios/archive/Runner.xcarchive',
    'macos' => 'build/macos/Build/Products/$mode',
    _ => throw ArgumentError.value(target, 'target', 'not an Apple target'),
  };
}

/// [findApp] found no single app at [path].
final class AppNotFound implements Exception {
  AppNotFound(this.path, this.found);

  final String path;
  final int found;

  @override
  String toString() => 'expected one app in $path, found $found';
}

/// The single `.app` that [path] is or holds: an app, a directory of build
/// products, an archive, or an IPA, which is unpacked into [scratch].
Future<Directory> findApp(String path, Directory scratch) async {
  var directory = Directory(path);
  if (path.endsWith('.ipa')) {
    final unzip = await Process.run('unzip', ['-q', path, '-d', scratch.path]);
    if (unzip.exitCode != 0) {
      throw ProcessException(
        'unzip',
        [path],
        '${unzip.stderr}',
        unzip.exitCode,
      );
    }
    directory = Directory('${scratch.path}/Payload');
  } else if (path.endsWith('.xcarchive')) {
    directory = Directory('$path/Products/Applications');
  }
  if (directory.path.endsWith('.app') && directory.existsSync()) {
    return directory;
  }
  if (!directory.existsSync()) {
    throw AppNotFound(path, 0);
  }
  final apps = [
    for (final entry in directory.listSync())
      if (entry is Directory && entry.path.endsWith('.app')) entry,
  ];
  if (apps.length != 1) {
    throw AppNotFound(path, apps.length);
  }
  return apps.single;
}

/// The text of the property list at [path], converted to XML if binary.
String _readPlist(String path) {
  final file = File(path);
  final bytes = file.readAsBytesSync();
  if (!_startsWith(bytes, 'bplist')) {
    return file.readAsStringSync();
  }
  final converted = Process.runSync('plutil', [
    '-convert',
    'xml1',
    '-o',
    '-',
    path,
  ]);
  if (converted.exitCode != 0) {
    throw ProcessException(
      'plutil',
      ['-convert', 'xml1', path],
      '${converted.stderr}',
      converted.exitCode,
    );
  }
  return converted.stdout as String;
}

bool _startsWith(Uint8List bytes, String prefix) =>
    bytes.length >= prefix.length &&
    String.fromCharCodes(bytes.sublist(0, prefix.length)) == prefix;

/// What [checkApp] found in one bundle or loose library.
final class BundleReport {
  BundleReport(
    this.bundle,
    this.stated,
    this.slices,
    this.problems, [
    this.notes = const [],
  ]);

  final FileSystemEntity bundle;

  /// The minimum version the bundle's `Info.plist` states, if any.
  final AppleVersion? stated;
  final List<MachOSlice> slices;
  final List<String> problems;

  /// What is worth seeing but does not fail the check.
  final List<String> notes;

  String describe(String appPath) {
    final relative = bundle.path == appPath
        ? '.'
        : bundle.path.substring(appPath.length + 1);
    final binary = slices.map((slice) => '$slice').join(', ');
    final verdict = problems.isEmpty ? 'ok' : problems.join('; ');
    final noted = notes.isEmpty ? '' : ' (${notes.join('; ')})';
    return '$relative: Info.plist ${stated ?? '-'}, binary $binary: '
        '$verdict$noted';
  }
}

/// How much of the check a bundle gets.
enum _Role {
  /// The app itself, which must state its minimum version.
  app,

  /// An extension or framework, whose `Info.plist` must not state an earlier
  /// version than its binary requires.
  component,

  /// Anything else that is loaded, which only must not need a later system
  /// than the app.
  nested,
}

/// Checks [app] and every extension, framework, nested app, XPC service and
/// library in it; [readPlist] gives the XML text of a property list file.
/// [simulator] says the app is built for the iOS simulator rather than for
/// devices.
List<BundleReport> checkApp(
  Directory app, {
  required String Function(String path) readPlist,
  bool simulator = false,
}) {
  final appReport = _checkBundle(
    app,
    _Role.app,
    null,
    simulator: simulator,
    readPlist: readPlist,
  );
  final appMinimum = appReport.stated;
  return [
    appReport,
    for (final entry in app.listSync(recursive: true, followLinks: false))
      if (entry is Directory &&
          (entry.path.endsWith('.appex') || entry.path.endsWith('.framework')))
        _checkBundle(
          entry,
          _Role.component,
          appMinimum,
          simulator: simulator,
          readPlist: readPlist,
        )
      else if (entry is Directory &&
          (entry.path.endsWith('.app') || entry.path.endsWith('.xpc')))
        _checkBundle(
          entry,
          _Role.nested,
          appMinimum,
          simulator: simulator,
          readPlist: readPlist,
        )
      else if (entry is File && entry.path.endsWith('.dylib'))
        _checkLibrary(entry, appMinimum),
  ];
}

BundleReport _checkBundle(
  Directory bundle,
  _Role role,
  AppleVersion? appMinimum, {
  required bool simulator,
  required String Function(String path) readPlist,
}) {
  final layout = _BundleLayout.of(bundle);
  if (layout == null) {
    return BundleReport(bundle, null, const [], ['no Info.plist']);
  }
  AppleVersion? stated;
  try {
    final plist = readPlist(layout.infoPlist);
    stated = _statedMinimum(plist, layout.versionKey);
    if (role == _Role.app && stated == null) {
      return BundleReport(bundle, null, const [], [
        'no ${layout.versionKey} in Info.plist',
      ]);
    }
    final executable = _plistString(plist, 'CFBundleExecutable');
    if (executable == null) {
      return BundleReport(bundle, stated, const [], ['no CFBundleExecutable']);
    }
    final binary = File(layout.executable(executable));
    if (!binary.existsSync()) {
      return BundleReport(bundle, stated, const [], ['no ${binary.path}']);
    }
    final slices = machOSlices(binary.readAsBytesSync());
    final expected = layout.macOS
        ? MachOSlice.macOS
        : simulator
        ? MachOSlice.iOSSimulator
        : MachOSlice.iOS;
    final ofExpected = slices.where((slice) => slice.platform == expected);
    final notes = <String>[];
    final problems = <String>[
      ..._sliceProblems(slices, appMinimum),
      if (role != _Role.nested && stated != null) ...[
        if (ofExpected.isEmpty)
          'no ${MachOSlice.platformName(expected)} architecture',
        // The stores only take device builds, so only their slices must not
        // need a later system than the Info.plist states.
        if (expected != MachOSlice.iOSSimulator)
          for (final slice in ofExpected)
            if (slice.minimum case final minimum? when minimum > stated)
              '${slice.architecture} built for $minimum, '
                  'later than its Info.plist',
      ],
    ];
    if (role != _Role.nested && stated != null) {
      for (final slice in ofExpected) {
        if (slice.minimum case final minimum? when stated > minimum) {
          notes.add('${slice.architecture} built for $minimum');
        }
      }
    }
    return BundleReport(bundle, stated, slices, problems, notes);
  } on FormatException catch (error) {
    return BundleReport(bundle, stated, const [], [error.message]);
  } on XmlException catch (error) {
    return BundleReport(bundle, stated, const [], ['$error']);
  } on FileSystemException catch (error) {
    return BundleReport(bundle, stated, const [], [error.message]);
  } on ProcessException catch (error) {
    return BundleReport(bundle, stated, const [], [error.message]);
  }
}

BundleReport _checkLibrary(File library, AppleVersion? appMinimum) {
  try {
    final slices = machOSlices(library.readAsBytesSync());
    return BundleReport(
      library,
      null,
      slices,
      _sliceProblems(slices, appMinimum),
    );
  } on FormatException catch (error) {
    return BundleReport(library, null, const [], [error.message]);
  } on FileSystemException catch (error) {
    return BundleReport(library, null, const [], [error.message]);
  }
}

/// What is wrong with [slices] whatever their bundle states: each must state
/// its minimum version, and none may need a later system than the app.
List<String> _sliceProblems(
  List<MachOSlice> slices,
  AppleVersion? appMinimum,
) => [
  if (slices.isEmpty) 'no architectures',
  for (final slice in slices)
    if (slice.minimum == null)
      '${slice.architecture} states no minimum version'
    else if (appMinimum != null && slice.minimum! > appMinimum)
      '${slice.architecture} needs a later system than the app '
          '($appMinimum)',
];

/// Where a bundle keeps its `Info.plist` and executable: at its root on iOS,
/// under `Contents` for macOS apps and extensions, and under `Resources` and
/// `Versions/Current` for macOS frameworks.
final class _BundleLayout {
  const _BundleLayout(this.infoPlist, this._executableDirectory, this.macOS);

  static _BundleLayout? of(Directory bundle) {
    final path = bundle.path;
    for (final layout in [
      _BundleLayout('$path/Contents/Info.plist', '$path/Contents/MacOS', true),
      _BundleLayout('$path/Resources/Info.plist', path, true),
      _BundleLayout('$path/Info.plist', path, false),
    ]) {
      if (File(layout.infoPlist).existsSync()) {
        return layout;
      }
    }
    return null;
  }

  final String infoPlist;
  final String _executableDirectory;
  final bool macOS;

  String get versionKey =>
      macOS ? 'LSMinimumSystemVersion' : 'MinimumOSVersion';

  /// The platform of the binaries [versionKey] speaks for. Simulator slices
  /// are left out, as the stores only take device builds.
  int get platform => macOS ? MachOSlice.macOS : MachOSlice.iOS;

  String executable(String name) => '$_executableDirectory/$name';
}

AppleVersion? _statedMinimum(String plist, String key) =>
    switch (_plistString(plist, key)) {
      null => null,
      final version => AppleVersion.parse(version),
    };

/// The string value of the top-level [key] in the XML property list [plist].
String? _plistString(String plist, String key) {
  final dictionary = XmlDocument.parse(plist).rootElement.childElements
      .where((element) => element.name.local == 'dict')
      .firstOrNull;
  if (dictionary == null) {
    throw const FormatException('no dictionary in Info.plist');
  }
  final children = dictionary.childElements.toList();
  for (var i = 0; i + 1 < children.length; i++) {
    if (children[i].name.local == 'key' && children[i].innerText == key) {
      final value = children[i + 1];
      if (value.name.local != 'string') {
        throw FormatException('$key in Info.plist is not a string');
      }
      return value.innerText;
    }
  }
  return null;
}

/// A version as Mach-O load commands and `Info.plist` files state it.
final class AppleVersion implements Comparable<AppleVersion> {
  const AppleVersion(this.major, this.minor, this.patch);

  factory AppleVersion.parse(String text) {
    final parts = text.split('.').map(int.parse).toList();
    if (parts.isEmpty || parts.length > 3) {
      throw FormatException('not a version', text);
    }
    return AppleVersion(
      parts[0],
      parts.length > 1 ? parts[1] : 0,
      parts.length > 2 ? parts[2] : 0,
    );
  }

  /// Decodes the `xxxx.yy.zz` nibble form of load commands.
  factory AppleVersion.packed(int value) =>
      AppleVersion(value >> 16, (value >> 8) & 0xff, value & 0xff);

  final int major;
  final int minor;
  final int patch;

  @override
  int compareTo(AppleVersion other) => major != other.major
      ? major - other.major
      : minor != other.minor
      ? minor - other.minor
      : patch - other.patch;

  bool operator >(AppleVersion other) => compareTo(other) > 0;

  @override
  bool operator ==(Object other) =>
      other is AppleVersion && compareTo(other) == 0;

  @override
  int get hashCode => Object.hash(major, minor, patch);

  @override
  String toString() => patch == 0 ? '$major.$minor' : '$major.$minor.$patch';
}

/// One architecture of a Mach-O file and the system it requires.
final class MachOSlice {
  const MachOSlice(this.cpuType, this.platform, this.minimum);

  static const macOS = 1;
  static const iOS = 2;
  static const iOSSimulator = 7;

  final int cpuType;

  /// As `LC_BUILD_VERSION` numbers platforms; `null` with [minimum] when the
  /// architecture has no version load command.
  final int? platform;
  final AppleVersion? minimum;

  String get architecture => switch (cpuType) {
    0x0100000c => 'arm64',
    0x01000007 => 'x86_64',
    _ => 'cpu 0x${cpuType.toRadixString(16)}',
  };

  static String platformName(int platform) => switch (platform) {
    macOS => 'macOS',
    iOS => 'iOS',
    iOSSimulator => 'iOS simulator',
    _ => 'platform $platform',
  };

  @override
  String toString() => switch ((platform, minimum)) {
    (final platform?, final minimum?) =>
      '$architecture ${platformName(platform)} $minimum',
    _ => '$architecture without a version',
  };
}

const _fatMagic = 0xcafebabe;
const _fatMagic64 = 0xcafebabf;
const _machOMagic64 = 0xfeedfacf;
const _machOMagic = 0xfeedface;
const _lcBuildVersion = 0x32;
const _lcVersionMinMacOS = 0x24;
const _lcVersionMinIPhoneOS = 0x25;

/// The minimum system of every architecture in the Mach-O file [bytes], from
/// its `LC_BUILD_VERSION` or older `LC_VERSION_MIN_*` load command.
List<MachOSlice> machOSlices(Uint8List bytes) {
  if (bytes.length < 8) {
    throw const FormatException('not a Mach-O file');
  }
  try {
    return _machOSlices(ByteData.sublistView(bytes));
  } on RangeError {
    throw const FormatException('truncated Mach-O');
  }
}

List<MachOSlice> _machOSlices(ByteData data) {
  final magic = data.getUint32(0);
  if (magic == _fatMagic || magic == _fatMagic64) {
    final count = data.getUint32(4);
    final entrySize = magic == _fatMagic ? 20 : 32;
    return [
      for (var i = 0; i < count; i++)
        _thinSlice(
          data,
          magic == _fatMagic
              ? data.getUint32(8 + i * entrySize + 8)
              : data.getUint64(8 + i * entrySize + 8),
        ),
    ];
  }
  return [_thinSlice(data, 0)];
}

MachOSlice _thinSlice(ByteData data, int offset) {
  final magic = data.getUint32(offset, Endian.little);
  if (magic != _machOMagic64 && magic != _machOMagic) {
    throw const FormatException('not a Mach-O file');
  }
  final cpuType = data.getUint32(offset + 4, Endian.little);
  final commandCount = data.getUint32(offset + 16, Endian.little);
  var command = offset + (magic == _machOMagic64 ? 32 : 28);
  for (var i = 0; i < commandCount; i++) {
    final type = data.getUint32(command, Endian.little);
    final size = data.getUint32(command + 4, Endian.little);
    switch (type) {
      case _lcBuildVersion:
        return MachOSlice(
          cpuType,
          data.getUint32(command + 8, Endian.little),
          AppleVersion.packed(data.getUint32(command + 12, Endian.little)),
        );
      case _lcVersionMinMacOS || _lcVersionMinIPhoneOS:
        return MachOSlice(
          cpuType,
          type == _lcVersionMinMacOS ? MachOSlice.macOS : MachOSlice.iOS,
          AppleVersion.packed(data.getUint32(command + 8, Endian.little)),
        );
    }
    command += size;
  }
  return MachOSlice(cpuType, null, null);
}
